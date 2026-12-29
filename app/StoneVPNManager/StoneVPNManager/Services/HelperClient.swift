import Foundation
import ServiceManagement
import StoneVPNCore
import StoneVPNShared

/// Доступ до root: XPC до встановленого helper-демона, інакше — одноразовий запуск
/// того ж бінарника через `osascript … with administrator privileges` (пароль щоразу).
final class HelperClient: PrivilegedRunner, PrivilegedReader, @unchecked Sendable {
    let service = SMAppService.daemon(plistName: HelperConst.plistName)
    /// Версія встановленого демона (з останнього `version()`): до v6 він не знає PrivRequest.
    private let lock = NSLock()
    private var daemonVersion: Int?
    /// v7: демон обслуговує лише власника (або адмінів / всіх — HelperAccessPolicy). Не дозволено →
    /// дії йдуть через пароль адміністратора, а фонові (лише через helper) не виконуються.
    private var denied = false

    var status: SMAppService.Status { service.status }
    /// Демон встановлено *і* він обслуговує цього користувача: лише тоді дії без пароля.
    var isEnabled: Bool { service.status == .enabled && !lock.withLock { denied } }

    var helperPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(HelperConst.helperExecutable)").path }

    /// Викликається, коли зареєстрований демон не відповідає по XPC (дія тоді питає пароль).
    var onUnreachable: (@Sendable () -> Void)? {
        get { lock.withLock { unreachableHandler } }
        set { lock.withLock { unreachableHandler = newValue } }
    }
    private var unreachableHandler: (@Sendable () -> Void)?

    private static let registeredHashKey = "helperRegisteredHash"
    private static let wantedKey = "helperWanted"

    /// Чи хоче користувач helper: true після встановлення, false після «Remove», nil — ще не вирішив.
    /// Заміна бандла (`make install`, оновлення) скидає реєстрацію в launchd — тоді за цим
    /// прапорцем застосунок реєструє демона знову сам.
    var wanted: Bool? {
        get { UserDefaults.standard.object(forKey: Self.wantedKey) as? Bool }
        set { UserDefaults.standard.set(newValue, forKey: Self.wantedKey) }
    }

    /// Реєстрація launchd належить конкретному бінарнику helper-а: після оновлення чи перезбирання
    /// застосунку новий бінарник не запускається (taskgated: «Disallowing … no eligible provisioning
    /// profiles»), доки демона не перереєструвати, а XPC мовчки падає — і все питає пароль.
    /// Тому пам'ятаємо cdhash бінарника, з яким реєстрували.
    var registeredForThisBuild: Bool {
        guard let current = Self.cdhash(atPath: helperPath) else { return true }  // непідписана збірка — не знаємо
        return UserDefaults.standard.string(forKey: Self.registeredHashKey) == current
    }

    func register() throws {
        if TestMode.on { throw ActionError(TestMode.refusal) }
        try service.register()
        UserDefaults.standard.set(Self.cdhash(atPath: helperPath), forKey: Self.registeredHashKey)
        wanted = true
    }

    /// «Remove» у налаштуваннях: більше не ставити самому.
    func remove() async throws {
        if TestMode.on { throw ActionError(TestMode.refusal) }
        wanted = false
        try await unregister()
    }

    func unregister() async throws {
        if TestMode.on { throw ActionError(TestMode.refusal) }
        try await service.unregister()
        UserDefaults.standard.removeObject(forKey: Self.registeredHashKey)
    }

    /// Перереєструвати демона з бінарником цього бандла (без пароля, якщо його вже схвалено).
    func reinstall() async throws {
        if TestMode.on { throw ActionError(TestMode.refusal) }
        if service.status != .notRegistered {
            try? await service.unregister()
            // BTM ще прибирає стару реєстрацію: register одразу після unregister падає з
            // «Operation not permitted» (SMAppService error 1), і демон лишається незареєстрованим.
            for _ in 0..<10 where service.status != .notRegistered { try? await Task.sleep(for: .milliseconds(300)) }
            try? await Task.sleep(for: .seconds(1))
        }
        lock.withLock { daemonVersion = nil; denied = false }
        var lastError: Error?
        for attempt in 1...4 {
            do { try register(); return } catch { lastError = error }
            try? await Task.sleep(for: .seconds(attempt))
        }
        if let lastError { throw lastError }
    }

    static func cdhash(atPath path: String) -> String? {
        var sc: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &sc) == errSecSuccess, let sc else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(sc, [], &info) == errSecSuccess,
              let d = info as? [String: Any], let h = d[kSecCodeInfoUnique as String] as? Data else { return nil }
        return h.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: PrivilegedRunner / Reader

