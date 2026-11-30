import Foundation

/// Split-DNS (/etc/resolver/<domain>) проти серверів самих VPN.
///
/// Пастка: правило `example.com → 10.x` (DNS усередині тунелю) ловить і `vpn.example.com` —
/// сервер, до якого тунель тільки-но має підключитись. Поки тунель лежить, 10.x мовчить,
/// mDNSResponder чекає таймаут, і VPN «не бачить» власного сервера (Defguard: «One or more
/// external services are unavailable», бо MFA-proxy `proxy.example.com` теж не резолвиться).
extension Parse {
    /// `host:port`, `[v6]:port`, `host:port udp`, `https://host/` → host (lowercased).
    public static func endpointHost(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if let r = t.range(of: "://") { t = String(t[r.upperBound...]) }
        t = String(t.split(separator: " ").first ?? "")
        t = String(t.split(separator: "/", omittingEmptySubsequences: false).first ?? "")
        if t.hasPrefix("[") {
            return String(t.dropFirst().split(separator: "]").first ?? "").lowercased()
        }
        // Більше однієї «:» — голий IPv6 без порту.
        if t.filter({ $0 == ":" }).count == 1 { t = String(t.split(separator: ":").first ?? "") }
        if t.hasSuffix(".") { t.removeLast() }
        return t.lowercased()
    }

    /// Правило, яке ловить `host`: домен = host або його суфікс по крапці; найдовший виграє
    /// (так само обирає resolver mDNSResponder).
    public static func splitRule(covering host: String,
                                 in rules: [(domain: String, servers: [String])]) -> (domain: String, servers: [String])? {
        let h = endpointHost(host)
        guard !h.isEmpty, ipv4(h) == nil, !h.contains(":") else { return nil }
        return rules
            .filter { r in
                let d = r.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return !d.isEmpty && (h == d || h.hasSuffix("." + d))
            }
            .max { $0.domain.count < $1.domain.count }
    }

    /// RFC 1918 / CGNAT (100.64/10) / link-local: такий DNS зазвичай досяжний лише крізь тунель.
    public static func isPrivateIPv4(_ s: String) -> Bool {
        guard let v = ipv4(s) else { return false }
        return v >> 24 == 10
            || v >> 20 == 0xAC1          // 172.16.0.0/12
            || v >> 16 == 0xC0A8         // 192.168.0.0/16
            || v >> 22 == 0x191          // 100.64.0.0/10
            || v >> 16 == 0xA9FE         // 169.254.0.0/16
    }

    /// IPv6 ULA (fc00::/7) — той самий випадок, що й приватний IPv4.
    public static func isPrivateIPv6(_ s: String) -> Bool {
        let l = s.lowercased()
        return l.contains(":") && (l.hasPrefix("fc") || l.hasPrefix("fd"))
    }

    /// Сервери VPN, які ловить правило `domain` (вхід: host → назва профілю).
    public static func splitCoveredServers(domain: String, servers: [String],
                                           vpnHosts: [String: String]) -> [(host: String, owner: String)] {
        // Публічний DNS (8.8.8.8) знайде сервер і без тунелю — пастки немає.
        guard !servers.isEmpty, servers.allSatisfy({ isPrivateIPv4($0) || isPrivateIPv6($0) }) else { return [] }
        let rule = [(domain: domain, servers: servers)]
        return vpnHosts.keys.sorted()
            .filter { splitRule(covering: $0, in: rule) != nil }
            .map { ($0, vpnHosts[$0] ?? "") }
    }
}

