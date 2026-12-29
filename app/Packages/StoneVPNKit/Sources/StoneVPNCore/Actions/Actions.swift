import Foundation
import StoneVPNShared

/// Виконавець root-дій (helper або одноразовий osascript-запит пароля).
public protocol PrivilegedRunner: Sendable {
    func run(_ op: PrivOp) async -> PrivResult
}

public struct ActionError: LocalizedError {
    public var message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}

/// Route-fix на рівні профілю (Settings → профіль).
public enum RouteFixMode: Codable, Hashable, Sendable {
    case ask              // питати при кожному підключенні (як vpn-up.sh)
    case lanDefault       // поточний LAN default-шлюз
    case gateway(String)  // фіксований шлюз
    case off              // ніколи
}

public struct ProfileSettings: Codable, Hashable, Sendable {
    public var routeFix: RouteFixMode = .ask
    /// Останній вибір у вікні підключення; "" = route-fix пропущено. nil = ще не обирали.
    public var lastGateway: String?
    /// Останній логін цього профілю (OpenVPN). Пароль/OTP не зберігаються.
    public var lastUsername: String?
    public init() {}
}

public enum GatewayKind: Sendable { case lan, tunnel, last }

public struct RouteFixPlan: Sendable {
    public struct Target: Sendable, Hashable { public var host: String; public var ip: String }
    public var need: [Target] = []                       // потребують host-маршруту
    public var viaTunnel: [(target: Target, iface: String)] = []
    public var staleDeletes: [String] = []               // старі -host повз тунель
    /// Шлюзи на вибір. `kind` — для логіки (не розбирати локалізовану підпис `label`).
    public var candidates: [(label: String, gw: String, kind: GatewayKind)] = []
    public var isEmpty: Bool { need.isEmpty }
}

public final class Actions: @unchecked Sendable {
    let runner: PrivilegedRunner
    let reader: PrivilegedReader

    public init(runner: PrivilegedRunner, reader: PrivilegedReader) {
        self.runner = runner
        self.reader = reader
    }

    func priv(_ op: PrivOp) async throws -> String {
        let r = await runner.run(op)
        if !r.ok { throw ActionError(r.output.isEmpty ? String(localized: "action not performed", bundle: .module) : r.output) }
        return r.output
    }

    // MARK: route-fix (vpn-up.sh)

    public func routeFixPlan(hosts: [String], lastGateway: String) async -> RouteFixPlan {
        var plan = RouteFixPlan()
        let rows = Parse.netstat(await Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).out)
        // Паралельно й з дедлайном: getaddrinfo через мовчазний DNS висить десятки секунд на кожен хост.
        let ips = await Interfaces.resolveAll(hosts, timeout: 6)
        for h in hosts {
            let ip = ips[h] ?? h
            let t = RouteFixPlan.Target(host: h, ip: ip)
            if let tun = Parse.tunnelIface(for: ip, rows: rows) {
                plan.viaTunnel.append((t, tun))
                // Фактичний маршрут іде повз тунель статичним -host → прибрати залишок.
                let now = await Shell.run("/sbin/route", ["-n", "get", ip]).out
                let nowIf = Parse.firstMatch(#"interface: (\S+)"#, now)
                if nowIf != tun, now.contains("HOST"), now.contains("STATIC") { plan.staleDeletes.append(ip) }
            } else {
                plan.need.append(t)
            }
        }
        let own = Interfaces.liveUtuns()
        plan.candidates = Parse.lanGateways(rows).map { ("\($0.iface) · LAN", $0.gw, .lan) }
            + Parse.tunnelGateways(rows, ownAddresses: own).map { (String(localized: "\($0.iface) · tunnel", bundle: .module), $0.gw, .tunnel) }
        if !lastGateway.isEmpty, !plan.candidates.contains(where: { $0.gw == lastGateway }) {
            plan.candidates.append((String(localized: "last used", bundle: .module), lastGateway, .last))
        }
        return plan
    }

