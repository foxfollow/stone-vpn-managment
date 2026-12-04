import Foundation

/// «Пріоритет тунелю» через локальний проксі.
///
/// Cisco Secure Client стирає маршрути інших тунелів у своєму split-include за мілісекунди, тож
/// трафік до мереж Defguard іде в Cisco. pf (route-to + nat) це не обходить: якір Cisco стоїть
/// перед com.apple/* і забирає порт 53 правилом quick, а TCP після зворотного nat на utun
/// NetworkExtension приходить з хибною контрольною сумою (лічильник `discarded for bad checksums`,
/// і `hwcksum_rx=0` не допомагає). Працює одне: з'єднання з *адреси тунелю* — ядро тоді шукає
/// маршрут scoped на інтерфейс цієї адреси (scoped default NE-тунелю), повз таблицю Cisco.
///
/// Тому застосунок тримає локальний проксі (SOCKS5 / SOCKS4a / HTTP CONNECT на 127.0.0.1), який
/// відкриває з'єднання до мереж тунелю, прив'язавши сокет до адреси тунелю, а імена з доменів
/// тунелю резолвить запитом до DNS тунелю з тієї ж адреси. Решту з'єднань проксі веде напряму.
/// Браузери й програми, що беруть системний проксі, отримують PAC: у проксі — лише домени й мережі
/// тунелів, усе інше DIRECT.
public struct ProxyRoute: Sendable, Equatable, Hashable {
    public var name: String
    /// IPv4 тунелю — адреса, з якої відкриваються з'єднання.
    public var source: String
    public var dns: [String]
    /// "a.b.c.d/p"
    public var nets: [String]
    /// Без крапки на початку, нижній регістр.
    public var domains: [String]

    public init(name: String, source: String, dns: [String], nets: [String], domains: [String]) {
        self.name = name
        self.source = source
        self.dns = dns
        self.nets = nets
        // Лише справжні імена хостів: домени вставляються в JS PAC, лапка зламала б (або підмінила) його.
        self.domains = domains.map(ProxyPlan.normalizeDomain).filter(ProxyPlan.isHostname)
    }
}

public enum ProxyPlan {
    public static func normalizeDomain(_ d: String) -> String {
        var s = d.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasPrefix("*.") { s.removeFirst(2) }
        while s.hasPrefix(".") { s.removeFirst() }
        while s.hasSuffix(".") { s.removeLast() }
        return s
    }

    public static func isHostname(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 253
            && s.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$"#, options: .regularExpression) != nil
    }

    static func netMask(_ net: String) -> (UInt32, UInt32)? {
        let p = net.split(separator: "/")
        guard p.count == 2, let plen = Int(p[1]), (0...32).contains(plen), let a = Parse.ipv4(String(p[0])) else { return nil }
        let mask: UInt32 = plen == 0 ? 0 : ~UInt32(0) << UInt32(32 - plen)
        return (a & mask, mask)
    }

    public static func contains(_ net: String, ip: String) -> Bool {
        guard let (n, m) = netMask(net), let v = Parse.ipv4(ip) else { return false }
        return v & m == n
    }

    public static func domainMatches(_ host: String, _ domain: String) -> Bool {
        let h = normalizeDomain(host)
        return h == domain || h.hasSuffix("." + domain)
    }

    /// Чий це хост за доменом (довший збіг виграє) або IP-літералом у мережах тунелю.
    public static func route(forHost host: String, in routes: [ProxyRoute]) -> ProxyRoute? {
        if Parse.ipv4(host) != nil { return route(forIP: host, in: routes) }
        var best: (ProxyRoute, Int)?
        for r in routes {
            for d in r.domains where domainMatches(host, d) && d.count > (best?.1 ?? -1) { best = (r, d.count) }
        }
        return best?.0
    }

    public static func route(forIP ip: String, in routes: [ProxyRoute]) -> ProxyRoute? {
        var best: (ProxyRoute, UInt32)?
        for r in routes {
            for n in r.nets {
                guard contains(n, ip: ip), let (_, m) = netMask(n) else { continue }
                if best == nil || m.nonzeroBitCount > best!.1.nonzeroBitCount { best = (r, m) }
            }
        }
        return best?.0
    }

    // MARK: PAC

    static func dotted(_ v: UInt32) -> String { "\(v >> 24).\((v >> 16) & 255).\((v >> 8) & 255).\(v & 255)" }

