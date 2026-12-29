import AppKit
import StoneVPNCore

/// Сон / пробудження. Одразу після wake Wi-Fi ще без адреси, а тунелі й DNS показують стан «до сну»:
/// перевірки в цю мить бачать «усе мертве» і лагодять здорове. Тому:
/// - перед сном покоління мережі (`networkEpoch`) змінюється — розпочаті перевірки нічого не застосують;
/// - після wake — одразу свіжий знімок стану («Checking connections after sleep…»), а діагностика й
///   фонові ремонти чекають справжньої мережі (щонайбільше `settleLimit`);
/// - тунелі самі не перепідключаються: живі не чіпаємо, для протухлих — «Renew» (MFA вводить людина).
/// Дії користувача (Disconnect тощо) від цього стану не залежать.
enum PowerState { case awake, asleep, recovering }

extension AppModel {
    static let settleLimit: TimeInterval = 20

    static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }   // без часу сну

    /// Фонові зміни DNS/маршрутів/PAC: не під час дії користувача і не посеред сну чи пробудження.
    var repairsAllowed: Bool { busy.isEmpty && power == .awake && !TestMode.on }

    func recentlyWoke(_ seconds: TimeInterval) -> Bool { Date().timeIntervalSince(wokeAt) < seconds }

    func observePower() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.systemWillSleep() }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.systemDidWake() }
        }
    }

    func systemWillSleep() {
        Log.power.notice("will sleep, epoch \(self.networkEpoch + 1)")
        networkEpoch += 1
        recovery?.cancel()
        power = .asleep
        asleepSince = Self.uptime
    }

    func systemDidWake() {
        guard power != .recovering else { return }
        Log.power.notice("did wake, epoch \(self.networkEpoch + 1)")
        networkEpoch += 1
        power = .recovering
        wokeAt = Date()
        helper.forgetSilence()
        forgetHealth()
        recovery?.cancel()
        recovery = Task { await recover() }
    }

    /// Чи пропустити фонове опитування: Mac спить (Power Nap будить таймери, а не користувача).
    /// Якщо didWake так і не прийшов — прокидаємось самі.
    func skipPollWhileAsleep() -> Bool {
        guard power == .asleep else { return false }
        if Self.uptime - asleepSince > 60 { systemDidWake(); return false }
        return true
    }

    private func recover() async {
        let start = Self.uptime
        await refresh()
        // Мережа готова, коли фізичний інтерфейс має адресу і є первинний сервіс ~2 с поспіль.
        var stable = 0
        while stable < 4, Self.uptime - start < Self.settleLimit {
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
            let ready = Interfaces.hasPhysicalLink(Interfaces.ipv4()) && reader.store.network().primaryIface != nil
            stable = ready ? stable + 1 : 0
        }
        Log.power.notice("network \(stable >= 4 ? "ready" : "absent", privacy: .public) \(Self.uptime - start, format: .fixed(precision: 1)) s after wake")
        if helper.status == .enabled { await checkHelper() }
        guard !Task.isCancelled else { return }
        power = .awake
        wokeAt = Date()
        await refresh()
    }
}
