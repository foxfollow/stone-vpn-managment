import Foundation
import Observation
import StoneVPNCore

/// Налаштування лише застосунку (UserDefaults). Спільні з CLI — у config.env (RepoConfig).
@Observable @MainActor
final class Prefs {
    private let d = UserDefaults.standard

    // Іконка
    var iconColored: Bool { didSet { d.set(iconColored, forKey: "iconColored") } }
    var iconShowCount: Bool { didSet { d.set(iconShowCount, forKey: "iconShowCount") } }
    var iconShowName: Bool { didSet { d.set(iconShowName, forKey: "iconShowName") } }
    // Оновлення
    var backgroundInterval: Int { didSet { d.set(backgroundInterval, forKey: "backgroundInterval") } }
    // Список провайдерів у поповері
    var favorites: [String] { didSet { d.set(favorites, forKey: "favorites") } }
    var providerOrder: [String] { didSet { d.set(providerOrder, forKey: "providerOrder") } }
    var hiddenProviders: [String] { didSet { d.set(hiddenProviders, forKey: "hiddenProviders") } }
    var lastProfile: [String: String] { didSet { d.set(lastProfile, forKey: "lastProfile") } }
    var aliases: [String: String] { didSet { d.set(aliases, forKey: "aliases") } }
    var profileSettings: [String: ProfileSettings] {
        didSet { d.set(try? JSONEncoder().encode(profileSettings), forKey: "profileSettings") }
    }
    // Поведінка
    var autoRestoreDNS: Bool { didSet { d.set(autoRestoreDNS, forKey: "autoRestoreDNS") } }
    var dnsWatch: Bool { didSet { d.set(dnsWatch, forKey: "dnsWatch") } }
    var netAutoFix: Bool { didSet { d.set(netAutoFix, forKey: "netAutoFix") } }
    var rememberUser: Bool { didSet { d.set(rememberUser, forKey: "rememberUser") } }
    var rememberGateway: Bool { didSet { d.set(rememberGateway, forKey: "rememberGateway") } }
    var ovpnTimeout: Int { didSet { d.set(ovpnTimeout, forKey: "ovpnTimeout") } }
    var repoPath: String { didSet { d.set(repoPath, forKey: "repoPath") } }
    /// Не використовувати репо CLI навіть якщо воно є (окремий .app).
    var standalone: Bool { didSet { d.set(standalone, forKey: "standalone") } }
    /// Без жодного VPN і з мертвим DNS — запускати DNS Fix самостійно.
    var autoDNSFix: Bool { didSet { d.set(autoDNSFix, forKey: "autoDNSFix") } }
    /// Поки відкрите вікно — бути в Cmd+Tab (і тимчасово в Dock).
    var showInAppSwitcher: Bool {
        didSet { d.set(showInAppSwitcher, forKey: "showInAppSwitcher"); AppSwitcherPolicy.shared.enabled = showInAppSwitcher }
    }
    /// Automatic split DNS: керовані правила живуть у /etc/resolver лише поки їхній тунель піднятий.
    var autoSplitDNS: Bool { didSet { d.set(autoSplitDNS, forKey: "autoSplitDNS") } }
    /// Керовані split-правила: домен → сервери (у /etc/resolver лише поки тунель їх несе).
    var managedSplit: [String: [String]] { didSet { d.set(managedSplit, forKey: "managedSplit") } }
    /// Керовані правила, які прибрав з /etc/resolver сам застосунок (решта зниклих — правка користувача).
    var parkedSplit: [String] { didSet { d.set(parkedSplit, forKey: "parkedSplit") } }
    /// Домени, з яких користувач зняв «лише поки тунель піднятий» — автоматика їх не адоптує.
    var manualSplit: [String] { didSet { d.set(manualSplit, forKey: "manualSplit") } }
    /// Повертати DNS сервісів з еталону, щойно WireGuard-тунелів не лишилось.
    var dnsGuard: Bool { didSet { d.set(dnsGuard, forKey: "dnsGuard") } }
    /// Еталон: сервіс → DNS ([] = DHCP), знятий без WG-тунелів і з живим резолвером.
    var dnsBaseline: [String: [String]] { didSet { d.set(dnsBaseline, forKey: "dnsBaseline") } }
    /// DNS із WG-конфігів, які колись бачили (конфіг може стати недоступним, а залишок — ні).
    var wgDNSSeen: [String] { didSet { d.set(wgDNSSeen, forKey: "wgDNSSeen") } }
    /// Який кандидат обрано основним DNS (кілька тунелів можуть мати однакові сервери).
    var primaryDNSChoice: String? { didSet { d.set(primaryDNSChoice, forKey: "primaryDNSChoice") } }
    /// Свій основний DNS (вибір «Свій…» у DNS → Основний).
    var customDNS: [String] { didSet { d.set(customDNS, forKey: "customDNS") } }
    /// Сервер нашого VPN іде через повний тунель чужого: рішення за RouteIssue.decisionKey —
    /// "keep" (погоджено, не питати) | "direct" (завжди -host маршрут через LAN-шлюз).
    var routeDecisions: [String: String] { didSet { d.set(routeDecisions, forKey: "routeDecisions") } }
    /// Defguard-локації (profileKey), яким віддано пріоритет над Cisco в їхніх мережах (локальний
    /// проксі з адреси тунелю + системний PAC, TunnelProxy): Cisco стирає їхні маршрути.
    var tunnelPriority: [String] { didSet { d.set(tunnelPriority, forKey: "tunnelPriority") } }
    /// Додаткові домени тунелю для проксі (profileKey → домени); решта береться зі split-правил на його DNS.
    var tunnelDomains: [String: [String]] { didSet { d.set(tunnelDomains, forKey: "tunnelDomains") } }
    /// Бажаний порт локального проксі (зайнятий → наступні дев'ять).
    var proxyPort: Int { didSet { d.set(proxyPort, forKey: "proxyPort") } }
    /// -host маршрути, які поставили ми: IP → "шлюз|decisionKey" (щоб прибрати мертві й при скиданні).
    var directRoutes: [String: String] { didSet { d.set(directRoutes, forKey: "directRoutes") } }
    /// Сторонні VPN (за назвою), які дозволено тримати мережу поряд з нашими: без фіолетового
    /// «тримає мережу» і без пропозиції розірвати.
    var allowedForeign: [String] { didSet { d.set(allowedForeign, forKey: "allowedForeign") } }
    /// Підписи локальних мереж для рішень щодо маршрутів: MAC роутера → «Wi-Fi Home» / «en0 · 192.168.1.1».
    var networkNames: [String: String] { didSet { d.set(networkNames, forKey: "networkNames") } }
    // Cisco: власні хости (з портом) — профіль head-end перезаписує, тож тримаємо свої
    var ciscoHosts: [String] { didSet { d.set(ciscoHosts, forKey: "ciscoHosts") } }
    /// Логін і група — окремо для кожного хоста (ключ — ciscoKey(host)), не один на всіх.
    var ciscoUsers: [String: String] { didSet { d.set(ciscoUsers, forKey: "ciscoUsers") } }
    var ciscoGroups: [String: String] { didSet { d.set(ciscoGroups, forKey: "ciscoGroups") } }
    /// Чи просив хост другий фактор (Duo/OTP) минулого разу — для підказок у вікні підключення.
    var ciscoMFA: [String: Bool] { didSet { d.set(ciscoMFA, forKey: "ciscoMFA") } }
    // Сповіщення
    var notifyConnected: Bool { didSet { d.set(notifyConnected, forKey: "notifyConnected") } }
    var notifyDisconnected: Bool { didSet { d.set(notifyDisconnected, forKey: "notifyDisconnected") } }
    var notifyDropped: Bool { didSet { d.set(notifyDropped, forKey: "notifyDropped") } }
    var notifyDNS: Bool { didSet { d.set(notifyDNS, forKey: "notifyDNS") } }
    var notifyForeign: Bool { didSet { d.set(notifyForeign, forKey: "notifyForeign") } }
    var notifyRoutes: Bool { didSet { d.set(notifyRoutes, forKey: "notifyRoutes") } }

