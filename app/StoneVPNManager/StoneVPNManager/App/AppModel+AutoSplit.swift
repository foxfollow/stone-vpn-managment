import Foundation
import StoneVPNCore

/// Automatic split DNS (pref `autoSplitDNS`, за замовчуванням увімкнено).
///
/// Split-правило на DNS тунелю (`example.com → 10.x`) ловить і сервер самого VPN
/// (`vpn.example.com`, proxy Defguard для MFA). Поки тунель лежить, 10.x мовчить і VPN не
/// знаходить власного сервера. Тому кероване правило живе в /etc/resolver лише поки живий
/// тунель несе його DNS (маршрут через utun/ipsec або DNS піднятої сесії): перед підключенням
/// воно знімається, після — повертається, після відключення знову знімається.
/// Ручні правила-пастки (ловлять сервер VPN, усі DNS приватні) беруться під керування самі.
extension AppModel {
    /// Чи досяжний DNS-сервер крізь живий тунель.
    func splitCarried() -> (String) -> Bool {
        let rows = snap.routes
        let tunnelDNS = Set(dnsCandidates.filter { $0.kind != .fixed }.flatMap(\.servers))
        return { tunnelDNS.contains($0) || Parse.tunnelCarries($0, rows: rows) }
    }

    func splitIsAuto(_ domain: String) -> Bool { prefs.autoSplitDNS && prefs.managedSplit[domain] != nil }

    /// Підпис стану керованого правила для списку; nil — звичайне правило.
    func splitAutoState(_ domain: String) -> String? {
        guard splitIsAuto(domain) else { return nil }
        return splitOnDisk.contains(domain)
            ? String(localized: "auto · active while its tunnel is up")
            : String(localized: "auto · waits for its tunnel")
    }

    /// Чи вмикати «лише поки тунель піднятий» для нового правила: DNS уже несе тунель
    /// або правило ловить сервер VPN.
    func splitSuggestAuto(domain: String, servers: [String]) -> Bool {
        guard prefs.autoSplitDNS, !servers.isEmpty else { return false }
        return servers.contains(where: splitCarried())
            || !Parse.splitCoveredServers(domain: domain, servers: servers, vpnHosts: vpnServerHosts).isEmpty
    }

    /// Привести /etc/resolver до стану тунелів. `interactive` — дія користувача (запит пароля
    /// без helper допустимий); фоном — лише з helper.
    /// false — запис не вдався (скасований пароль тощо): не повторювати одразу.
    @discardableResult
    func reconcileAutoSplit(interactive: Bool) async -> Bool {
        guard prefs.autoSplitDNS, interactive || helper.isEnabled else { return true }
        let keys = Set(Backend.allCases.flatMap { items(for: $0).map(\.profile.key) })
        if keys != vpnHostsKeys { await loadVPNServerHosts() }
        let plan = Parse.autoSplitPlan(managed: prefs.managedSplit, current: actions.splitRules(),
                                       vpnHosts: vpnServerHosts, carried: splitCarried())
        if !plan.adopt.isEmpty {
            prefs.managedSplit.merge(plan.adopt) { _, new in new }
            notify(String(localized: "Automatic split DNS"),
                   String(localized: "\(plan.adopt.keys.sorted().joined(separator: ", ")) catches a VPN server — the rule now applies only while its tunnel is up."))
        }
        guard !plan.isEmpty else { refreshSplitList(); return true }
        defer { refreshSplitList() }
        do {
            try await actions.splitApply(plan)
            return true
        } catch {
            if interactive { toast = String(localized: "Automatic split DNS: \(error.localizedDescription)") }
            return false
        }
    }

    /// Після підключення: маршрути/DNS тунелю можуть з'явитись на мить пізніше за «Connected»,
    /// тож кілька спроб, поки якесь кероване правило ще чекає (правила інших, лежачих тунелів
    /// теж чекають — це щонайбільше кілька зайвих секунд у фоні).
    func reconcileAutoSplitAfterConnect() async {
        guard prefs.autoSplitDNS, !prefs.managedSplit.isEmpty else { return }
        for attempt in 0..<4 {
            guard await reconcileAutoSplit(interactive: true) else { return }
            let waiting = prefs.managedSplit.keys.contains { !splitOnDisk.contains($0) }
            if !waiting || attempt == 3 { return }
            try? await Task.sleep(for: .seconds(1.5))
            await refresh()
        }
    }
}
