import Foundation
import StoneVPNCore
import StoneVPNShared

/// Сесія Defguard «Connected», але її маршрутів у таблиці ядра немає: їх стер інший VPN.
/// Спостережено з Cisco Secure Client: його «автоматичне виправлення таблиці маршрутизації»
/// видаляє маршрути інших тунелів у мережі, які він вважає своїми (split-include), — лог
/// vpnagentd `Routing table - fixed - deleted route`, у ту саму мілісекунду, що й поява маршруту.
/// NetworkExtension їх назад не ставить, навіть після відключення Cisco, тож трафік тунелю йде повз.
/// DNS тунелю при цьому живий: mDNSResponder питає його scoped на utun (див. dnsProbeSources).
///
/// Вибір користувача «пріоритет Defguard» (`prefs.tunnelPriority`) — локальний проксі, що з'єднується
/// з адреси тунелю (TunnelProxy), + системний PAC через helper: браузери й програми, що беруть
/// системний проксі, ходять у мережі тунелю повз маршрути Cisco. pf тут не допомагає (див. ProxyPlan).
struct NERouteIssue: Identifiable, Equatable {
    var id: String              // profileKey
    var label: String
    var iface: String
    var missing: [String]
    var ciscoUp: Bool
    var byCisco: Bool
    /// Користувач віддав цьому тунелю пріоритет над Cisco.
    var preferred = false
    /// …і проксі працює, а системний PAC веде на нього.
    var steered = false
    var proxyPort: UInt16 = 0
    /// Мережа має власний проксі — системний PAC не чіпаємо, проксі лише для вказаних програм.
    var systemProxyKept = false

    /// Конфлікт із живим Cisco, який стирає маршрути: вибір «хто головний».
    var ciscoConflict: Bool { ciscoUp && byCisco }

    var text: String {
        let nets = missing.joined(separator: ", ")
        if steered, systemProxyKept {
            return String(localized: "\(label) has priority over Cisco for \(nets) through StoneVPN's local proxy, but this network already uses its own proxy, so the system proxy is left as is: point apps at socks5h://127.0.0.1:\(String(proxyPort)) (Terminal: ALL_PROXY=socks5h://127.0.0.1:\(String(proxyPort))).")
        }
        if steered {
            return String(localized: "\(label) has priority over Cisco for \(nets): browsers and apps that use the system proxy reach it through StoneVPN's local proxy, which connects from the tunnel's address. Terminal: ALL_PROXY=socks5h://127.0.0.1:\(String(proxyPort)).")
        }
        if ciscoConflict {
            return String(localized: "Cisco removed the routes of \(label) (\(nets)): its split tunnel claims these networks and deletes any other route into them, so this traffic goes into Cisco. Prefer \(label): a local proxy connects to these networks from the tunnel's address (browsers and apps that use the system proxy) — or disconnect Cisco.")
        }
        let base = String(localized: "\(label) lost its routes (\(nets)) — the session shows “connected”, but its traffic goes nowhere.")
        return byCisco ? base + " " + String(localized: "Cisco removed them while it was connected.") : base
    }
}

extension AppModel {
    /// Повертати маршрути у фоні — лише через актуальний helper (v8 знає routeNetAdd), що відповідає.
    var canRestoreRoutesSilently: Bool { helperQuiet && repairsAllowed }

    /// Проблеми, що ще потребують рішення (не діюче правило пріоритету).
    var neRouteProblems: [NERouteIssue] { neRouteIssues.filter { !$0.steered } }

