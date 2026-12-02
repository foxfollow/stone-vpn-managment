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
/// Вибір користувача «пріоритет Defguard» (`prefs.tunnelPriority`) — правило pf через helper
/// (PFSteer): трафік до мереж тунелю йде в нього повз таблицю, Cisco нема що стирати.
struct NERouteIssue: Identifiable, Equatable {
    var id: String              // profileKey
    var label: String
    var iface: String
    var missing: [String]
    var ciscoUp: Bool
    var byCisco: Bool
    /// Користувач віддав цьому тунелю пріоритет над Cisco.
    var preferred = false
    /// …і правило pf уже діє.
    var steered = false

    /// Конфлікт із живим Cisco, який стирає маршрути: вибір «хто головний».
    var ciscoConflict: Bool { ciscoUp && byCisco }

    var text: String {
        let nets = missing.joined(separator: ", ")
        if steered {
            return String(localized: "\(label) has priority over Cisco for \(nets): a firewall rule sends this traffic into the tunnel, bypassing the routes Cisco deletes. Cisco keeps the rest of its networks.")
        }
        if ciscoConflict {
            return String(localized: "Cisco removed the routes of \(label) (\(nets)): its split tunnel claims these networks and deletes any other route into them, so this traffic goes into Cisco. Give \(label) priority for these networks (a firewall rule; Cisco keeps the rest), or disconnect Cisco.")
        }
        let base = String(localized: "\(label) lost its routes (\(nets)) — the session shows “connected”, but its traffic goes nowhere.")
        return byCisco ? base + " " + String(localized: "Cisco removed them while it was connected.") : base
    }
}

extension AppModel {
    /// Повертати маршрути у фоні — лише через актуальний helper (v8 знає routeNetAdd), що відповідає.
    var canRestoreRoutesSilently: Bool { helperQuiet }

    /// Проблеми, що ще потребують рішення (не діюче правило пріоритету).
    var neRouteProblems: [NERouteIssue] { neRouteIssues.filter { !$0.steered } }

    func checkNERoutes() async {
        let rows = snap.routes
        let ciscoUp = snap.sessions.contains { $0.backend == .cisco && $0.state == .up }
        let active = snap.network.steer
        var found: [NERouteIssue] = []
        var wantSteer: [String: [String]] = [:]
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
            // Пріоритет над Cisco: правило pf. Уже діюче правило тримаємо й до підтвердження з логу
            // (після перезапуску застосунку neCiscoConfirmed порожній) — щоб не смикати його.
            if issue.preferred, ciscoUp, byCisco || active[ifc] != nil {
                issue.byCisco = true
                let nets = missing.compactMap(PFSteer.normalizedNet).sorted()
                wantSteer[ifc] = nets
                // Той самий utun після перепідключення може мати іншу адресу — nat тоді вже хибний.
                issue.steered = active[ifc].map { $0.nets.sorted() == nets && $0.address == s.address } ?? false
                if !issue.steered, canRestoreRoutesSilently, Date().timeIntervalSince(steerTried[ifc] ?? .distantPast) > 30 {
                    steerTried[ifc] = Date()
                    if (try? await quietActions.steerSet(iface: ifc, nets: nets)) != nil { issue.steered = true }
                }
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
        await dropStaleSteer(active: active, want: wantSteer)
        let fresh = found.filter { f in
            !f.steered && !neRouteIssues.contains { $0.id == f.id && $0.ciscoUp == f.ciscoUp && $0.byCisco == f.byCisco && $0.steered == f.steered }
        }
        neRouteIssues = found
        if prefs.notifyRoutes {
            for i in fresh { notify(String(localized: "Tunnel routes removed"), i.text) }
        }
    }

    /// Правила, яким більше нема причини жити (Cisco чи тунель відключено, пріоритет знято, utun
    /// змінився) — прибрати. У фоні лише через helper; без нього це зробить disconnect (з паролем).
    private func dropStaleSteer(active: [String: PFSteer.State], want: [String: [String]]) async {
        let stale = active.keys.filter { want[$0] == nil }.sorted()
        guard !stale.isEmpty, canRestoreRoutesSilently else { return }
        let key = "clear:" + stale.joined(separator: ",")
        guard Date().timeIntervalSince(steerTried[key] ?? .distantPast) > 30 else { return }
        steerTried[key] = Date()
        try? await quietActions.steerClear(stale)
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

    /// «Пріоритет Defguard»: запам'ятати вибір для локації й поставити правило pf (дія користувача —
    /// без helper з паролем). Далі правило підтримує checkNERoutes (новий utun, інші мережі).
    func preferTunnel(_ i: NERouteIssue) {
        if !prefs.tunnelPriority.contains(i.id) { prefs.tunnelPriority.append(i.id) }
        Task {
            let nets = i.missing.compactMap(PFSteer.normalizedNet).sorted()
            do {
                try await actions.steerSet(iface: i.iface, nets: nets)
                steerTried[i.iface] = Date()
                toast = String(localized: "\(i.label) now has priority over Cisco for \(nets.joined(separator: ", ")).")
            } catch {
                toast = "\(i.label): \(error.localizedDescription)"
            }
            await refresh()
        }
    }

    /// Скидання з «Рішень» (Маршрути): правило прибере наступна перевірка (у фоні — через helper)
    /// або відключення тунелю.
    func resetTunnelPriority(_ key: String) {
        if let i = neRouteIssues.first(where: { $0.id == key }) { yieldToCisco(i); return }
        prefs.tunnelPriority.removeAll { $0 == key }
    }

    /// Віддати мережі назад Cisco: зняти вибір і правило.
    func yieldToCisco(_ i: NERouteIssue) {
        prefs.tunnelPriority.removeAll { $0 == i.id }
        Task {
            if snap.network.steer[i.iface] != nil {
                do { try await actions.steerClear([i.iface]) } catch { toast = "\(i.label): \(error.localizedDescription)" }
            }
            await refresh()
        }
    }

    func restoreNERoutes(_ i: NERouteIssue) async {
        // Перечитати: після відключення Cisco частина могла вже повернутися.
        await refresh()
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
