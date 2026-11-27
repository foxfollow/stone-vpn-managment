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
