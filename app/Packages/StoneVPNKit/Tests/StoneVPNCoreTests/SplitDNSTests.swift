import XCTest
@testable import StoneVPNCore

/// Split-правило на DNS тунелю не повинне ловити сервер самого VPN.
final class SplitDNSTests: XCTestCase {
    func testEndpointHost() {
        XCTAssertEqual(Parse.endpointHost("vpn.example.com:51820"), "vpn.example.com")
        XCTAssertEqual(Parse.endpointHost("VPN.example.com:1194 udp"), "vpn.example.com")
        XCTAssertEqual(Parse.endpointHost("https://proxy.example.com/"), "proxy.example.com")
        XCTAssertEqual(Parse.endpointHost("https://proxy.example.com:8443/api"), "proxy.example.com")
        XCTAssertEqual(Parse.endpointHost("[2001:db8::1]:51820"), "2001:db8::1")
        XCTAssertEqual(Parse.endpointHost("2001:db8::1"), "2001:db8::1")
        XCTAssertEqual(Parse.endpointHost("vpn.example.com."), "vpn.example.com")
        XCTAssertEqual(Parse.endpointHost("192.0.2.7:443"), "192.0.2.7")
    }

    func testSplitRuleCovering() {
        let rules = [(domain: "example.com", servers: ["10.0.0.53"]),
                     (domain: "int.example.com", servers: ["10.0.1.53"]),
                     (domain: "corp", servers: ["10.9.9.9"])]
        XCTAssertEqual(Parse.splitRule(covering: "vpn.example.com:51820", in: rules)?.domain, "example.com")
        XCTAssertEqual(Parse.splitRule(covering: "git.int.example.com", in: rules)?.domain, "int.example.com")
        XCTAssertEqual(Parse.splitRule(covering: "example.com", in: rules)?.domain, "example.com")
        XCTAssertNil(Parse.splitRule(covering: "notexample.com", in: rules))
        XCTAssertNil(Parse.splitRule(covering: "198.51.100.4", in: rules))
        XCTAssertEqual(Parse.splitRule(covering: "a.corp", in: rules)?.domain, "corp")
    }

    func testPrivate() {
        for ip in ["10.0.0.53", "172.16.0.1", "172.31.255.255", "192.168.1.1", "100.64.0.1", "100.127.0.1", "169.254.1.1"] {
            XCTAssertTrue(Parse.isPrivateIPv4(ip), ip)
        }
        for ip in ["8.8.8.8", "172.32.0.1", "100.128.0.1", "192.0.2.1", "1.1.1.1", "x"] {
            XCTAssertFalse(Parse.isPrivateIPv4(ip), ip)
        }
        XCTAssertTrue(Parse.isPrivateIPv6("fd00::53"))
        XCTAssertFalse(Parse.isPrivateIPv6("2001:4860:4860::8888"))
    }

    func testCoveredServers() {
        let hosts = ["vpn.example.com": "loc-a", "proxy.example.com": "Defguard", "vpn.other.test": "ovpn"]
        let hit = Parse.splitCoveredServers(domain: "example.com", servers: ["10.0.0.53"], vpnHosts: hosts)
        XCTAssertEqual(hit.map(\.host), ["proxy.example.com", "vpn.example.com"])
        XCTAssertEqual(hit.last?.owner, "loc-a")
        // Вужче правило — сервери поза ним.
        XCTAssertTrue(Parse.splitCoveredServers(domain: "int.example.com", servers: ["10.0.0.53"], vpnHosts: hosts).isEmpty)
        // Публічний DNS відповість і без тунелю.
        XCTAssertTrue(Parse.splitCoveredServers(domain: "example.com", servers: ["10.0.0.53", "1.1.1.1"], vpnHosts: hosts).isEmpty)
    }

    func testResolveAllTimesOut() async {
        let r = await Interfaces.resolveAll(["127.0.0.1", "192.0.2.9"], timeout: 2)
        XCTAssertEqual(r["127.0.0.1"], "127.0.0.1")
        XCTAssertEqual(r["192.0.2.9"], "192.0.2.9")   // IP-літерал — без DNS
        let none = await Interfaces.resolveAll(["nonexistent.invalid"], timeout: 3)
        XCTAssertNil(none["nonexistent.invalid"])
    }
}

final class AutoSplitTests: XCTestCase {
    let hosts = ["vpn.example.com": "loc-a"]
    let rows = [RouteRow(dest: "default", gateway: "192.0.2.1", flags: "UGScg", iface: "en0"),
                RouteRow(dest: "10.0/16", gateway: "utun5", flags: "USc", iface: "utun5")]

    func testCarries() {
        XCTAssertTrue(Parse.tunnelCarries("10.0.0.53", rows: rows))
        XCTAssertFalse(Parse.tunnelCarries("10.9.0.53", rows: rows))
        let full = rows + [RouteRow(dest: "0/1", gateway: "utun6", flags: "UGSc", iface: "utun6"),
                           RouteRow(dest: "128.0/1", gateway: "utun6", flags: "UGSc", iface: "utun6")]
        XCTAssertTrue(Parse.tunnelCarries("10.9.0.53", rows: full))
    }

    func testAdoptAndParkWhileDown() {
        let p = Parse.autoSplitPlan(managed: [:], current: [(domain: "example.com", servers: ["10.0.0.53"]),
                                                             (domain: "lan.test", servers: ["10.9.0.1"])],
                                    vpnHosts: hosts, carried: { _ in false })
        XCTAssertEqual(p.adopt, ["example.com": ["10.0.0.53"]])     // lan.test не ловить VPN — не чіпаємо
        XCTAssertEqual(p.park, ["example.com"])
        XCTAssertTrue(p.apply.isEmpty)
    }

    func testApplyWhenUp() {
        let p = Parse.autoSplitPlan(managed: ["example.com": ["10.0.0.53"]], current: [],
                                    vpnHosts: hosts, carried: { Parse.tunnelCarries($0, rows: self.rows) })
        XCTAssertEqual(p.apply, ["example.com": ["10.0.0.53"]])
        XCTAssertTrue(p.park.isEmpty && p.adopt.isEmpty)
    }

    func testStableAndRewrite() {
        let up: (String) -> Bool = { _ in true }
        XCTAssertTrue(Parse.autoSplitPlan(managed: ["example.com": ["10.0.0.53"]],
                                          current: [(domain: "example.com", servers: ["10.0.0.53"])],
                                          vpnHosts: hosts, carried: up).isEmpty)
        // Сервери змінили в застосунку — переписати файл.
        XCTAssertEqual(Parse.autoSplitPlan(managed: ["example.com": ["10.0.0.54"]],
                                           current: [(domain: "example.com", servers: ["10.0.0.53"])],
                                           vpnHosts: hosts, carried: up).apply, ["example.com": ["10.0.0.54"]])
        // Лежить і файлу нема — нічого робити.
        XCTAssertTrue(Parse.autoSplitPlan(managed: ["example.com": ["10.0.0.53"]], current: [],
                                          vpnHosts: hosts, carried: { _ in false }).isEmpty)
    }
}
