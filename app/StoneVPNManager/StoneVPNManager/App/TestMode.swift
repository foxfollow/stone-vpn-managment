// l10n-ignore-file — службовий режим розробника, не інтерфейс користувача
import AppKit
import StoneVPNCore
import SwiftUI

/// Тестовий режим: `StoneVPNManager --test-mode [--self-test <тека>]` (`make test-ui`).
/// Щоб перевіряти застосунок, не заважаючи тому, хто працює за цим Mac:
/// - вікна лежать *під* вікнами всіх інших застосунків і ніколи не беруть фокус; іконки в menubar/Dock немає;
/// - поруч зі встановленим застосунком безпечно: налаштування — в окремому наборі, сповіщень немає,
///   а DNS, маршрути, PAC, підключення й відключення заборонені (читання стану працює).
/// `--self-test` сам проходить сценарій (знімок → сон/пробудження → PNG вікон в інкогніто) і виходить.
@MainActor
enum TestMode {
    nonisolated static let on = CommandLine.arguments.contains("--test-mode")
    nonisolated static let refusal = "test mode: changes are disabled"
    nonisolated private static let suite = "com.foxfollow.stonevpnmanager.testmode"

    /// Копія справжніх налаштувань: запис із тестового екземпляра не потрапляє у встановлений.
    nonisolated(unsafe) static let defaults: UserDefaults = {
        guard on, let d = UserDefaults(suiteName: suite) else { return .standard }
        d.removePersistentDomain(forName: suite)
        for (k, v) in Bundle.main.bundleIdentifier.flatMap(UserDefaults.standard.persistentDomain) ?? [:] { d.set(v, forKey: k) }
        return d
    }()

    private static var windows: [(name: String, window: NSPanel)] = []

    static func start(_ model: AppModel) {
        NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                NSApp.setActivationPolicy(.accessory)
                show("popover", PopoverView(model: model), NSSize(width: 380, height: 640))
                show("profiles", ProfilesView(model: model), NSSize(width: 980, height: 620))
                show("settings", SettingsView(model: model), NSSize(width: 820, height: 600))
                let a = CommandLine.arguments
                if let i = a.firstIndex(of: "--self-test"), i + 1 < a.count {
                    Task { exit(await selfTest(model, dir: URL(fileURLWithPath: a[i + 1], isDirectory: true)) ? 0 : 1) }
                }
            }
        }
    }

    private static func show(_ name: String, _ view: some View, _ size: NSSize) {
        let w = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: .darkAqua)      // однакові знімки незалежно від теми системи
        w.title = "StoneVPN test · \(name)"
        w.contentView = NSHostingView(rootView: view.environment(\.locale, .app))
        w.setContentSize(size)
        w.isFloatingPanel = false
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        w.collectionBehavior = [.ignoresCycle, .fullScreenNone]
        w.setFrameOrigin(NSPoint(x: 60 + 40 * windows.count, y: 60 + 40 * windows.count))
        w.orderBack(nil)
        windows.append((name, w))
    }

    // MARK: самоперевірка

    private static func selfTest(_ m: AppModel, dir: URL) async -> Bool {
        var ok = true
        let t0 = AppModel.uptime
        func say(_ s: String) { print(String(format: "%5.1fs  ", AppModel.uptime - t0) + s); fflush(stdout) }
        func check(_ name: String, _ v: Bool) { say((v ? "ok    " : "FAIL  ") + name); if !v { ok = false } }
        func wait(_ limit: TimeInterval, _ f: () -> Bool) async -> TimeInterval? {
            let s = AppModel.uptime
            while !f() {
                if AppModel.uptime - s > limit { return nil }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return AppModel.uptime - s
        }
        check("first snapshot", await wait(15) { m.loaded } != nil)
        let before = Set(m.snap.sessions.map(\.id))

        // Два одночасні refresh ділять знімок, і обидва бачать дані, зібрані після виклику.
        let called = Date()
        async let a: Void = m.refresh()
        async let b: Void = m.refresh()
        _ = await (a, b)
        check("refresh() waits for a fresh snapshot", m.snap.updated > called)

        // Сон посеред знімка → пробудження (справжній Mac не спить).
        let epoch = m.networkEpoch
        let inFlight = Task { await m.refresh() }
        try? await Task.sleep(for: .milliseconds(100))
        m.systemWillSleep()
        check("asleep: background repairs are off", !m.repairsAllowed && m.skipPollWhileAsleep())
        m.systemDidWake()
        let woke = Date()
        check("recovering at once, health unknown", m.power == .recovering && m.dnsHealthy == nil && m.primaryOnline == nil)
        check("new network epoch", m.networkEpoch >= epoch + 2)
        await inFlight.value
        check("snapshot from before sleep is discarded", m.snap.updated > woke)
        let settled = await wait(AppModel.settleLimit + 15) { m.power == .awake }
        check("recovered in \(settled.map { String(format: "%.1f", $0) } ?? "—") s", settled != nil)
        check("sessions survived the wake", before.isSubset(of: Set(m.snap.sessions.map(\.id))))
        if m.prefs.dnsWatch, !m.snap.network.dnsServers.isEmpty {
            let probed = await wait(25) { m.dnsHealthy != nil }
            check("DNS checked again after wake (healthy: \(m.dnsHealthy.map(String.init) ?? "?"))", probed != nil)
        }

        // Зміни заборонені на рівні runner-а.
        let r = await m.helper.run(.dnsFlush)
        check("changes are refused", !r.ok && r.output == refusal)
        check("never active, windows below others", !NSApp.isActive && NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }
            .allSatisfy { $0.level.rawValue < NSWindow.Level.normal.rawValue })

        Incognito.shared.setOn(true)                 // знімки — без справжніх адрес
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? await Task.sleep(for: .seconds(1))
        for (name, w) in windows {
            guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            // Тло малює вікно, а не view: без нього текст темної теми — білий на прозорому.
            let img = NSImage(size: v.bounds.size, flipped: false) { rect in
                v.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill(); rect.fill() }
                return rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            }
            guard let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { continue }
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
        say(ok ? "PASSED" : "FAILED")
        return ok
    }
}