    func run(_ op: PrivOp) async -> PrivResult {
        if TestMode.on, !op.isReadOnly { return .fail(TestMode.refusal) }
        if isEnabled {
            switch await xpc(op) {
            case .reply(let r):
                guard r.denied == true else { return r }
                lock.withLock { denied = true }       // не наш демон — пароль адміністратора
            case .unreachable:
                onUnreachable?()
            case .timedOut:
                // Демон прийняв дію, але мовчить: вона могла виконатись. Повторювати її з паролем не можна.
                onUnreachable?()
                return Self.unknownResult(op)
            }
        }
        return await viaAppleScript(op)
    }

    /// Фонове: без пароля. Після таймауту 30 с не чекаємо знову — інакше кожен знімок стану висів би
    /// на демоні, що не відповідає (дії користувача через `run` пробують завжди).
    func readIfAvailable(_ op: PrivOp) async -> PrivResult? {
        if TestMode.on, !op.isReadOnly { return .fail(TestMode.refusal) }
        guard isEnabled, lock.withLock({ ProcessInfo.processInfo.systemUptime >= silentUntil }) else { return nil }
        switch await xpc(op) {
        case .reply(let r):
            if r.denied == true { lock.withLock { denied = true }; return nil }
            return r
        case .unreachable:
            onUnreachable?()
            return nil
        case .timedOut:
            lock.withLock { silentUntil = ProcessInfo.processInfo.systemUptime + 30 }
            onUnreachable?()
            return op.isReadOnly ? nil : Self.unknownResult(op)
        }
    }
    private var silentUntil: TimeInterval = 0

    /// Після сну попереднє мовчання демона нічого не значить.
    func forgetSilence() { lock.withLock { silentUntil = 0 } }

    private static func unknownResult(_ op: PrivOp) -> PrivResult {
        .fail(String(localized: "the helper did not answer within \(Int(op.replyDeadline)) s, so the result is unknown — check the connection state before trying again"))
    }

    /// Хто власник демона і чи можна цьому користувачу (v7+). Оновлює `isEnabled`.
    func accessInfo() async -> HelperAccessInfo? {
        guard service.status == .enabled, (lock.withLock { daemonVersion } ?? 0) >= 7 else {
            lock.withLock { denied = false }          // старий демон про доступ не знає
            return nil
        }
        guard case .reply(let r) = await xpc(.accessInfo), r.ok,
              let info = try? JSONDecoder().decode(HelperAccessInfo.self, from: Data(r.output.utf8)) else { return nil }
        lock.withLock { denied = !info.callerAllowed }
        return info
    }

    /// Власник — через демон; інший користувач — з паролем адміністратора.
    func setAccessPolicy(_ p: HelperAccessPolicy) async -> PrivResult {
        if TestMode.on { return .fail(TestMode.refusal) }
        guard service.status == .enabled else { return .fail(String(localized: "the helper is not installed")) }
        switch await xpc(.accessSetPolicy(policy: p)) {
        case .reply(let r) where r.denied != true: return r
        case .timedOut: return Self.unknownResult(.accessSetPolicy(policy: p))
        default: break
        }
        return await viaAppleScript(.accessSetPolicy(policy: p))
    }

    /// Стати власником демона: лише з паролем адміністратора (XPC це завжди відхиляє).
    func claimAccess() async -> PrivResult {
        if TestMode.on { return .fail(TestMode.refusal) }
        return await viaAppleScript(.accessClaim)
    }

    func version() async -> Int? {
        guard service.status == .enabled else { return nil }
        var v = await askVersion()
        // Одразу після сну чи старту launchd може піднімати демона довше: один повтор, перш ніж казати «не відповідає».
        if v == nil { v = await askVersion() }
        lock.withLock { daemonVersion = v }
        return v
    }

    private func askVersion() async -> Int? {
        let r: XPCReply<Int> = await call(deadline: 5) { proxy, reply in proxy.version { reply($0) } }
        if case .reply(let v) = r { return v }
        return nil
    }

    /// Запит мовою інтерфейсу: helper (root, мова системи) відповідає нею ж. Демону до v6 —
    /// голий PrivOp, який він розуміє (повідомлення тоді будуть його мовою).
    private func encode(_ op: PrivOp, envelope: Bool) -> Data? {
        guard envelope else { return try? JSONEncoder().encode(op) }
        return try? JSONEncoder().encode(PrivRequest(op: op, lang: Bundle.main.preferredLocalizations.first))
    }

    // MARK: XPC

    private func connection() -> NSXPCConnection {
        let c = NSXPCConnection(machServiceName: HelperConst.label, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: HelperXPC.self)
        if let team = Self.ownTeamID() {
            c.setCodeSigningRequirement("anchor apple generic and identifier \"\(HelperConst.label)\" and certificate leaf[subject.OU] = \"\(team)\"")
        }
        c.resume()
        return c
    }

    enum XPCReply<T: Sendable>: Sendable {
        case reply(T)
        /// З'єднання не встановлено або обірвано.
        case unreachable
        /// Запит прийнято, відповіді немає — чи виконано дію, невідомо.
        case timedOut
    }

