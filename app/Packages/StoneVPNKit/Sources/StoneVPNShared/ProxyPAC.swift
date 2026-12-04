import Foundation

/// Перевірка й розбір для `PrivOp.proxyPAC` (спільне для helper і тестів).
///
/// Глобальні проксі macOS (`State:/Network/Global/Proxies`) configd бере з *первинного* сервісу:
/// його State-запису Proxies, якщо такий є (NE/IKEv2 VPN), інакше Setup. Тому helper дописує PAC
/// у State-запис первинного сервісу (оригінал — у `HelperConst.proxyDisplacedKey`), а якщо configd
/// його не взяв (звичайний Wi-Fi без State Proxies) — у Setup через `networksetup -setautoproxyurl`,
/// теж із збереженим оригіналом. Очищення повертає все, як було, а наш PAC, що лишився без копії
/// (втрачений файл тощо), просто вимикає. Мережу з власним проксі (`isForeign`) не чіпає.
public enum ProxyPAC {
    /// Лише наш локальний PAC: інакше helper ставив би системі довільний проксі.
    public static func validURL(_ s: String) -> Bool {
        s.range(of: #"^http://127\.0\.0\.1:[0-9]{4,5}/stonevpn\.pac(\?v=[0-9a-f]{1,16})?$"#, options: .regularExpression) != nil
    }

    public static func isOurs(_ url: String?) -> Bool {
        guard let url else { return false }
        return url.hasPrefix("http://127.0.0.1:") && url.contains("/stonevpn.pac")
    }

    /// Мережа вже має свій проксі: чужий PAC або ручні HTTP/HTTPS/SOCKS. Наш PAC повів би повз нього
    /// весь інший трафік (DIRECT) — тож системний проксі тоді не чіпаємо.
    public static func isForeign(_ d: [String: Any]?) -> Bool {
        guard let d else { return false }
        func on(_ k: String) -> Bool { (d[k] as? Int) == 1 }
        let pac = on("ProxyAutoConfigEnable") && !isOurs(d["ProxyAutoConfigURLString"] as? String)
        return pac || on("HTTPEnable") || on("HTTPSEnable") || on("SOCKSEnable")
    }

    /// Копія без *нашого* PAC — щоб ніколи не записати власний URL як «оригінал».
    public static func strippingOurs(_ d: [String: Any]) -> [String: Any] {
        guard isOurs(d["ProxyAutoConfigURLString"] as? String) else { return d }
        var c = d
        c["ProxyAutoConfigEnable"] = 0
        c["ProxyAutoConfigURLString"] = nil
        return c
    }

    /// Резервна копія оригіналів — root-файл (переживає перезавантаження, як і Setup-зміна).
    public static var backupFile: String { HelperAccessStore.dir + "/proxy-backup.plist" }

    /// Позначка «запису не було» у резервній копії (тоді очищення його видаляє).
    public static let absentMarker = "__StoneVPNAbsent__"

    /// `networksetup -getautoproxyurl <сервіс>` → (URL або nil, увімкнено).
    public static func parseGetAutoProxy(_ s: String) -> (url: String?, enabled: Bool) {
        var url: String?, enabled = false
        for l in s.split(separator: "\n") {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("URL:") {
                let v = t.dropFirst(4).trimmingCharacters(in: .whitespaces)
                url = v.isEmpty || v == "(null)" ? nil : v
            } else if t.hasPrefix("Enabled:") {
                enabled = t.dropFirst(8).trimmingCharacters(in: .whitespaces).lowercased() == "yes"
            }
        }
        return (url, enabled)
    }
}
