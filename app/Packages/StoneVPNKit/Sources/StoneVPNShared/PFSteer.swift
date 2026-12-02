import Foundation

/// «Пріоритет тунелю» без таблиці маршрутів (helper протокол v9).
///
/// Cisco Secure Client стирає маршрути інших тунелів у мережі свого split-include за
/// мілісекунди після появи (лог vpnagentd `Routing table - fixed - deleted route`), тож
/// повернути їх неможливо — він стер би знову. pf дивиться на пакет *після* вибору маршруту:
/// `route-to` перекидає його в потрібний utun, а `nat` міняє джерело (адресу Cisco, вибрану
/// за таблицею) на адресу цього тунелю — інакше WireGuard-сервер відкинув би пакет (AllowedIPs).
/// Відповіді повертаються за станом. Таблицю маршрутів ніхто не чіпає — Cisco нема що «виправляти».
///
/// Правила живуть у власному якорі `com.apple/250.StoneVPNManager.<utun>`: системний
/// /etc/pf.conf уже підвантажує `nat-anchor`/`anchor "com.apple/*"`, сам файл не змінюється.
/// pf вмикається токеном (`pfctl -E`) і вимикається, коли останній токен віддано (`pfctl -X`).
/// Стан (адреса, мережі, токен) helper пише в SCDynamicStore `HelperConst.steerKey` — його
/// читає застосунок без root; і pf, і SCDynamicStore живуть до перезавантаження, як і правила.
public enum PFSteer {
    public static let anchorPrefix = "com.apple/250.StoneVPNManager."
    /// Не більше мереж за раз — обмеження від помилкових/зловмисних запитів.
    public static let maxNets = 64

    public static func anchor(_ iface: String) -> String { anchorPrefix + iface }

    /// utunN / ipsecN — лише формат (живість інтерфейсу перевіряє helper окремо).
    public static func validIface(_ s: String) -> Bool {
        s.range(of: #"^(utun|ipsec)[0-9]{1,4}$"#, options: .regularExpression) != nil
    }

    /// "a.b.c.d/p", p 8…32 → "мережа/p" (198.51.101.7/23 → 198.51.100.0/23: pf однаково округлив би,
    /// а так стан у SCDynamicStore збігається з тим, що застосунок порівнює).
    /// Ширше /8 не приймаємо: це пріоритет для мереж тунелю, а не перехоплення всього трафіку.
    public static func normalizedNet(_ s: String) -> String? {
        let p = s.split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 2, let plen = Int(p[1]), (8...32).contains(plen) else { return nil }
        let addr = String(p[0])
        var a = in_addr()
        guard inet_pton(AF_INET, addr, &a) == 1 else { return nil }
        let mask: UInt32 = plen == 32 ? .max : ~(UInt32.max >> UInt32(plen))
        let v = UInt32(bigEndian: a.s_addr) & mask
        return "\(v >> 24).\((v >> 16) & 255).\((v >> 8) & 255).\(v & 255)/\(plen)"
    }

    public static func validNets(_ nets: [String]) -> [String]? {
        guard (1...maxNets).contains(nets.count) else { return nil }
        let n = nets.compactMap(normalizedNet)
        return n.count == nets.count ? n : nil
    }

    public static func validAddress(_ s: String) -> Bool {
        var a = in_addr()
        return inet_pton(AF_INET, s, &a) == 1
    }

    /// Текст правил для `pfctl -a <anchor> -f -`. Аргументи вже перевірені (validIface/validNets/validAddress).
    /// Правило без `on <iface>` — діє й на самому utun тунелю. Так стан, який створює nat на utun,
    /// отримує route-to цього правила. Інакше всі наступні пакети з'єднання знаходять стан уже на
    /// інтерфейсі Cisco, nat застосовується там, а route-to — ні: вони йдуть у Cisco з адресою
    /// тунелю (спостережено: ping — перша відповідь є, далі тиша; TCP — SYN-ACK приходить, ACK губиться).
    /// На самому utun route-to у той самий інтерфейс просто відправляє пакет.
    /// `no state` обов'язковий: зі станом, створеним на інтерфейсі Cisco, pf на utun тунелю знаходить
    /// цей стан і пропускає пакет *без* nat — він іде з адресою Cisco, і сервер тунелю його мовчки
    /// відкидає (спостережено: `nat … Packets: 0`, TCP-стани `SYN_SENT:CLOSED`). Без стану nat на utun
    /// створює свій, і відповіді повертаються за ним.
    /// DNS (UDP/TCP 53) сюди не доходить узагалі: якір Cisco стоїть у /etc/pf.conf раніше за
    /// com.apple/* і пропускає порт 53 на своєму utun правилом `quick`. DNS тунелю працює лише scoped
    /// (резолвер з InterfaceName — див. `PrivOp.dnsOverride(iface:)`).
    public static func rules(iface: String, address: String, nets: [String]) -> String {
        let set = "{ " + nets.joined(separator: ", ") + " }"
        return """
        nat on \(iface) inet from ! \(address) to \(set) -> \(address)
        pass out quick route-to \(iface) inet from any to \(set) no state

        """
    }

    /// Чи підвантажує головний набір pf якорі com.apple/* (`pfctl -s nat` / `pfctl -s rules`).
    /// Без цього правила в нашому якорі лежали б мертвим вантажем.
    public static func mainRulesetLoadsAnchors(nat: String, rules: String) -> Bool {
        // Порядково: `scrub-anchor "com.apple/*"` теж містить підрядок `anchor "com.apple/*"`.
        func has(_ text: String, _ prefix: String) -> Bool {
            text.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(prefix) }
        }
        return has(nat, #"nat-anchor "com.apple/*""#) && has(rules, #"anchor "com.apple/*""#)
    }

    /// Токен з виводу `pfctl -E` ("Token : 1234…").
    public static func token(fromEnableOutput s: String) -> String? {
        for line in s.split(separator: "\n") where line.hasPrefix("Token") {
            let t = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""
            if !t.isEmpty, t.allSatisfy(\.isNumber) { return t }
        }
        return nil
    }

    /// Запис у SCDynamicStore: utun → стан.
    public struct State: Equatable, Sendable {
        public var address: String
        public var nets: [String]
        public var token: String?

        public init(address: String, nets: [String], token: String?) {
            self.address = address
            self.nets = nets
            self.token = token
        }

        public var dict: [String: Any] {
            var d: [String: Any] = ["Address": address, "Nets": nets]
            if let token { d["Token"] = token }
            return d
        }

        public init?(_ d: [String: Any]) {
            guard let a = d["Address"] as? String, let n = d["Nets"] as? [String] else { return nil }
            self.init(address: a, nets: n, token: d["Token"] as? String)
        }
    }

    public static func states(_ value: [String: Any]?) -> [String: State] {
        var out: [String: State] = [:]
        for (k, v) in value ?? [:] {
            if let d = v as? [String: Any], let s = State(d) { out[k] = s }
        }
        return out
    }
}