    /// Один запит на окремому з'єднанні: рівно одна відповідь — reply, помилка або дедлайн (запізніла
    /// відповідь відкидається). Дедлайн — uptime: сон Mac не рахується.
    private func call<T: Sendable>(deadline: TimeInterval,
                                   _ body: (HelperXPC, @escaping @Sendable (T?) -> Void) -> Void) async -> XPCReply<T> {
        await withCheckedContinuation { cont in
            let once = Once()
            nonisolated(unsafe) let c = connection()      // NSXPCConnection потокобезпечний
            let finish: @Sendable (XPCReply<T>) -> Void = { r in
                once.run { cont.resume(returning: r); c.invalidate() }
            }
            guard let proxy = c.remoteObjectProxyWithErrorHandler({ _ in finish(.unreachable) }) as? HelperXPC else {
                finish(.unreachable); return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline) { finish(.timedOut) }
            body(proxy) { v in finish(v.map { .reply($0) } ?? .unreachable) }
        }
    }

    private func xpc(_ op: PrivOp) async -> XPCReply<PrivResult> {
        let envelope = (lock.withLock { daemonVersion } ?? 0) >= 6
        guard let data = encode(op, envelope: envelope) else { return .unreachable }
        let r: XPCReply<PrivResult> = await call(deadline: op.replyDeadline) { proxy, reply in
            proxy.run(data) { reply(try? JSONDecoder().decode(PrivResult.self, from: $0)) }
        }
        switch r {
        case .reply: break
        case .unreachable: Log.helper.error("\(op.kind, privacy: .public): helper unreachable")
        case .timedOut: Log.helper.error("\(op.kind, privacy: .public): no reply in \(Int(op.replyDeadline)) s")
        }
        return r
    }

    // MARK: fallback

    private func viaAppleScript(_ op: PrivOp) async -> PrivResult {
        // Одноразовий запуск — бінарник із цього ж бандла, тож завжди v6+.
        guard let data = encode(op, envelope: true) else { return .fail("encode") }
        // Запит — у файлі 600 (а не в argv), бо там може бути пароль/OTP.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stonevpn-\(UUID().uuidString).json")
        FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: file) }
        let cmd = "\(shq(helperPath)) --run-file \(shq(file.path))"
        let prompt = String(localized: "StoneVPN: \(Self.describe(op))", comment: "Administrator password prompt; the argument is the action, e.g. “connect WireGuard”")
        let script = "do shell script \"\(asq(cmd))\" with prompt \"\(asq(prompt))\" with administrator privileges"
        let r = await Shell.run("/usr/bin/osascript", ["-e", script], timeout: 180)
        if let res = try? JSONDecoder().decode(PrivResult.self, from: Data(r.out.utf8)) { return res }
        // Пароль могли ввести, і дія могла виконатись — просто відповідь не дочекались.
        if r.timedOut { return .fail(String(localized: "the action did not finish within 180 s, so the result is unknown — check the connection state before trying again")) }
        if r.err.contains("-128") { return .fail(String(localized: "cancelled")) }
        return .fail(r.err.isEmpty ? String(localized: "the helper did not respond") : r.err)
    }

    static func describe(_ op: PrivOp) -> String {
        switch op {
        case .wgUp: String(localized: "connect WireGuard")
        case .wgDown: String(localized: "disconnect WireGuard")
        case .wgDelete: String(localized: "delete a WireGuard config")
        case .ovpnStart: String(localized: "connect OpenVPN")
        case .ovpnStop: String(localized: "disconnect OpenVPN")
        case .routeHostSet, .routeHostDelete: String(localized: "change the route to a VPN server")
        case .routeNetAdd: String(localized: "restore a VPN tunnel's routes")
        case .proxyPAC: String(localized: "give a VPN tunnel priority for its networks")
        case .dnsSet, .dnsPurge, .dnsFlush: String(localized: "repair DNS")
        case .resolverSet, .resolverRemove: String(localized: "change split DNS")
        case .dnsOverride, .dnsOverrideClear: String(localized: "switch the primary DNS")
        case .orderServices: String(localized: "change the network service order")
        case .killPid: String(localized: "stop a VPN tunnel process")
        case .accessSetPolicy: String(localized: "change who may use the helper")
        case .accessClaim: String(localized: "take over the helper")
        case .batch(let ops): ops.first.map(describe) ?? String(localized: "action")
        default: String(localized: "privileged action")
        }
    }

    static func ownTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var sc: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &sc) == errSecSuccess, let sc else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(sc, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any] else { return nil }
        return d[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func asq(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
}

/// Гарантує один resume continuation (reply і errorHandler можуть прийти обидва).
final class Once: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func run(_ f: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        f()
    }
}
