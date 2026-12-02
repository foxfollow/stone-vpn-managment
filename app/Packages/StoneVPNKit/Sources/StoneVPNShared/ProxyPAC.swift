import Foundation

/// Перевірка й розбір для `PrivOp.proxyPAC` (спільне для helper і тестів).
///
/// Глобальні проксі macOS (`State:/Network/Global/Proxies`) configd бере з *первинного* сервісу:
/// його State-запису Proxies, якщо такий є (NE/IKEv2 VPN), інакше Setup. Тому helper дописує PAC
/// у State-запис первинного сервісу (оригінал — у `HelperConst.proxyDisplacedKey`), а якщо configd
/// його не взяв (звичайний Wi-Fi без State Proxies) — у Setup через `networksetup -setautoproxyurl`,
/// теж із збереженим оригіналом. Очищення повертає все, як було.
public enum ProxyPAC {
    /// Лише наш локальний PAC: інакше helper ставив би системі довільний проксі.
    public static func validURL(_ s: String) -> Bool {
        s.range(of: #"^http://127\.0\.0\.1:[0-9]{4,5}/stonevpn\.pac(\?v=[0-9a-f]{1,16})?$"#, options: .regularExpression) != nil
    }

    public static func isOurs(_ url: String?) -> Bool {
        guard let url else { return false }
        return url.hasPrefix("http://127.0.0.1:") && url.contains("/stonevpn.pac")
    }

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