/// Automatic split DNS: правило на DNS тунелю живе в /etc/resolver лише поки тунель, що несе
/// цей DNS, піднятий. Інакше воно ловить сервер самого VPN, і той не підключається.
///
/// Керує лише своїми правилами: створеними з галочкою «лише поки тунель піднятий» або адоптованими
/// пастками (ловлять сервер VPN, усі DNS приватні *і мовчать*). Правило, з якого користувач зняв
/// галочку (`manual`), не адоптується. Паркується лише правило, чий DNS справді не відповідає
/// (probe), — LAN-DNS на 10.x/192.168.x, що відповідає без тунелю, лишається на місці.
public struct AutoSplitPlan: Equatable, Sendable {
    /// Записати (тунель, що несе DNS, піднявся).
    public var apply: [String: [String]] = [:]
    /// Прибрати з /etc/resolver (тунель лежить, DNS мовчить) — правило повернеться.
    public var park: [String] = []
    /// Ручні правила-пастки, які відтепер керуються автоматично.
    public var adopt: [String: [String]] = [:]
    /// Файл керованого правила змінили повз застосунок (CLI) — взяти його сервери.
    public var update: [String: [String]] = [:]
    /// Файл керованого правила прибрали повз застосунок — більше не керувати.
    public var drop: [String] = []
    public var isEmpty: Bool { apply.isEmpty && park.isEmpty }
    public init() {}
}

extension Parse {
    /// Чи несе живий тунель адресу: *точний* маршрут через utun/ipsec (prefix > 1). Повний тунель
    /// чужого VPN (default, 0/1+128/1) не рахується — інакше будь-який ClearVPN/Cisco «оживляв» би
    /// DNS лежачого тунелю. Сесії з повним тунелем покриває збіг із DNS сесії (у викликача).
    public static func tunnelCarries(_ ip: String, rows: [RouteRow]) -> Bool {
        tunnelIface(for: ip, rows: rows) != nil
    }

    /// Які DNS-сервери треба перевірити probe перед плануванням (див. `autoSplitPlan`).
    public static func autoSplitProbeTargets(managed: [String: [String]], manual: Set<String>,
                                             current: [(domain: String, servers: [String])],
                                             vpnHosts: [String: String],
                                             carried: (String) -> Bool) -> Set<String> {
        var out = Set<String>()
        for r in current where !r.servers.isEmpty && !r.servers.contains(where: carried) {
            let isManaged = managed[r.domain] != nil
            let trap = !isManaged && !manual.contains(r.domain)
                && !splitCoveredServers(domain: r.domain, servers: r.servers, vpnHosts: vpnHosts).isEmpty
            if isManaged || trap { out.formUnion(r.servers) }
        }
        return out
    }

    /// `managed`: домен → сервери, якими керує застосунок; `parked`: які з них прибрав сам
    /// застосунок; `manual`: домени, з яких користувач зняв автоматику; `current`: що зараз у
    /// /etc/resolver; `carried`: DNS-сервер несе живий тунель; `alive`: результати probe
    /// (немає ключа = невідомо, тоді нічого не паркуємо й не адоптуємо).
    public static func autoSplitPlan(managed: [String: [String]], parked: Set<String>, manual: Set<String>,
                                     current: [(domain: String, servers: [String])],
                                     vpnHosts: [String: String],
                                     carried: (String) -> Bool,
                                     alive: [String: Bool]) -> AutoSplitPlan {
        var plan = AutoSplitPlan()
        let onDisk = Dictionary(current.map { ($0.domain, $0.servers) }, uniquingKeysWith: { a, _ in a })
        func silent(_ servers: [String]) -> Bool { !servers.isEmpty && servers.allSatisfy { alive[$0] == false } }
        var all = managed
        for r in current where managed[r.domain] == nil && !manual.contains(r.domain) && !r.servers.isEmpty
            && !splitCoveredServers(domain: r.domain, servers: r.servers, vpnHosts: vpnHosts).isEmpty
            && !r.servers.contains(where: carried) && silent(r.servers) {
            plan.adopt[r.domain] = r.servers
            all[r.domain] = r.servers
        }
        for domain in all.keys.sorted() {
            guard var servers = all[domain], !servers.isEmpty else { continue }
            if let disk = onDisk[domain] {
                if disk != servers, plan.adopt[domain] == nil { plan.update[domain] = disk; servers = disk }
                if !servers.contains(where: carried), silent(servers) { plan.park.append(domain) }
            } else if !parked.contains(domain) {
                plan.drop.append(domain)
            } else if servers.contains(where: carried) {
                plan.apply[domain] = servers
            }
        }
        return plan
    }
}