    func checkNERoutes() async {
        let rows = snap.routes
        let ciscoUp = snap.sessions.contains { $0.backend == .cisco && $0.state == .up }
        var found: [NERouteIssue] = []
        var wanted: [ProxyRoute] = []
        for s in snap.sessions where s.state == .up && s.backend == .defguard && !dgStale.contains(s.name) {
            guard let ifc = s.iface, let key = s.profileKey, !s.declaredRoutes.isEmpty else { continue }
            let missing = Parse.missingRoutes(s.declaredRoutes, iface: ifc, rows: rows)
            let tag = "\(key)|\(ifc)"
            guard !missing.isEmpty else { neRouteTried[tag] = nil; neRouteSince[tag] = nil; continue }
            let since = neRouteSince[tag] ?? Date()
            neRouteSince[tag] = since
            let prof = snap.profiles[.defguard]?.first { $0.key == key }
            let label = "Defguard · \(prof.map(prefs.display) ?? s.name)"
            let byCisco = neCiscoConfirmed.contains(tag)
            // Хто стер — з логу Cisco, але не в шляху refresh (log show може йти секунди).
            if ciscoUp, !byCisco, !neCiscoChecked.contains(tag) {
                neCiscoChecked.insert(tag)
                lookupCiscoDeletion(tag: tag, iface: ifc, missing: missing, since: min(dgConnectedAt[s.name] ?? since, since))
            }
            var issue = NERouteIssue(id: key, label: label, iface: ifc, missing: missing, ciscoUp: ciscoUp, byCisco: byCisco,
                                     preferred: prefs.tunnelPriority.contains(key))
            // Пріоритет над Cisco — явний вибір для цієї локації: проксі з адреси тунелю одразу, не чекаючи
            // підтвердження з логу (після перезапуску застосунку його ще немає, а вікно логу коротке).
            // Якщо маршрути стер не Cisco, проксі однаково працює: з'єднання з адреси тунелю йдуть у нього.
            if issue.preferred, ciscoUp, let route = proxyRoute(for: s, key: key) {
                issue.byCisco = true
                wanted.append(route)
                found.append(issue)
                continue
            }
            // Cisco, що сам їх стирає (або поки це перевіряємо), стер би знову: лише банер.
            let wait = ciscoUp && (byCisco || neCiscoLookups.contains(tag))
            if !wait, canRestoreRoutesSilently, Date().timeIntervalSince(neRouteTried[tag] ?? .distantPast) > 30 {
                neRouteTried[tag] = Date()
                if (try? await quietActions.restoreTunnelRoutes(missing, iface: ifc)) != nil {
                    // Якщо зникнуть знову — перечитати лог: можливо, це Cisco, і тоді не воювати з ним.
                    neCiscoChecked.remove(tag)
                    try? await quietActions.dnsFlush()
                    toast = String(localized: "Restored the routes of \(label): \(missing.joined(separator: ", ")).")
                    continue
                }
            }
            found.append(issue)
        }
        let applied = await reconcileProxy(wanted, interactive: false)
        for i in found.indices where wanted.contains(where: { $0.name == found[i].id }) {
            found[i].steered = applied
            found[i].proxyPort = proxyPort ?? 0
            found[i].systemProxyKept = snap.network.foreignProxy
        }
        let fresh = found.filter { f in
            !f.steered && !neRouteIssues.contains { $0.id == f.id && $0.ciscoUp == f.ciscoUp && $0.byCisco == f.byCisco && $0.steered == f.steered }
        }
        neRouteIssues = found
        if prefs.notifyRoutes {
            for i in fresh { notify(String(localized: "Tunnel routes removed"), i.text) }
        }
    }

    /// Домени тунелю для проксі: додані вручну + split-правила, що ведуть на його DNS.
    func tunnelDomains(_ key: String, dns: [String]) -> [String] {
        var d = Set(prefs.tunnelDomains[key] ?? [])
        let servers = Set(dns)
        for r in splitRules where !servers.isDisjoint(with: r.servers) { d.insert(r.domain) }
        for (dom, sv) in prefs.managedSplit where !servers.isDisjoint(with: sv) { d.insert(dom) }
        return d.sorted()
    }

    /// Маршрут проксі для сесії: лише IPv4 (тунелі з IPv4-адресою; IPv6-DNS для A-запиту з IPv4 не годиться).
    func proxyRoute(for s: Session, key: String) -> ProxyRoute? {
        guard let src = s.address, Parse.ipv4(src) != nil else { return nil }
        let dns = s.dnsServers.filter { Parse.ipv4($0) != nil }
        return ProxyRoute(name: key, source: src, dns: dns, nets: s.declaredRoutes, domains: tunnelDomains(key, dns: dns))
    }

    /// Привести проксі й системний PAC до `routes`. true — проксі працює і PAC веде на нього (будь-яка
    /// версія `?v=` на тому самому порту: вміст PAC проксі вже віддає новий, а нова версія лише змушує
    /// браузер його перечитати — її ставимо, щойно можна). Мережа з власним проксі — PAC не чіпаємо,
    /// пріоритет діє для програм, яким вказано проксі (true).
    /// У фоні PAC змінюється лише через helper (без пароля) і не частіше ніж раз на 30 с.
    @discardableResult
    func reconcileProxy(_ routes: [ProxyRoute], interactive: Bool) async -> Bool {
        guard !TestMode.on else { return false }
        let n = snap.network
        guard !routes.isEmpty else {
            if tunnelProxy.isRunning { tunnelProxy.stop() }
            proxyPort = nil
            proxyRoutes = []
            if ProxyPAC.isOurs(n.pacURL) || n.proxyDisplaced, interactive || canRestoreRoutesSilently,
               interactive || Date().timeIntervalSince(pacTried) > 30 {
                pacTried = Date()
                try? await (interactive ? actions : quietActions).setPAC(nil)
            }
            return false
        }
        let proxy = tunnelProxy
        let preferred = UInt16(clamping: min(max(prefs.proxyPort, 1024), 65000))
        let port: UInt16
        do {
            // Запуск чекає на слухача (до кількох секунд) — не на головному потоці.
            port = try await Task.detached { try proxy.start(preferredPort: preferred) }.value
        } catch {
            if interactive { toast = String(localized: "Local proxy: \(error.localizedDescription)") }
            return false
        }
        proxy.update(routes: routes)
        proxyPort = port
        proxyRoutes = routes
        if n.foreignProxy { return true }
        let url = ProxyPlan.pacURL(port: port, routes: routes)
        if n.pacURL == url { return true }
        let samePort = n.pacURL?.hasPrefix("http://127.0.0.1:\(port)/stonevpn.pac") ?? false
        guard interactive || (canRestoreRoutesSilently && Date().timeIntervalSince(pacTried) > 30) else { return samePort }
        pacTried = Date()
        do {
            try await (interactive ? actions : quietActions).setPAC(url)
            scheduleRefresh()
            return true
        } catch {
            if interactive { toast = String(localized: "System proxy: \(error.localizedDescription)") }
            return samePort
        }
    }

