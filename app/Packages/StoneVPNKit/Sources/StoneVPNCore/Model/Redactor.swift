import Foundation

/// Режим інкогніто: показати застосунок комусь, не світячи реальні адреси. Підміняє IPv4/IPv6
/// (документаційні RFC 5737 / RFC 3849), MAC (RFC 7042), e-mail, домени (`example.*`) і домашню
/// теку в шляхах (`/Users/<login>`). Один і той самий реальний рядок завжди дає ту саму підміну,
/// поки живе екземпляр, — щоб на екрані зберігались зв'язки («сервер X» у банері = X у списку).
/// Лишаються як є: loopback/unspecified/multicast/broadcast, 0/1 і 128.0/1, публічні резолвери
/// (1.1.1.1, 8.8.8.8…), уже документаційні адреси, `apple.com`/`example.*`, імена файлів
/// (`config.env`, `stonevpn.pac`, `vpn-up.sh`), reverse-DNS ідентифікатори (`com.cisco.anyconnect`).
public final class Redactor: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String] = [:]
    private var next: [String: Int] = [:]

    public init() {}

    public func mask(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        lock.lock(); defer { lock.unlock() }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in Self.regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let token = ns.substring(with: m.range)
            out += replacement(token, m) ?? token
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    // MARK: розпізнавання

    private static let groups = ["home", "email", "mac", "ipv6", "ipv4", "net", "domain"]

    private static let regex: NSRegularExpression = {
        let label = "[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
        let h4 = "[0-9A-Fa-f]{1,4}"
        let parts = [
            "(?<home>/Users/[^/\\s:]+)",
            "(?<email>[A-Za-z0-9._%+-]+@(?:\(label)\\.)+[A-Za-z]{2,})",
            "(?<mac>(?<![0-9A-Fa-f:])[0-9A-Fa-f]{1,2}(?::[0-9A-Fa-f]{1,2}){5}(?![0-9A-Fa-f:]))",
            // Повна форма (7 двокрапок) або стиснута з «::»; «12:34:56» (час) сюди не потрапляє.
            "(?<ipv6>(?<![0-9A-Za-z:.])(?:(?:\(h4):){7}\(h4)|(?:\(h4)(?::\(h4))*)?::(?:\(h4)(?::\(h4))*)?)(?:%[A-Za-z0-9]+)?(?:/\\d{1,3})?(?![0-9A-Za-z:]))",
            "(?<ipv4>(?<![\\d.])\\d{1,3}(?:\\.\\d{1,3}){3}(?:/\\d{1,2})?(?!\\d|\\.\\d))",
            // Скорочені мережі з netstat: 10.8/16, 172.16.5/24, 10/8.
            "(?<net>(?<![\\d./])\\d{1,3}(?:\\.\\d{1,3}){0,2}/\\d{1,2}(?!\\d|\\.\\d))",
            "(?<domain>(?<![\\w.@-])(?:\(label)\\.)+[A-Za-z][A-Za-z0-9-]*[A-Za-z0-9](?![\\w-]|\\.\\w))",
        ]
        return try! NSRegularExpression(pattern: parts.joined(separator: "|"))
    }()

    private func replacement(_ token: String, _ m: NSTextCheckingResult) -> String? {
        for g in Self.groups where m.range(withName: g).location != NSNotFound {
            switch g {
            case "home": return "/Users/me"
            case "email": return remember("email:" + token.lowercased()) { n in n == 0 ? "user@example.com" : "user\(n + 1)@example.com" }
            case "mac": return remember("mac:" + token.lowercased()) { n in String(format: "00:00:5e:00:53:%02x", n % 256) }
            case "ipv6": return token == "::" ? nil : ipv6(token)
            case "ipv4", "net": return ipv4(token)
            case "domain": return domain(token)
            default: return nil
            }
        }
        return nil
    }

    private func remember(_ key: String, _ make: (Int) -> String) -> String {
        if let v = map[key] { return v }
        let kind = String(key.prefix { $0 != ":" })
        let n = next[kind, default: 0]
        next[kind] = n + 1
        let v = make(n)
        map[key] = v
        return v
    }

    // MARK: IPv4

    private static let keepIPv4: Set<String> = [
        "1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112",
        "208.67.222.222", "208.67.220.220", "94.140.14.14", "94.140.15.15", "0.0.0.0", "255.255.255.255",
    ]
    private static let docPools = ["192.0.2", "198.51.100", "203.0.113"]

    private func ipv4(_ token: String) -> String? {
        let slash = token.firstIndex(of: "/")
        let addr = String(token[..<(slash ?? token.endIndex)])
        let prefix = slash.map { String(token[token.index(after: $0)...]) }
        var octets = addr.split(separator: ".").compactMap { Int($0) }
        guard octets.allSatisfy({ $0 <= 255 }), octets.count <= 4 else { return nil }
        let plen = prefix.flatMap { Int($0) }
        if prefix != nil, plen.map({ $0 > 32 }) ?? true { return nil }
        while octets.count < 4 { octets.append(0) }
        let full = octets.map(String.init).joined(separator: ".")
        if plen.map({ $0 <= 1 }) == true || prefix == nil && Self.keepIPv4.contains(full) { return nil }
        let a = octets[0], b = octets[1]
        if a == 127 || a >= 224 || full.hasPrefix("192.0.2.") || full.hasPrefix("198.51.100.") || full.hasPrefix("203.0.113.") { return nil }
        let isPrivate = a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
            || (a == 100 && (64...127).contains(b)) || (a == 169 && b == 254)
        if let plen {
            let key = "net:\(full)/\(plen)"
            return remember(key) { n in
                isPrivate ? "10.\(64 + n % 160).0.0/\(plen)" : "\(Self.docPools[n % 3]).0/\(max(plen, 24))"
            }
        }
        return remember((isPrivate ? "lan:" : "wan:") + full) { n in
            isPrivate ? "10.\(10 + n / 250).0.\(n % 250 + 2)" : "\(Self.docPools[n % 3]).\(n / 3 % 240 + 10)"
        }
    }

    // MARK: IPv6

    private func ipv6(_ token: String) -> String? {
        var addr = token, suffix = ""
        if let i = addr.firstIndex(where: { $0 == "%" || $0 == "/" }) { suffix = String(addr[i...]); addr = String(addr[..<i]) }
        let low = addr.lowercased()
        if low == "::1" || low.hasPrefix("2001:db8:") || low.hasPrefix("ff") { return nil }
        let linkLocal = low.hasPrefix("fe80:")
        let v = remember("v6:" + low) { n in (linkLocal ? "fe80::" : "2001:db8::") + String(n + 1, radix: 16) }
        // Префікс мережі лишається, scope (%utun3) теж — це не адреса.
        return v + suffix
    }

    // MARK: домени

    /// Звичні gTLD + будь-який дволітерний ccTLD + внутрішні зони. Решта (`config.env`,
    /// `Defguard.app`, `stonevpn.pac`) — імена файлів, а не домени.
    private static let gTLDs: Set<String> = [
        "com", "net", "org", "io", "info", "biz", "dev", "cloud", "tech", "online", "site", "xyz", "pro",
        "edu", "gov", "mil", "int", "eu", "asia", "network", "systems", "services", "company", "group",
        "solutions", "digital", "host", "space", "global", "world", "link", "one", "top",
    ]
    private static let privateTLDs: Set<String> = ["local", "lan", "internal", "corp", "home", "intranet", "localdomain", "arpa", "test", "private"]
    /// Дволітерні «TLD», що насправді розширення файлів.
    private static let fileExts: Set<String> = ["sh", "py", "js", "md", "rb", "ts", "mm", "rs", "kt", "pm", "hh", "cc", "cs", "go"]
    private static let keepDomains = ["example.com", "example.net", "example.org", "apple.com", "icloud.com"]
    /// Загальні мітки піддоменів, що нічого не видають (vpn.<компанія> → vpn.example.com).
    private static let genericLabels: Set<String> = [
        "vpn", "vpn1", "vpn2", "www", "mail", "gw", "gateway", "dns", "ns", "ns1", "ns2", "api", "corp", "internal",
        "intra", "int", "office", "remote", "edge", "proxy", "auth", "sso", "login", "portal", "admin", "dev", "prod",
        "stage", "staging", "test", "lab", "home", "local", "secure", "access", "connect", "enroll", "defguard", "core",
    ]
    private static let secondLevel: Set<String> = ["co", "com", "org", "net", "gov", "edu", "ac", "in", "kiev", "kyiv"]

    private func domain(_ token: String) -> String? {
        let low = token.lowercased()
        let labels = low.split(separator: ".").map(String.init)
        guard labels.count >= 2, let tld = labels.last else { return nil }
        let isPrivateTLD = Self.privateTLDs.contains(tld)
        // Перевірка TLD відсіює й reverse-DNS ідентифікатори (com.cisco.anyconnect, net.defguard.…).
        guard isPrivateTLD || Self.gTLDs.contains(tld) || (tld.count == 2 && !Self.fileExts.contains(tld)) else { return nil }
        if Self.keepDomains.contains(where: { low == $0 || low.hasSuffix("." + $0) }) { return nil }

        if isPrivateTLD {
            return (labels.dropLast().map(label) + [tld]).joined(separator: ".")
        }
        var regLen = 2
        if labels.count >= 3, tld.count == 2, Self.secondLevel.contains(labels[labels.count - 2]) { regLen = 3 }
        let reg = labels.suffix(regLen).joined(separator: ".")
        let fakeReg = remember("reg:" + reg) { n in
            n < 3 ? ["example.com", "example.net", "example.org"][n] : "example\(n - 1).com"
        }
        let sub = labels.dropLast(regLen).map(label)
        return (sub + [fakeReg]).joined(separator: ".")
    }

    private func label(_ l: String) -> String {
        if Self.genericLabels.contains(l) { return l }
        return remember("label:" + l) { n in
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            return "host-" + (n < 26 ? String(letters[n]) : String(letters[n / 26 % 26]) + String(letters[n % 26]))
        }
    }
}
