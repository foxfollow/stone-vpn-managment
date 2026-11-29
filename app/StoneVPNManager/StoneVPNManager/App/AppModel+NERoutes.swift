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
    /// Повертати маршрути без пароля можна лише через helper, що знає routeNetAdd (v8).
    var canRestoreRoutesSilently: Bool { helper.isEnabled && (helperVersion ?? 0) >= 8 }

    func checkNERoutes() async {
        let rows = snap.routes
        let ciscoUp = snap.sessions.contains { $0.backend == .cisco && $0.state == .up }
        var found: [NERouteIssue] = []
        for s in snap.sessions where s.state == .up && s.backend == .defguard && !dgStale.contains(s.name) {
            guard let ifc = s.iface, let key = s.profileKey, !s.declaredRoutes.isEmpty else { continue }
            let missing = Parse.missingRoutes(s.declaredRoutes, iface: ifc, rows: rows)
            let tag = "\(key)|\(ifc)"
            guard !missing.isEmpty else { neRouteTried[tag] = nil; continue }
            let prof = snap.profiles[.defguard]?.first { $0.key == key }
            let label = "Defguard · \(prof.map(prefs.display) ?? s.name)"
            // Хто стер — з логу Cisco, один раз на сесію (log show ~1.5 с).
            var byCisco = neRouteIssues.first { $0.id == key && $0.iface == ifc }?.byCisco ?? false
            if !byCisco, !neCiscoChecked.contains(tag) {
                neCiscoChecked.insert(tag)
                byCisco = await actions.ciscoDeletedRoutes(lastSeconds: 6 * 3600)
                    .contains { $0.iface == ifc && missing.contains($0.net) }
            }
            // Cisco, що сам їх стирає, стер би знову: тоді лише банер. Інакше — повернути самим.
            if !(ciscoUp && byCisco), canRestoreRoutesSilently,
               Date().timeIntervalSince(neRouteTried[tag] ?? .distantPast) > 30 {
                neRouteTried[tag] = Date()
                if (try? await actions.restoreTunnelRoutes(missing, iface: ifc)) != nil {
                    // Якщо зникнуть знову — перечитати лог: можливо, це Cisco, і тоді не воювати з ним.
                    neCiscoChecked.remove(tag)
                    try? await actions.dnsFlush()
                    toast = String(localized: "Restored the routes of \(label): \(missing.joined(separator: ", ")).")
                    continue
                }
            }
            found.append(NERouteIssue(id: key, label: label, iface: ifc, missing: missing, ciscoUp: ciscoUp, byCisco: byCisco))
        }
        let fresh = found.filter { f in !neRouteIssues.contains { $0.id == f.id && $0.ciscoUp == f.ciscoUp } }
        neRouteIssues = found
        if prefs.notifyRoutes {
            for i in fresh { notify(String(localized: "Tunnel routes removed"), i.text) }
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