    /// Вихід із застосунку: проксі зникає разом із процесом, тож і системний PAC на нього — прибрати
    /// (лише через helper без пароля; без нього PAC лишається, але з `; DIRECT` браузер іде напряму,
    /// а наступний запуск прибере його сам).
    func releaseProxyOnQuit() {
        tunnelProxy.stop()
        let n = snap.network
        guard ProxyPAC.isOurs(n.pacURL) || n.proxyDisplaced, helperQuiet else { return }
        let quiet = quietActions
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            try? await quiet.setPAC(nil)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 3)
    }

    /// Лог vpnagentd лише від підключення сесії (або появи проблеми) — не за 6 годин; у фоні.
    private func lookupCiscoDeletion(tag: String, iface: String, missing: [String], since: Date) {
        neCiscoLookups.insert(tag)
        let window = Int(min(6 * 3600, max(180, Date().timeIntervalSince(since) + 120)))
        Task {
            let hit = await actions.ciscoDeletedRoutes(lastSeconds: window)
                .contains { $0.iface == iface && missing.contains($0.net) }
            neCiscoLookups.remove(tag)
            if hit { neCiscoConfirmed.insert(tag) }
            await refresh()
        }
    }

    /// Кнопка банера: з живим Cisco — відключити його (маршрути повернуться наступною перевіркою),
    /// інакше — повернути маршрути (без helper — з паролем).
    func resolveNERouteIssue(_ i: NERouteIssue) {
        if i.ciscoConflict, let s = snap.sessions.first(where: { $0.backend == .cisco && $0.state == .up }) {
            let p = (snap.profiles[.cisco] ?? []).first { $0.key == s.profileKey } ?? Profile(backend: .cisco, name: s.name, endpoint: s.name)
            Task {
                await disconnect(p, session: s)
                neRouteTried["\(i.id)|\(i.iface)"] = nil
                await restoreNERoutes(i)
            }
            return
        }
        Task { await restoreNERoutes(i) }
    }

    /// «Пріоритет Defguard»: запам'ятати вибір для локації, запустити проксі й поставити системний PAC
    /// (дія користувача — без helper з паролем). Далі все підтримує checkNERoutes.
    func preferTunnel(_ i: NERouteIssue) {
        if !prefs.tunnelPriority.contains(i.id) { prefs.tunnelPriority.append(i.id) }
        Task {
            var routes = proxyRoutes.filter { $0.name != i.id }
            if let s = snap.sessions.first(where: { $0.profileKey == i.id && $0.state == .up }), let r = proxyRoute(for: s, key: i.id) {
                routes.append(r)
            }
            // Мережа з власним проксі: PAC не ставився — пояснює банер, тост «системний проксі встановлено» був би неправдою.
            if await reconcileProxy(routes, interactive: true), let p = proxyPort, !snap.network.foreignProxy {
                toast = String(localized: "\(i.label) now has priority over Cisco: local proxy 127.0.0.1:\(String(p)), system proxy set.")
            }
            await refresh()
        }
    }

    /// Віддати мережі назад Cisco: зняти вибір; проксі й PAC — якщо більше нікому не потрібні.
    func yieldToCisco(_ i: NERouteIssue) {
        prefs.tunnelPriority.removeAll { $0 == i.id }
        Task {
            await reconcileProxy(proxyRoutes.filter { $0.name != i.id }, interactive: true)
            await refresh()
        }
    }

    /// Скидання з «Рішень» (Маршрути).
    func resetTunnelPriority(_ key: String) {
        if let i = neRouteIssues.first(where: { $0.id == key }) { yieldToCisco(i); return }
        prefs.tunnelPriority.removeAll { $0 == key }
    }

    func restoreNERoutes(_ i: NERouteIssue) async {
        // Перечитати: після відключення Cisco частина могла вже повернутися.
        await refreshAndDiagnose()
        guard let cur = neRouteIssues.first(where: { $0.id == i.id }) else { return }
        do {
            try await actions.restoreTunnelRoutes(cur.missing, iface: cur.iface)
            if helper.isEnabled { try? await actions.dnsFlush() }
            toast = String(localized: "Restored the routes of \(cur.label): \(cur.missing.joined(separator: ", ")).")
        } catch {
            toast = "\(cur.label): \(error.localizedDescription)"
        }
        await refresh()
    }
}
