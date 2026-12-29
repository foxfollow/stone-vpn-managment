import Foundation
import StoneVPNShared

/// Root-читання, що *ніколи* не питає пароль: повертає nil, якщо helper не встановлено.
public protocol PrivilegedReader: Sendable {
    func readIfAvailable(_ op: PrivOp) async -> PrivResult?
}

public enum Paths {
    public static let wgDirs = WGPaths.dirs
    public static let wgRun = "/var/run/wireguard"
    public static let ciscoCLI = ["/opt/cisco/secureclient/bin/vpn", "/opt/cisco/anyconnect/bin/vpn"]
    public static let defguardBundleCLI = "/Applications/Defguard.app/Contents/MacOS/defguard-client"

    /// dg_cli: спершу бандл, потім DEFGUARD_CLI / PATH; симлінки розгортаються —
    /// NetworkExtension шукає бандл за шляхом exec.
    public static func defguardCLI(_ configured: String) -> String? {
        for c in [defguardBundleCLI, configured, "/opt/homebrew/bin/defguard-client", "/usr/local/bin/defguard-client"] where !c.isEmpty {
            let real = URL(fileURLWithPath: c).resolvingSymlinksInPath().path
            if FileManager.default.isExecutableFile(atPath: real) { return real }
        }
        return nil
    }
}

public final class StatusReader: @unchecked Sendable {
    public let store = SystemStore()
    private let dgProfiles = SlowCache<[Profile]>()
    private let ciscoHosts = SlowCache<[String]>()
    private let priv: PrivilegedReader

    /// Останні вдалі відповіді. Таймаут команди (після сну — звична річ) не має виглядати як «маршрути
    /// зникли» чи «тунель упав»: на цьому тримаються ремонти DNS і маршрутів.
    private struct LastKnown {
        var rows: [RouteRow] = []
        var procs: [Parse.PSRow] = []
        var dgList: [Parse.NCSession] = []
        var dgStatus: [String: String] = [:]     // uuid → вивід `scutil --nc status`
        var ciscoHost: String?
    }
    private let lock = NSLock()
    private var last = LastKnown()

    public init(priv: PrivilegedReader) { self.priv = priv }

    /// Те, що дав один бекенд; збирається паралельно, тож завислий клієнт не затримує інших.
    private struct Part: Sendable {
        var profiles: [Profile]?
        var sessions: [Session] = []
        var owners: [String: String] = [:]   // utun → підпис власника
        var wgDir: String?
    }

    public func snapshot(config c: RepoConfig, forceSlow: Bool = false) async -> Snapshot {
        var s = Snapshot()
        s.disabled = c.disabled
        async let netstatOut = Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 4)
        async let psOut = Shell.run("/bin/ps", ["-axww", "-o", "pid=,etime=,command="], timeout: 4)
        let utuns = Interfaces.liveUtuns()
        let (nr, pr) = await (netstatOut, psOut)
        let (rows, procs) = lock.withLock {
            if nr.ok { last.rows = Parse.netstat(nr.out) }
            if pr.ok { last.procs = Parse.ps(pr.out) }
            return (last.rows, last.procs)
        }
        s.network = store.network()
        s.network.splitDefault = Parse.splitDefault(rows)
        if let d = rows.first(where: { $0.dest == "default" && !$0.flags.contains("I") }) ?? rows.first(where: { $0.dest == "default" }) {
            s.network.defaultRouteIface = d.iface
            s.network.defaultRouteGateway = Parse.ipv4(d.gateway) != nil ? d.gateway : nil
        }

        async let wg = c.isOn(.wireguard) ? wireguard(rows, utuns) : nil
        async let ov = c.isOn(.openvpn) ? openvpn(c, procs, rows, utuns) : nil
        async let dg = c.isOn(.defguard) ? defguard(c, rows, utuns, force: forceSlow) : nil
        async let cs = c.isOn(.cisco) ? cisco(rows, utuns, force: forceSlow) : nil
        var owners: [String: String] = [:]
        for (b, part) in await [(Backend.wireguard, wg), (.openvpn, ov), (.defguard, dg), (.cisco, cs)] {
            guard let part else { continue }
            if let p = part.profiles { s.profiles[b] = p }
            if b == .wireguard { s.wgDir = part.wgDir }
            s.sessions += part.sessions
            owners.merge(part.owners) { _, new in new }
        }