    init() {
        d.register(defaults: [
            "iconColored": true, "iconShowCount": true, "iconShowName": false,
            "backgroundInterval": 30,
            "autoRestoreDNS": true, "dnsWatch": true, "netAutoFix": false,
            "rememberUser": true, "rememberGateway": true, "ovpnTimeout": 45,
            "notifyConnected": true, "notifyDisconnected": false, "notifyDropped": true,
            "notifyDNS": true, "notifyForeign": true, "notifyRoutes": true, "dnsGuard": true, "showInAppSwitcher": true,
            "autoSplitDNS": true,
        ])
        iconColored = d.bool(forKey: "iconColored")
        iconShowCount = d.bool(forKey: "iconShowCount")
        iconShowName = d.bool(forKey: "iconShowName")
        backgroundInterval = d.integer(forKey: "backgroundInterval")
        favorites = d.stringArray(forKey: "favorites") ?? []
        providerOrder = d.stringArray(forKey: "providerOrder") ?? Backend.allCases.map(\.rawValue)
        hiddenProviders = d.stringArray(forKey: "hiddenProviders") ?? []
        lastProfile = d.dictionary(forKey: "lastProfile") as? [String: String] ?? [:]
        aliases = d.dictionary(forKey: "aliases") as? [String: String] ?? [:]
        profileSettings = (d.data(forKey: "profileSettings")).flatMap { try? JSONDecoder().decode([String: ProfileSettings].self, from: $0) } ?? [:]
        autoRestoreDNS = d.bool(forKey: "autoRestoreDNS")
        dnsWatch = d.bool(forKey: "dnsWatch")
        netAutoFix = d.bool(forKey: "netAutoFix")
        rememberUser = d.bool(forKey: "rememberUser")
        rememberGateway = d.bool(forKey: "rememberGateway")
        ovpnTimeout = d.integer(forKey: "ovpnTimeout")
        repoPath = d.string(forKey: "repoPath") ?? ""
        standalone = d.bool(forKey: "standalone")
        autoDNSFix = d.bool(forKey: "autoDNSFix")
        dnsGuard = d.bool(forKey: "dnsGuard")
        autoSplitDNS = d.bool(forKey: "autoSplitDNS")
        managedSplit = d.dictionary(forKey: "managedSplit") as? [String: [String]] ?? [:]
        parkedSplit = d.stringArray(forKey: "parkedSplit") ?? []
        manualSplit = d.stringArray(forKey: "manualSplit") ?? []
        showInAppSwitcher = d.bool(forKey: "showInAppSwitcher")
        dnsBaseline = d.dictionary(forKey: "dnsBaseline") as? [String: [String]] ?? [:]
        wgDNSSeen = d.stringArray(forKey: "wgDNSSeen") ?? []
        primaryDNSChoice = d.string(forKey: "primaryDNSChoice")
        customDNS = d.stringArray(forKey: "customDNS") ?? []
        routeDecisions = d.dictionary(forKey: "routeDecisions") as? [String: String] ?? [:]
        tunnelPriority = d.stringArray(forKey: "tunnelPriority") ?? []
        tunnelDomains = d.dictionary(forKey: "tunnelDomains") as? [String: [String]] ?? [:]
        proxyPort = d.object(forKey: "proxyPort") as? Int ?? 47080
        directRoutes = d.dictionary(forKey: "directRoutes") as? [String: String] ?? [:]
        allowedForeign = d.stringArray(forKey: "allowedForeign") ?? []
        networkNames = d.dictionary(forKey: "networkNames") as? [String: String] ?? [:]
        ciscoHosts = d.stringArray(forKey: "ciscoHosts") ?? []
        ciscoUsers = d.dictionary(forKey: "ciscoUsers") as? [String: String] ?? [:]
        ciscoGroups = d.dictionary(forKey: "ciscoGroups") as? [String: String] ?? [:]
        ciscoMFA = d.dictionary(forKey: "ciscoMFA") as? [String: Bool] ?? [:]
        // Старий спільний логін для всіх хостів — не знаємо, чий він, тож не переносимо.
        d.removeObject(forKey: "ciscoLastUser")
        d.removeObject(forKey: "ciscoLastGroup")
        notifyConnected = d.bool(forKey: "notifyConnected")
        notifyDisconnected = d.bool(forKey: "notifyDisconnected")
        notifyDropped = d.bool(forKey: "notifyDropped")
        notifyDNS = d.bool(forKey: "notifyDNS")
        notifyForeign = d.bool(forKey: "notifyForeign")
        notifyRoutes = d.bool(forKey: "notifyRoutes")
    }