    /// PAC: домени тунелів і IP у їхніх мережах — у проксі; ім'я поза доменами, що резолвиться
    /// (системним DNS, напр. catch-all резолвером Defguard) в мережу тунелю, — теж; решта DIRECT.
    /// `; DIRECT` після проксі: якщо проксі вже не працює (застосунок закрито, PAC ще не прибрано),
    /// браузер іде напряму, а не впирається в закритий порт.
    public static func pac(routes: [ProxyRoute], port: UInt16) -> String {
        let domains = Array(Set(routes.flatMap(\.domains))).sorted()
        let nets = Array(Set(routes.flatMap(\.nets))).sorted().compactMap { n -> String? in
            guard let (a, m) = netMask(n) else { return nil }
            return "[\"\(dotted(a))\", \"\(dotted(m))\"]"
        }
        let d = domains.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        // StoneVPN Manager — tunnel priority (generated)
        function FindProxyForURL(url, host) {
          var p = "SOCKS5 127.0.0.1:\(port); SOCKS 127.0.0.1:\(port); DIRECT";
          host = host.toLowerCase();
          var d = [\(d)];
          for (var i = 0; i < d.length; i++) {
            if (host == d[i] || dnsDomainIs(host, "." + d[i])) return p;
          }
          var n = [\(nets.joined(separator: ", "))];
          if (n.length == 0 || isPlainHostName(host)) return "DIRECT";
          var ip = /^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$/.test(host) ? host : dnsResolve(host);
          if (!ip) return "DIRECT";
          for (var j = 0; j < n.length; j++) {
            if (isInNet(ip, n[j][0], n[j][1])) return p;
          }
          return "DIRECT";
        }

        """
    }

    /// Стабільний (між запусками) хеш маршрутів — для `?v=` у PAC URL: інакше браузер тримає старий PAC.
    public static func version(_ routes: [ProxyRoute]) -> String {
        let s = routes.map { "\($0.source)|\($0.dns.joined(separator: ","))|\($0.nets.sorted().joined(separator: ","))|\($0.domains.sorted().joined(separator: ","))" }
            .sorted().joined(separator: ";")
        var h: UInt32 = 5381
        for b in s.utf8 { h = (h &<< 5) &+ h &+ UInt32(b) }
        return String(h, radix: 16)
    }

    public static func pacURL(port: UInt16, routes: [ProxyRoute]) -> String {
        "http://127.0.0.1:\(port)/stonevpn.pac?v=\(version(routes))"
    }

    // MARK: Запит клієнта

    public enum Request: Equatable {
        /// Ще мало байтів.
        case incomplete
        /// SOCKS5: привітання прочитано, треба відповісти `05 00` і читати запит (consumed — скільки байтів з'їдено).
        case socks5Greeting(consumed: Int)
        case connect(host: String, port: UInt16, kind: Kind, consumed: Int)
        case pac(consumed: Int)
        case invalid(Kind?)

        public enum Kind: Equatable { case socks5, socks4, http }
    }

    /// Розібрати початок потоку від клієнта. `greeted` — привітання SOCKS5 уже оброблене.
    public static func parse(_ b: [UInt8], greeted: Bool) -> Request {
        guard let first = b.first else { return .incomplete }
        if greeted { return parseSocks5Request(b) }
        switch first {
        case 0x05:
            guard b.count >= 2 else { return .incomplete }
            let n = Int(b[1])
            guard b.count >= 2 + n else { return .incomplete }
            return b[2..<(2 + n)].contains(0x00) ? .socks5Greeting(consumed: 2 + n) : .invalid(.socks5)
        case 0x04:
            return parseSocks4(b)
        default:
            return parseHTTP(b)
        }
    }

    static func parseSocks5Request(_ b: [UInt8]) -> Request {
        guard b.count >= 5 else { return .incomplete }
        guard b[0] == 0x05, b[1] == 0x01 else { return .invalid(.socks5) }
        var host: String
        var i: Int
        switch b[3] {
        case 0x01:
            guard b.count >= 10 else { return .incomplete }
            host = "\(b[4]).\(b[5]).\(b[6]).\(b[7])"
            i = 8
        case 0x03:
            let n = Int(b[4])
            guard n > 0 else { return .invalid(.socks5) }
            guard b.count >= 5 + n + 2 else { return .incomplete }
            guard let s = String(bytes: b[5..<(5 + n)], encoding: .utf8) else { return .invalid(.socks5) }
            host = s
            i = 5 + n
        default:
            return .invalid(.socks5)        // IPv6 тунелі не несуть
        }
        let port = UInt16(b[i]) << 8 | UInt16(b[i + 1])
        return .connect(host: host, port: port, kind: .socks5, consumed: i + 2)
    }

    static func parseSocks4(_ b: [UInt8]) -> Request {
        guard b.count >= 9 else { return .incomplete }
        guard b[1] == 0x01 else { return .invalid(.socks4) }
        let port = UInt16(b[2]) << 8 | UInt16(b[3])
        guard let uEnd = b[8...].firstIndex(of: 0) else { return b.count > 512 ? .invalid(.socks4) : .incomplete }
        // SOCKS4a: IP 0.0.0.x (x ≠ 0) → після userid іде ім'я.
        if b[4] == 0, b[5] == 0, b[6] == 0, b[7] != 0 {
            let s = uEnd + 1
            guard s < b.count, let hEnd = b[s...].firstIndex(of: 0) else { return b.count > 1024 ? .invalid(.socks4) : .incomplete }
            guard hEnd > s, let host = String(bytes: b[s..<hEnd], encoding: .utf8) else { return .invalid(.socks4) }
            return .connect(host: host, port: port, kind: .socks4, consumed: hEnd + 1)
        }
        return .connect(host: "\(b[4]).\(b[5]).\(b[6]).\(b[7])", port: port, kind: .socks4, consumed: uEnd + 1)
    }

    static func parseHTTP(_ b: [UInt8]) -> Request {
        let end: [UInt8] = [13, 10, 13, 10]
        guard let r = b.firstRange(of: end) else { return b.count > 16384 ? .invalid(.http) : .incomplete }
        let consumed = r.upperBound
        guard let head = String(bytes: b[..<r.lowerBound], encoding: .utf8),
              let line = head.split(separator: "\r\n", omittingEmptySubsequences: false).first else { return .invalid(.http) }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return .invalid(.http) }
        if parts[0] == "GET", parts[1].hasPrefix("/stonevpn.pac") {
            // PAC — лише системному завантажувачу: Host має бути loopback (не DNS rebinding), і без
            // Origin / Sec-Fetch-Site (сторінка браузера, що вантажить його як <script>).
            var host: String?
            for h in head.split(separator: "\r\n").dropFirst() {
                let kv = h.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard kv.count == 2 else { continue }
                switch kv[0].lowercased() {
                case "host": host = kv[1].lowercased()
                case "origin", "sec-fetch-site", "sec-fetch-mode": return .invalid(.http)
                default: break
                }
            }
            guard let host, host == "127.0.0.1" || host.hasPrefix("127.0.0.1:") || host == "localhost" || host.hasPrefix("localhost:") else {
                return .invalid(.http)
            }
            return .pac(consumed: consumed)
        }
        guard parts[0] == "CONNECT" else { return .invalid(.http) }
        let target = String(parts[1])
        guard let colon = target.lastIndex(of: ":"), let port = UInt16(target[target.index(after: colon)...]) else { return .invalid(.http) }
        var host = String(target[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { return .invalid(.http) }
        return .connect(host: host, port: port, kind: .http, consumed: consumed)
    }

    public static func reply(_ kind: Request.Kind, ok: Bool) -> [UInt8] {
        switch kind {
        case .socks5: return [0x05, ok ? 0x00 : 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        case .socks4: return [0x00, ok ? 0x5A : 0x5B, 0, 0, 0, 0, 0, 0]
        case .http: return Array((ok ? "HTTP/1.1 200 Connection Established\r\n\r\n" : "HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n").utf8)
        }
    }

    public static func pacResponse(_ body: String) -> [UInt8] {
        let b = Array(body.utf8)
        let h = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig\r\nX-Content-Type-Options: nosniff\r\nCache-Control: no-cache\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n"
        return Array(h.utf8) + b
    }

    // MARK: DNS (A-запит до DNS тунелю з адреси тунелю)

    public static func dnsQuery(_ name: String, id: UInt16) -> [UInt8]? {
        var q: [UInt8] = [UInt8(id >> 8), UInt8(id & 255), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in normalizeDomain(name).split(separator: ".", omittingEmptySubsequences: false) {
            let l = Array(label.utf8)
            guard (1...63).contains(l.count) else { return nil }
            q.append(UInt8(l.count))
            q += l
        }
        guard q.count > 12 else { return nil }
        q += [0, 0, 1, 0, 1]           // root, type A, class IN
        return q
    }

    /// A-записи з відповіді (CNAME перед ними пропускаються). nil — не відповідь на цей id / пошкоджено.
    public static func dnsAnswers(_ r: [UInt8], id: UInt16) -> [String]? {
        guard r.count >= 12, UInt16(r[0]) << 8 | UInt16(r[1]) == id, r[2] & 0x80 != 0 else { return nil }
        let qd = Int(r[4]) << 8 | Int(r[5]), an = Int(r[6]) << 8 | Int(r[7])
        var i = 12
        func skipName() -> Bool {
            while i < r.count {
                let l = r[i]
                if l & 0xC0 == 0xC0 { i += 2; return i <= r.count }
                if l == 0 { i += 1; return true }
                i += 1 + Int(l)
            }
            return false
        }
        for _ in 0..<qd {
            guard skipName(), i + 4 <= r.count else { return nil }
            i += 4
        }
        var out: [String] = []
        for _ in 0..<an {
            guard skipName(), i + 10 <= r.count else { break }
            let type = Int(r[i]) << 8 | Int(r[i + 1])
            let len = Int(r[i + 8]) << 8 | Int(r[i + 9])
            i += 10
            guard i + len <= r.count else { break }
            if type == 1, len == 4 { out.append("\(r[i]).\(r[i + 1]).\(r[i + 2]).\(r[i + 3])") }
            i += len
        }
        return out
    }
}