        // ── Сторонні тунелі та таблиця маршрутів ──
        let appHint = Self.foreignVPNApp(procs)
        for (u, ip) in utuns.sorted(by: { $0.key < $1.key }) {
            if owners[u] == nil, let svc = store.foreignService(of: u) {
                let f = store.foreignLabel(svc, appHint: appHint)
                owners[u] = f
                var ses = Session(backend: nil, name: f, state: .up, iface: u, address: ip)
                ses.routes = Parse.ifaceRoutes(rows, iface: u, own: ip).map(\.dest)
                ses.dnsServers = store.serviceDNS(svc)
                s.foreign.append(ses)
            }
            s.routeGroups.append(RouteGroup(iface: u, address: ip, owner: owners[u],
                                            routes: Parse.ifaceRoutes(rows, iface: u, own: ip)))
        }
        s.routeFixRoutes = Parse.routeFixRows(rows)
        s.routes = rows

        // Власник глобального резолвера людською мовою (dns_owner_hint).
        func label(_ o: String) -> String? {
            if o == "com.cisco.anyconnect" { return "Cisco Secure Client" }
            if o == HelperConst.dnsOverrideService { return String(localized: "StoneVPN (chosen primary DNS)", bundle: .module) }
            if Parse.isUUID(o) {
                if let i = store.dnsInterface(uuid: o), Parse.isTunnelIface(i) { return owners[i] ?? String(localized: "tunnel \(i)", bundle: .module) }
                return store.serviceName(o)
            }
            return o
        }
        if let o = s.network.dnsOwner { s.network.dnsOwnerLabel = label(o) }
        for o in s.network.catchAllOthers + s.network.displacedDNS { s.network.dnsServiceLabels[o] = label(o) ?? o }
        s.updated = Date()
        return s
    }

    /// Відомий VPN-застосунок, якщо запущений рівно один — назва для безіменного сервісу
    /// (персональний IKEv2-VPN не має Setup-запису, лише UUID).
    static func foreignVPNApp(_ procs: [Parse.PSRow]) -> String? {
        let known = [("clearvpn", "ClearVPN"), ("forticlient", "FortiClient"), ("protonvpn", "Proton VPN"),
                     ("nordvpn", "NordVPN"), ("expressvpn", "ExpressVPN"), ("surfshark", "Surfshark")]
        let seen = Set(known.compactMap { k, title in procs.contains { $0.command.lowercased().contains(k) } ? title : nil })
        return seen.count == 1 ? seen.first : nil
    }

    // MARK: бекенди

    private func wireguard(_ rows: [RouteRow], _ utuns: [String: String]) async -> Part {
        var out = Part()
        let (dir, names) = await wgConfigs()
        out.wgDir = dir
        out.profiles = names.map { n in Profile(backend: .wireguard, name: n, path: dir.map { "\($0)/\(n).conf" }) }
        for (name, iface) in await wgActive() {
            var ses = Session(backend: .wireguard, name: name, state: .up, iface: iface, address: iface.flatMap { utuns[$0] })
            if let iface {
                out.owners[iface] = "WireGuard \(name)"
                ses.routes = Parse.ifaceRoutes(rows, iface: iface, own: utuns[iface]).map(\.dest)
                if let m = (try? FileManager.default.attributesOfItem(atPath: "\(Paths.wgRun)/\(iface).sock"))?[.modificationDate] as? Date {
                    ses.elapsed = Self.since(m)
                }
            }
            out.sessions.append(ses)
        }
        return out
    }

    private func openvpn(_ c: RepoConfig, _ procs: [Parse.PSRow], _ rows: [RouteRow], _ utuns: [String: String]) async -> Part {
        var out = Part()
        out.profiles = ovpnProfiles(c.ovpnProfilesDir)
        for inst in Parse.ovpnInstances(procs) {
            var text: String?
            if let log = inst.log {
                text = try? String(contentsOfFile: log, encoding: .utf8)
                if text == nil { text = await priv.readIfAvailable(.readLog(path: log))?.output }
            }
            var ses = Session(backend: .openvpn, name: inst.id, state: .unknown)
            ses.pid = inst.pid
            ses.elapsed = Parse.prettyElapsed(inst.elapsed)
            if let text {
                let st = Parse.ovpnLog(text)
                ses.state = Self.ovpnState(st, exists: Interfaces.exists)
                if ses.state == .up, let dev = st.dev {
                    ses.iface = dev
                    ses.address = utuns[dev]
                    out.owners[dev] = "OpenVPN \(inst.id)"
                    ses.routes = Parse.ifaceRoutes(rows, iface: dev, own: utuns[dev]).map(\.dest)
                }
            }
            out.sessions.append(ses)
        }
        return out
    }

    /// Лог — історія: «Initialization Sequence Completed» лишається в ньому й тоді, коли utun уже зник.
    static func ovpnState(_ st: Parse.OvpnLogState, exists: (String) -> Bool) -> SessionState {
        guard st.up else { return .connecting(st.error) }
        if let dev = st.dev, !exists(dev) { return .connecting(String(localized: "interface \(dev) is gone", bundle: .module)) }
        return .up
    }

    private func defguard(_ c: RepoConfig, _ rows: [RouteRow], _ utuns: [String: String], force: Bool) async -> Part {
        var out = Part()
        if let cli = Paths.defguardCLI(c.defguardCLI) {
            out.profiles = await dgProfiles.get(force: force) {
                let r = await Shell.run(cli, ["list", "--json"], timeout: 10)
                return r.ok ? Parse.defguardList(Data(r.out.utf8)) : nil
            } ?? []
        }
        let r = await Shell.run("/usr/sbin/scutil", ["--nc", "list"], timeout: 4)
        let list = lock.withLock {
            if r.ok { last.dgList = Parse.ncList(r.out) }
            return last.dgList
        }
        for nc in list where nc.state != "Disconnected" {
            var ses = Session(backend: .defguard, name: nc.name, state: nc.state == "Connected" ? .up : .connecting(nil))
            ses.unconfirmed = !r.ok
            if nc.state == "Connected" {
                let q = await Shell.run("/usr/sbin/scutil", ["--nc", "status", nc.uuid], timeout: 4)
                let st = lock.withLock {
                    if q.ok { last.dgStatus[nc.uuid] = q.out }
                    return last.dgStatus[nc.uuid] ?? q.out
                }
                if !q.ok { ses.unconfirmed = true }
                let info = Parse.ncStatus(st)
                ses.declaredRoutes = Parse.ncStatusRoutes(st)
                ses.iface = info.iface
                ses.address = info.address
                ses.dnsServers = info.dns
                if let i = info.iface {
                    out.owners[i] = "Defguard \(nc.name)"
                    ses.routes = Parse.ifaceRoutes(rows, iface: i, own: utuns[i]).map(\.dest)
                }
            }
            out.sessions.append(ses)
        }
        return out
    }

    private func cisco(_ rows: [RouteRow], _ utuns: [String: String], force: Bool) async -> Part? {
        guard let cli = Shell.which(Paths.ciscoCLI) else { return nil }
        var out = Part()
        // Обидва запити йдуть до агента ~2 с кожен — паралельно.
        async let known = ciscoHosts.get(force: force) {
            let r = await Shell.run(cli, ["-s", "hosts"], timeout: 10)
            return r.ok ? Parse.ciscoHosts(r.out) : nil
        }
        let state = await Shell.run(cli, ["-s", "state"], timeout: 8)
        let hosts = await known ?? []
        out.profiles = hosts.map { Profile(backend: .cisco, name: $0, endpoint: $0) }
        let iface = store.ciscoInterface
        let answered = !state.timedOut && Parse.ciscoAnswered(state.out)
        let host: String? = lock.withLock {
            // Агент мовчить: сесія лишається, лише поки живий її інтерфейс.
            if answered { last.ciscoHost = Parse.ciscoConnectedHost(state.out) }
            else if iface.flatMap({ utuns[$0] }) == nil { last.ciscoHost = nil }
            return last.ciscoHost
        }
        guard let host else { return out }
        // Хости в профілі можуть мати :port — порівнюємо без нього.
        let name = hosts.first { $0.split(separator: ":").first.map(String.init) == host } ?? host
        var ses = Session(backend: .cisco, name: name, state: .up)
        ses.unconfirmed = !answered
        if let i = iface {
            ses.iface = i
            ses.address = utuns[i]
            out.owners[i] = "Cisco Secure Client"
            ses.routes = Parse.ifaceRoutes(rows, iface: i, own: utuns[i]).map(\.dest)
        }
        out.sessions.append(ses)
        return out
    }

    // MARK: WireGuard

    /// wg_config_dir + wg_list_configs; root-only теки — через helper (якщо є).
    func wgConfigs() async -> (String?, [String]) {
        let fm = FileManager.default
        func confs(_ d: String) -> [String]? {
            guard let items = try? fm.contentsOfDirectory(atPath: d) else { return nil }
            return items.filter { $0.hasSuffix(".conf") }.map { String($0.dropLast(5)) }.sorted()
        }
        var unreadable = false
        for d in Paths.wgDirs where fm.fileExists(atPath: d) {
            if let c = confs(d) { if !c.isEmpty { return (d, c) } } else { unreadable = true }
        }
        if unreadable, let r = await priv.readIfAvailable(.wgConfigs), r.ok, !r.output.isEmpty {
            let l = r.output.split(separator: "\n").map(String.init)
            return (l.first, Array(l.dropFirst()))
        }
        return (Paths.wgDirs.first { fm.fileExists(atPath: $0) }, [])
    }

    /// Лише живі: `.name` без інтерфейсу лишає аварійно зупинений wireguard-go, і wg-quick такий тунель
    /// теж не вважає піднятим (він вимагає ще й `.sock`).
    func wgActive() async -> [(String, String?)] {
        let socks = (try? FileManager.default.contentsOfDirectory(atPath: Paths.wgRun))?
            .filter { $0.hasSuffix(".sock") }.map { String($0.dropLast(5)) }
        return Self.wgAlive(await wgMapping(), socks: socks, exists: Interfaces.exists)
    }

    /// `socks` nil — теку не прочитати; тоді вирішує лише існування інтерфейсу.
    static func wgAlive(_ map: [(String, String?)], socks: [String]?, exists: (String) -> Bool) -> [(String, String?)] {
        map.filter { _, iface in
            if let iface { return exists(iface) && socks?.contains(iface) != false }
            return socks?.isEmpty != true          // інтерфейс невідомий, але якийсь тунель є
        }
    }

    /// wg_active_map: <name>.name містить utunN. Файли бувають root 400 — тоді
    /// helper, інакше ім'я відоме, лише коли тунель один (як utun_owner у bash).
    private func wgMapping() async -> [(String, String?)] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: Paths.wgRun) else {
            if let r = await priv.readIfAvailable(.wgRuntime), r.ok { return Self.parseRuntime(r.output) }
            return []
        }
        let names = items.filter { $0.hasSuffix(".name") }.map { String($0.dropLast(5)) }.sorted()
        let socks = items.filter { $0.hasSuffix(".sock") }.map { String($0.dropLast(5)) }
        var out: [(String, String?)] = []
        var unread: [String] = []
        for n in names {
            if let c = try? String(contentsOfFile: "\(Paths.wgRun)/\(n).name", encoding: .utf8) {
                out.append((n, c.trimmingCharacters(in: .whitespacesAndNewlines)))
            } else { unread.append(n) }
        }
        if !unread.isEmpty {
            if let r = await priv.readIfAvailable(.wgRuntime), r.ok { return Self.parseRuntime(r.output) }
            let known = Set(out.compactMap(\.1))
            let freeSocks = socks.filter { !known.contains($0) }
            for n in unread { out.append((n, unread.count == 1 && freeSocks.count == 1 ? freeSocks[0] : nil)) }
        }
        return out
    }

    static func parseRuntime(_ s: String) -> [(String, String?)] {
        s.split(separator: "\n").compactMap { l in
            let p = l.split(separator: " ").map(String.init)
            return p.count == 2 ? (p[0], p[1]) : nil
        }
    }

    // MARK: OpenVPN

    func ovpnProfiles(_ dir: String) -> [Profile] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        // Файли названі ms-мітками часу; людські назви — у config.json GUI поруч із profiles/.
        let config = URL(fileURLWithPath: dir).deletingLastPathComponent().appendingPathComponent("config.json")
        let titles = (try? Data(contentsOf: config)).map(Parse.ovpnConnectTitles) ?? [:]
        return items.filter { $0.hasSuffix(".ovpn") }.sorted().map { f in
            let path = "\(dir)/\(f)"
            var p = Profile(backend: .openvpn, name: String(f.dropLast(5)), path: path)
            if let text = try? String(contentsOfFile: path, encoding: .utf8) {
                let info = Parse.ovpnProfile(text)
                p.needsAuth = info.needsAuth
                p.remotes = Array(Set(info.remotes.map(\.host))).sorted()
                if let r = info.remotes.first { p.endpoint = "\(r.host):\(r.port)" + (r.proto.map { " \($0)" } ?? "") }
                if p.title == nil, p.name.allSatisfy(\.isNumber), let r = info.remotes.first { p.title = "\(r.host):\(r.port)" }
            }
            p.title = titles[p.name] ?? p.title
            return p
        }
    }

    static func since(_ d: Date) -> String {
        let t = Int(Date().timeIntervalSince(d))
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        if h >= 24 { return Parse.withDays(String(h / 24), String(format: "%02d:%02d", h % 24, m)) }
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