    /// Статичні -host маршрути до цих хостів через шлюз, якого вже немає в жодній локальній мережі
    /// (route-fix у попередній мережі: Wi-Fi змінився, а маршрут лишився). Такий маршрут веде в нікуди
    /// і ламає *будь-який* VPN до того ж сервера (OpenVPN і Cisco на одному IP). Ознака: до самого
    /// шлюзу ядро теж іде через шлюз (GATEWAY у `route get <gw>`), тобто він не on-link.
    public func deadHostRoutes(_ hosts: [String]) async -> [(ip: String, gw: String)] {
        var out: [(String, String)] = []
        let names = Set(hosts.map(Parse.endpointHost)).filter { !$0.isEmpty }
        let ips = await Interfaces.resolveAll(Array(names), timeout: 6)
        for host in names {
            guard let ip = ips[host] else { continue }
            let r = await Shell.run("/sbin/route", ["-n", "get", ip]).out
            guard let flags = Parse.firstMatch(#"flags: <([^>]*)>"#, r)?.split(separator: ",").map(String.init),
                  flags.contains("HOST"), flags.contains("STATIC"), flags.contains("GATEWAY"),
                  let gw = Parse.firstMatch(#"gateway: (\S+)"#, r), Parse.ipv4(gw) != nil else { continue }
            let g = await Shell.run("/sbin/route", ["-n", "get", gw]).out
            if g.contains("GATEWAY") { out.append((ip, gw)) }
        }
        return out
    }

    /// Прибрати мертві host-маршрути; повертає опис для журналу підключення.
    public func purgeDeadHostRoutes(_ hosts: [String]) async throws -> [String] {
        let dead = await deadHostRoutes(hosts)
        guard !dead.isEmpty else { return [] }
        _ = try await priv(.batch(dead.map { .routeHostDelete(ip: $0.ip) }))
        return dead.map { String(localized: "removed dead route \($0.ip) → \($0.gw) (gateway not on the current network)", bundle: .module) }
    }

    /// Шлюз за політикою профілю, без питань. nil + .ask = треба спитати.
    public func resolveGateway(_ mode: RouteFixMode, plan: RouteFixPlan) -> (gw: String?, ask: Bool) {
        guard !plan.isEmpty else { return (nil, false) }
        switch mode {
        case .off: return (nil, false)
        case .gateway(let g): return (g, false)
        case .lanDefault: return (plan.candidates.first { $0.kind == .lan }?.gw, false)
        case .ask: return (nil, true)
        }
    }

    public func applyRouteFix(_ plan: RouteFixPlan, gateway: String?) async throws -> [String] {
        var ops: [PrivOp] = plan.staleDeletes.map { .routeHostDelete(ip: $0) }
        var log = plan.viaTunnel.map { String(localized: "\($0.target.host) is reachable via \($0.iface) — no route-fix needed", bundle: .module) }
        if let gw = gateway, !gw.isEmpty {
            for t in plan.need {
                let cur = Parse.firstMatch(#"gateway: (\S+)"#, await Shell.run("/sbin/route", ["-n", "get", t.ip]).out)
                if cur != gw { ops.append(.routeHostSet(ip: t.ip, gateway: gw)) }
                log.append("route-fix: \(t.host) (\(t.ip)) → \(gw)")
            }
        } else if !plan.need.isEmpty {
            log.append(String(localized: "route-fix skipped", bundle: .module))
        }
        if !ops.isEmpty { _ = try await priv(.batch(ops)) }
        return log
    }

    // MARK: WireGuard

    public func wgEndpointHost(_ p: Profile) async -> String? {
        guard let path = p.path else { return nil }
        var text = try? String(contentsOfFile: path, encoding: .utf8)
        if text == nil { text = await reader.readIfAvailable(.readWGConf(path: path))?.output }
        guard let ep = text.flatMap({ Parse.wgConf($0).endpoint }) else { return nil }
        // host:port або [v6]:port
        if ep.hasPrefix("[") { return nil }
        return ep.split(separator: ":").first.map(String.init)
    }

    public func wgUp(_ p: Profile) async throws {
        guard let path = p.path else { throw ActionError(String(localized: "config \(p.name).conf not found", bundle: .module)) }
        _ = try await priv(.wgUp(confPath: path))
    }

    public func wgDown(_ p: Profile) async throws {
        guard let path = p.path else { throw ActionError(String(localized: "config \(p.name).conf not found", bundle: .module)) }
        _ = try await priv(.wgDown(confPath: path))
    }

    // MARK: OpenVPN

    public func ovpnUp(_ p: Profile, username: String?, password: String?, timeout: Int,
                       progress: @escaping @Sendable (String) -> Void) async throws -> String? {
        guard let path = p.path, let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw ActionError(String(localized: "profile unavailable", bundle: .module))
        }
        let info = Parse.ovpnProfile(text)
        progress(String(localized: "Starting openvpn", bundle: .module))
        let logPath = try await priv(.ovpnStart(profilePath: path, username: info.needsAuth ? username : nil,
                                                password: info.needsAuth ? password : nil, addDev: !info.hasDev))
        let log = logPath.hasPrefix("/tmp/") ? logPath : "/tmp/openvpn-\(p.name).log"
        progress(String(localized: "TLS handshake", bundle: .module))
        let fail = try NSRegularExpression(pattern: Parse.ovpnFailPattern)
        let started = ProcessInfo.processInfo.systemUptime      // стінний час: читання логу теж рахується
        while ProcessInfo.processInfo.systemUptime - started < Double(timeout) {
            do { try await Task.sleep(for: .seconds(1)) } catch {
                // Скасовано (Cancel у вікні) — не лишати openvpn у retry-циклі.
                if let pid = ovpnPid(p.name) { _ = await runner.run(.ovpnStop(pid: pid)) }
                throw error
            }
            var t = try? String(contentsOfFile: log, encoding: .utf8)
            if t == nil { t = await reader.readIfAvailable(.readLog(path: log))?.output }
            guard let t else { continue }
            if t.contains("Initialization Sequence Completed") {
                return Parse.ovpnLog(t).dev
            }
            if fail.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil {
                let lines = t.split(separator: "\n").filter {
                    $0.range(of: Parse.ovpnFailPattern + "|ERROR", options: .regularExpression) != nil
                }.suffix(3)
                // Процес у retry-циклі тримав би --connect-retry-max; зупиняємо, щоб не висів.
                if let pid = ovpnPid(p.name) { _ = await runner.run(.ovpnStop(pid: pid)) }
                throw ActionError(lines.joined(separator: "\n"))
            }
        }
        // Не піднявся вчасно — кажемо «невдача», тож процес не має піднятися згодом сам.
        if let pid = ovpnPid(p.name) { _ = await runner.run(.ovpnStop(pid: pid)) }
        throw ActionError(String(localized: "the tunnel did not come up within \(timeout) s (log: \(log))", bundle: .module))
    }

    func ovpnPid(_ id: String) -> Int32? {
        (try? String(contentsOfFile: "/tmp/openvpn-\(id).pid", encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func wgDelete(_ p: Profile) async throws {
        guard let path = p.path else { throw ActionError(String(localized: "config \(p.name).conf not found", bundle: .module)) }
        _ = try await priv(.wgDelete(confPath: path))
    }

    /// Процес уже завершився (сам упав / зупинили з CLI) — це не помилка відключення.
    public func ovpnDown(pid: Int32) async throws {
        // Без root kill(0) для живого root-процесу дає EPERM; «немає» — лише ESRCH. І це не команда,
        // чий таймаут виглядав би як «процесу немає».
        if kill(pid, 0) != 0, errno == ESRCH { return }
        _ = try await priv(.ovpnStop(pid: pid))
    }

    // MARK: Defguard

    public func dgGUIRunning() async -> Bool {
        let rows = Parse.ps(await Shell.run("/bin/ps", ["-axww", "-o", "pid=,etime=,command="]).out)
        return rows.contains { $0.command == Paths.defguardBundleCLI }
    }

    /// Стан NE-сесії; nil — такої сесії немає, `dgUnknown` — система не відповіла (це не «відключено»).
    public func dgSessionState(_ name: String) async -> String? {
        let r = await Shell.run("/usr/sbin/scutil", ["--nc", "list"], timeout: 4)
        guard r.ok else { return Self.dgUnknown }
        return Parse.ncList(r.out).first { $0.name == name }?.state
    }
    static let dgUnknown = "unknown"

    /// Reasserting-и Defguard-сесій за останні `seconds` (системний лог, без sudo, ~1.5 с).
    public func dgReasserts(lastSeconds seconds: Int) async -> [String: [Date]] {
        let r = await Shell.run("/usr/bin/log", ["show", "--last", "\(seconds)s", "--style", "compact", "--predicate",
                                                 #"process == "nesessionmanager" AND eventMessage CONTAINS "]: status changed to reasserting""#],
                                timeout: 20)
        return Parse.ncReasserts(r.out)
    }

    /// Які маршрути стер Cisco за останні `seconds` (лог vpnagentd, без sudo, ~1.5 с).
    public func ciscoDeletedRoutes(lastSeconds seconds: Int) async -> [(net: String, iface: String)] {
        let r = await Shell.run("/usr/bin/log", ["show", "--last", "\(seconds)s", "--style", "compact", "--predicate",
                                                 #"process == "vpnagentd" AND eventMessage CONTAINS "deleted route""#],
                                timeout: 20)
        return Parse.ciscoDeletedRoutes(r.out)
    }

    /// Повернути стерті маршрути NE-тунелю.
    public func restoreTunnelRoutes(_ nets: [String], iface: String) async throws {
        let ops: [PrivOp] = nets.compactMap { n in
            let p = n.split(separator: "/")
            guard p.count == 2, let plen = Int(p[1]) else { return nil }
            return .routeNetAdd(net: String(p[0]), prefix: plen, iface: iface)
        }
        guard !ops.isEmpty else { return }
        _ = try await priv(ops.count == 1 ? ops[0] : .batch(ops))
    }

    /// Системний PAC на локальний проксі пріоритету тунелю; nil — повернути проксі, як були.
    public func setPAC(_ url: String?) async throws {
        _ = try await priv(.proxyPAC(url: url))
    }

    /// GUI Defguard зупиняє CLI-MFA-сесію і просить код у своєму вікні — закриваємо його
    /// (тунелі живуть у системному розширенні, не в GUI). Трей-застосунок інколи ігнорує quit → SIGTERM.
    public func dgQuitGUI() async {
        _ = await Shell.run("/usr/bin/osascript", ["-e", "quit app id \"net.defguard\""], timeout: 5)
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(500))
            if !(await dgGUIRunning()) { return }
        }
        let rows = Parse.ps(await Shell.run("/bin/ps", ["-axww", "-o", "pid=,etime=,command="]).out)
        for r in rows where r.command == Paths.defguardBundleCLI { kill(r.pid, SIGTERM) }
        try? await Task.sleep(for: .seconds(1))
    }

    public func dgUp(_ p: Profile, code: String?, cliPath: String) async throws {
        guard let cli = Paths.defguardCLI(cliPath) else { throw ActionError(String(localized: "defguard-client not found", bundle: .module)) }
        if await dgSessionState(p.name) == "Connected" { return }
        var args = ["connect", p.name]
        if p.dgKind == "tunnel" { args.append("--tunnel") }
        if let code, !code.isEmpty { args += ["--code", code] }
        let r = await Shell.runCancellable(cli, args, timeout: 60)
        try Task.checkCancellation()
        if !r.ok { throw ActionError("defguard-client: " + (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)) }
        // CLI друкує «Connected to…» одразу; правду каже лише стан сесії (dg_wait).
        var idle = 0
        var ok = false
        for _ in 0..<20 {
            let st = await dgSessionState(p.name)
            if st == "Connected" { ok = true; break }
            if st == "Disconnected" { idle += 1; if idle >= 3 { break } } else { idle = 0 }
            try await Task.sleep(for: .seconds(1))
        }
        guard ok else {
            let state = await dgSessionState(p.name) ?? "?"
            throw ActionError(String(localized: "session '\(p.name)' did not come up (state: \(state))", bundle: .module))
        }
        // GUI зупиняє CLI-MFA-сесію за мить після Connected.
        if p.mfa != nil, await dgGUIRunning() {
            try await Task.sleep(for: .seconds(2))
            if await dgSessionState(p.name) != "Connected" {
                throw ActionError(String(localized: "Defguard.app stopped '\(p.name)' and asks for MFA in its own window", bundle: .module))
            }
        }
    }

    /// Відключити й дочекатися Disconnected (інакше dgUp при перепідключенні вважає, що вже up).
    /// CLI судить за своєю БД, а не за NE: протухлу MFA-сесію (пір видалено на gateway, NE каже
    /// Connected) він вважає відключеною — друкує «'X' is not currently connected» з exit 0 і stop
    /// не шле. Тож правда — `scutil --nc list`, а якщо сесія жива — `scutil --nc stop` (як без CLI).
    public func dgDown(_ name: String, kind: String?, cliPath: String) async throws {
        if let cli = Paths.defguardCLI(cliPath) {
            var args = ["disconnect", name]
            if kind == "tunnel" { args.append("--tunnel") }
            // Після сну CLI може зависнути (протухла сесія) — недовго: scutil нижче надійніший.
            _ = await Shell.run(cli, args, timeout: 12)
            if try await dgWaitDisconnected(name, seconds: 5) { return }
        }
        if let s = Parse.ncList(await Shell.run("/usr/sbin/scutil", ["--nc", "list"]).out).first(where: { $0.name == name }),
           s.state != "Disconnected" {
            _ = await Shell.run("/usr/sbin/scutil", ["--nc", "stop", s.uuid])
        }
        if try await dgWaitDisconnected(name, seconds: 10) { return }
        let state = await dgSessionState(name) ?? "?"
        throw ActionError(String(localized: "session '\(name)' did not disconnect (state: \(state))", bundle: .module))
    }

    /// Сесії немає або вона Disconnected — опитування кожні 0.5 с.
    private func dgWaitDisconnected(_ name: String, seconds: Int) async throws -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + Double(seconds)
        while true {
            if await dgSessionState(name) ?? "Disconnected" == "Disconnected" { return true }
            guard ProcessInfo.processInfo.systemUptime < end else { return false }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: Cisco

    public func ciscoGUIRunning() async -> Bool {
        let rows = Parse.ps(await Shell.run("/bin/ps", ["-axww", "-o", "pid=,etime=,command="]).out)
        return rows.contains { $0.command.contains("Cisco Secure Client.app/Contents/MacOS/Cisco Secure Client") }
    }

    public func ciscoQuitGUI() async {
        _ = await Shell.run("/usr/bin/osascript", ["-e", "quit app \"Cisco Secure Client\""])
        try? await Task.sleep(for: .seconds(1))
    }

    /// Підключення в застосунку: `vpn -s` + відповіді на його запити.
    /// true = сервер просив другий фактор (Duo/OTP).
    @discardableResult
    public func ciscoConnect(_ c: CiscoCredentials, onEvent: @escaping @Sendable (CiscoDriver.Event) -> Void) async throws -> Bool {
        guard let cli = Shell.which(Paths.ciscoCLI) else { throw ActionError(String(localized: "Cisco CLI not found", bundle: .module)) }
        return try await CiscoDriver.connect(cli: cli, c, onEvent: onEvent)
    }

    /// Хост живої Cisco-сесії (агент тримає лише одну).
    public func ciscoConnectedHost() async -> String? {
        guard let cli = Shell.which(Paths.ciscoCLI) else { return nil }
        return Parse.ciscoConnectedHost(await Shell.run(cli, ["-s", "state"], timeout: 8).out)
    }

    /// Групи з сервера до автентифікації. Після обриву скидаємо агент із «connecting»,
    /// але ніколи не чіпаємо живу сесію.
    public func ciscoProbeGroups(_ host: String) async throws -> CiscoDriver.GroupProbe {
        guard let cli = Shell.which(Paths.ciscoCLI) else { throw ActionError(String(localized: "Cisco CLI not found", bundle: .module)) }
        if Parse.ciscoConnectedHost(await Shell.run(cli, ["-s", "state"], timeout: 8).out) != nil {
            throw ActionError(String(localized: "Cisco is already connected — not probing groups so the session isn't dropped", bundle: .module))
        }
        // Прибирання — синхронно, до повернення: відкладений `disconnect` прилітав посеред наступної
        // перевірки або справжнього connect і обривав її («Отримую групи…» до таймауту).
        func cleanup() async {
            let st = await Shell.run(cli, ["-s", "state"], timeout: 8).out
            if Parse.ciscoConnectedHost(st) == nil, !st.contains("state: Disconnected") {
                _ = await Shell.run(cli, ["-s", "disconnect"], timeout: 15)
            }
        }
        do {
            let r = try await CiscoDriver.probeGroups(cli: cli, host: host)
            await cleanup()
            return r
        } catch {
            await cleanup()
            throw error
        }
    }

    /// Запасний шлях: інтерактивно в Terminal (vpn сам питає group/user/password/banner).
    public func ciscoConnectInTerminal(_ host: String) async throws {
        guard let cli = Shell.which(Paths.ciscoCLI) else { throw ActionError(String(localized: "Cisco CLI not found", bundle: .module)) }
        let cmd = "\(shq(cli)) connect \(shq(host))"
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"\nend tell"
        let r = await Shell.run("/usr/bin/osascript", ["-e", script])
        if !r.ok { throw ActionError(r.err) }
    }

    /// Після скасованого підключення до `host`: агент «connecting» або вже під'єднаний саме туди —
    /// розірвати; живу сесію до *іншого* хоста (перемикання не дійшло до disconnect) не чіпати.
    public func ciscoAbort(host: String) async {
        guard let cli = Shell.which(Paths.ciscoCLI) else { return }
        CiscoDriver.reapOrphans(cli: cli)
        let st = await Shell.run(cli, ["-s", "state"], timeout: 8).out
        let bare = { (h: String) in String(h.lowercased().split(separator: ":").first ?? "") }
        if let live = Parse.ciscoConnectedHost(st) {
            guard bare(live) == bare(host) else { return }
        } else if st.contains("state: Disconnected") {
            return
        }
        _ = await Shell.run(cli, ["disconnect"], timeout: 30)
    }

    public func ciscoDisconnect() async throws {
        guard let cli = Shell.which(Paths.ciscoCLI) else { throw ActionError(String(localized: "Cisco CLI not found", bundle: .module)) }
        let r = await Shell.run(cli, ["disconnect"], timeout: 30)
        // Код виходу CLI — не доказ: правда — запис агента в SCDynamicStore, а потім `state`.
        let store = SystemStore()
        if r.ok, store.ciscoInterface == nil { return }
        let end = ProcessInfo.processInfo.systemUptime + 10
        repeat {
            if Parse.ciscoDisconnected(await Shell.run(cli, ["-s", "state"], timeout: 6).out) { return }
            try await Task.sleep(for: .milliseconds(500))
        } while ProcessInfo.processInfo.systemUptime < end
        let why = (r.out + r.err).trimmingCharacters(in: .whitespacesAndNewlines)
        throw ActionError(String(localized: "Cisco did not confirm the disconnect", bundle: .module) + (r.ok || why.isEmpty ? "" : ":\n" + why))
    }

    // MARK: DNS

    /// restore_dns: RESTORE_DNS на DNS_SERVICES + purge осиротілих + flush.
    public func restoreDNS(_ c: RepoConfig, orphans: [String]) async throws {
        guard !c.restoreDNS.isEmpty else { return }
        let available = await services().map(\.name)
        var ops: [PrivOp] = c.dnsServices.filter(available.contains).map { .dnsSet(service: $0, servers: c.restoreServers) }
        if !orphans.isEmpty { ops.append(.dnsPurge(uuids: orphans)) }
        ops.append(.dnsFlush)
        _ = try await priv(.batch(ops))
    }

    public func dnsFlush() async throws { _ = try await priv(.dnsFlush) }

    /// DNSGuard.plan → один запит: bounce кожного сервісу на еталон + purge + flush.
    public func restoreServiceDNS(_ plan: [String: [String]], orphans: [String]) async throws {
        var ops: [PrivOp] = plan.keys.sorted().map { .dnsSet(service: $0, servers: plan[$0]!) }
        if !orphans.isEmpty { ops.append(.dnsPurge(uuids: orphans)) }
        ops.append(.dnsFlush)
        _ = try await priv(.batch(ops))
    }

    /// Хвіст cmd_dns_fix: purge осиротілих + bounce реального сервісу + flush — одним запитом.
    public func repairDNS(service: String, servers: [String], orphans: [String]) async throws -> String {
        var ops: [PrivOp] = []
        if !orphans.isEmpty { ops.append(.dnsPurge(uuids: orphans)) }
        ops += [.dnsSet(service: service, servers: servers), .dnsFlush]
        return try await priv(.batch(ops))
    }

    public func setDNS(services: [String], servers: [String]) async throws {
        _ = try await priv(.batch(services.map { .dnsSet(service: $0, servers: servers) } + [.dnsFlush]))
    }

    /// `source`: адреса NE-тунелю, чий резолвер це. mDNSResponder шле запити до такого резолвера
    /// scoped на його інтерфейс (`if_index` у `scutil --dns`), тож вони йдуть у тунель навіть коли
    /// таблиця маршрутів веде цю адресу в інший VPN (Cisco стер маршрути Defguard). Звичайний `dig`
    /// пішов би за таблицею і показав би «мертвий» живий DNS; `-b` дає той самий scoped-шлях.
    public func dnsProbe(_ server: String, source: String? = nil) async -> Bool {
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/dig") {
            let bind = source.map { ["-b", $0] } ?? []
            return await Shell.run("/usr/bin/dig", bind + ["+time=2", "+tries=1", "+short", "@\(server)", "apple.com"], timeout: 5).ok
        }
        return await Shell.run("/usr/bin/nslookup", ["-timeout=2", "-retry=1", "apple.com", server], timeout: 5).ok
    }

    public func probeAll(_ servers: [String], sources: [String: String] = [:]) async -> [String: Bool] {
        await withTaskGroup(of: (String, Bool).self) { g in
            for s in servers { g.addTask { (s, await self.dnsProbe(s, source: sources[s])) } }
            var out: [String: Bool] = [:]
            for await (s, ok) in g { out[s] = ok }
            return out
        }
    }

    public struct TunnelProc: Hashable, Sendable {
        public var pid: Int32
        public var command: String
        public var label: String
        public var isDaemon: Bool
    }

    /// vpn_tunnel_procs + vpn_proc_role.
    public func tunnelProcs() async -> [TunnelProc] {
        let rows = Parse.ps(await Shell.run("/bin/ps", ["-axww", "-o", "pid=,etime=,command="]).out)
        return rows.filter {
            $0.command.range(of: #"SystemExtensions/.*(vpn|wireguard|tunnel|anyconnect)|vpnagentd"#, options: [.regularExpression, .caseInsensitive]) != nil
                && !$0.command.lowercased().contains("security-monitor")
        }.map { r in
            let c = r.command.lowercased()
            let (label, daemon): (String, Bool) =
                c.contains("vpnagentd") || c.contains("acsockext") || c.contains("anyconnect") ? (String(localized: "Cisco daemon (background)", bundle: .module), true)
                : c.contains("clearvpn") ? ("ClearVPN", false)
                : c.contains("wireguard") ? (String(localized: "NE WireGuard tunnel", bundle: .module), false)
                : c.contains("forti") ? ("FortiClient", false)
                : (String(localized: "NE VPN tunnel", bundle: .module), false)
            return TunnelProc(pid: r.pid, command: r.command, label: label, isDaemon: daemon)
        }
    }

    public func killProcs(_ pids: [Int32]) async throws {
        _ = try await priv(.batch(pids.map { .killPid(pid: $0) }))
    }

    public func splitRules() -> [(domain: String, servers: [String])] {
        let dir = "/etc/resolver"
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { f in
            let t = (try? String(contentsOfFile: "\(dir)/\(f)", encoding: .utf8)) ?? ""
            let s = t.split(separator: "\n").compactMap { l -> String? in
                let p = l.split(separator: " ")
                return p.first == "nameserver" && p.count > 1 ? String(p[1]) : nil
            }
            return (f, s)
        }
    }

    public func splitAdd(_ domain: String, _ servers: [String]) async throws { _ = try await priv(.resolverSet(domain: domain, servers: servers)) }

    /// Редагування правила: новий домен/сервери одним запитом (старий файл прибирається, якщо домен змінено).
    public func splitReplace(old: String, domain: String, servers: [String]) async throws {
        var ops: [PrivOp] = [.resolverSet(domain: domain, servers: servers)]
        if old != domain { ops.append(.resolverRemove(domain: old)) }
        _ = try await priv(.batch(ops))
    }

    /// `iface`: utun NE-тунелю, чий це DNS — резолвер прив'язується до нього (scoped).
    public func setPrimaryDNS(_ servers: [String]?, iface: String? = nil) async throws {
        _ = try await priv(servers.map { .dnsOverride(servers: $0, iface: iface) } ?? .dnsOverrideClear)
    }
    public func splitRemove(_ domain: String) async throws { _ = try await priv(.resolverRemove(domain: domain)) }

    /// Automatic split DNS: записати / прибрати керовані правила одним запитом.
    public func splitApply(_ plan: AutoSplitPlan) async throws {
        let ops: [PrivOp] = plan.apply.sorted { $0.key < $1.key }.map { .resolverSet(domain: $0.key, servers: $0.value) }
            + plan.park.map { .resolverRemove(domain: $0) }
        guard !ops.isEmpty else { return }
        _ = try await priv(ops.count == 1 ? ops[0] : .batch(ops))
    }

    // MARK: Мережа

    public func services() async -> [NetworkService] {
        Parse.serviceOrder(await Shell.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).out)
    }

    public func serviceDNS(_ svc: String) async -> [String] {
        let o = await Shell.run("/usr/sbin/networksetup", ["-getdnsservers", svc]).out
        return o.contains("aren't any") ? [] : o.split(separator: "\n").map(String.init)
    }

    /// net_iface_online: ping через інтерфейс, фолбек HTTP (ICMP подекуди ріжуть).
    public func ifaceOnline(_ dev: String) async -> Bool {
        guard !dev.isEmpty else { return false }
        async let a = Shell.run("/sbin/ping", ["-c1", "-W", "1200", "-b", dev, "1.1.1.1"], timeout: 3)
        async let b = Shell.run("/sbin/ping", ["-c1", "-W", "1200", "-b", dev, "8.8.8.8"], timeout: 3)
        let (ra, rb) = await (a, b)
        if ra.ok || rb.ok { return true }
        return await Shell.run("/usr/bin/curl", ["-sfm", "3", "--interface", dev, "http://captive.apple.com/hotspot-detect.html"], timeout: 5).ok
    }

    public func moveToTop(_ name: String) async throws {
        let all = await services().map(\.name)
        guard all.contains(name) else { throw ActionError(String(localized: "no such service: \(name)", bundle: .module)) }
        _ = try await priv(.orderServices(names: [name] + all.filter { $0 != name }))
    }

    /// net_auto. Повертає текст результату.
    public func netAuto(primaryIface: String?) async throws -> String {
        guard let primary = primaryIface else { throw ActionError(String(localized: "no primary interface — the network is down", bundle: .module)) }
        if primary.hasPrefix("utun") { throw ActionError(String(localized: "the default route is held by VPN tunnel \(primary) — not a service order issue (see DNS Fix)", bundle: .module)) }
        if await ifaceOnline(primary) { return String(localized: "Primary \(primary) has internet — nothing to change", bundle: .module) }
        let ips = Interfaces.ipv4()
        for s in await services() where s.enabled && !s.device.isEmpty && s.device != primary && ips[s.device] != nil {
            if await ifaceOnline(s.device) {
                try await moveToTop(s.name)
                return String(localized: "“\(s.name)” moved to the top of the service order", bundle: .module)
            }
        }
        throw ActionError(String(localized: "no other interface can reach the network either", bundle: .module))
    }

    func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