    var orderedBackends: [Backend] {
        let known = providerOrder.compactMap(Backend.init(rawValue:))
        return known + Backend.allCases.filter { !known.contains($0) }
    }

    func isFavorite(_ key: String) -> Bool { favorites.contains(key) }
    func toggleFavorite(_ key: String) {
        if let i = favorites.firstIndex(of: key) { favorites.remove(at: i) } else { favorites.append(key) }
    }

    func display(_ p: Profile) -> String { aliases[p.key].flatMap { $0.isEmpty ? nil : $0 } ?? p.title ?? p.name }

    /// Route-fix за замовчуванням: OpenVPN — питати (як vpn-up.sh); WireGuard — ні
    /// (wg-quick сам веде маршрут до endpoint); NE-бекенди route-fix не мають.
    func settings(for p: Profile) -> ProfileSettings {
        if let s = profileSettings[p.key] { return s }
        var s = ProfileSettings()
        s.routeFix = p.backend == .openvpn ? .ask : .off
        return s
    }

    func setSettings(_ s: ProfileSettings, for p: Profile) { profileSettings[p.key] = s }

    nonisolated static func ciscoKey(_ host: String) -> String { host.trimmingCharacters(in: .whitespaces).lowercased() }
    /// Той самий head-end: регістр і стандартний порт не важать (`host` = `host:443`).
    nonisolated static func ciscoSame(_ a: String, _ b: String) -> Bool {
        func n(_ h: String) -> String { let k = ciscoKey(h); return k.hasSuffix(":443") ? String(k.dropLast(4)) : k }
        return n(a) == n(b)
    }
}
