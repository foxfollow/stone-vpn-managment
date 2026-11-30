import Foundation
import StoneVPNCore

/// Сесія Defguard «Connected», але її маршрутів у таблиці ядра немає: їх стер інший VPN.
/// Спостережено з Cisco Secure Client: його «автоматичне виправлення таблиці маршрутизації»
/// видаляє маршрути інших тунелів у мережі, які він вважає своїми (split-include), — лог
/// vpnagentd `Routing table - fixed - deleted route`. NetworkExtension їх назад не ставить,
/// навіть після відключення Cisco, тож трафік і DNS тунелю (часто це основний DNS) ідуть повз.
struct NERouteIssue: Identifiable, Equatable {
    var id: String              // profileKey
    var label: String
    var iface: String
    var missing: [String]
    var ciscoUp: Bool
    var byCisco: Bool

    var text: String {
        let nets = missing.joined(separator: ", ")
        if ciscoUp && byCisco {
            return String(localized: "Cisco removed the routes of \(label) (\(nets)): its split tunnel claims these networks, so this tunnel's traffic and DNS go nowhere. The two can't work at the same time — disconnect Cisco and the routes come back.")
        }
        let base = String(localized: "\(label) lost its routes (\(nets)) — the session shows “connected”, but its traffic and DNS go nowhere.")
        return byCisco ? base + " " + String(localized: "Cisco removed them while it was connected.") : base
    }
}

extension AppModel {
    /// Повертати маршрути у фоні — лише через актуальний helper (v8 знає routeNetAdd), що відповідає.
    var canRestoreRoutesSilently: Bool { helperQuiet }

    func checkNERoutes() async {
        let rows = snap.routes
        let ciscoUp = snap.sessions.contains { $0.backend == .cisco && $0.state == .up }
        var found: [NERouteIssue] = []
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
            found.append(NERouteIssue(id: key, label: label, iface: ifc, missing: missing, ciscoUp: ciscoUp, byCisco: byCisco))
        }
        let fresh = found.filter { f in !neRouteIssues.contains { $0.id == f.id && $0.ciscoUp == f.ciscoUp && $0.byCisco == f.byCisco } }
        neRouteIssues = found
        if prefs.notifyRoutes {
            for i in fresh { notify(String(localized: "Tunnel routes removed"), i.text) }
        }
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
        if i.ciscoUp && i.byCisco, let s = snap.sessions.first(where: { $0.backend == .cisco && $0.state == .up }) {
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
