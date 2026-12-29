import XCTest
@testable import StoneVPNCore

final class HostResolverTests: XCTestCase {
    /// Керований «getaddrinfo»: може висіти, рахує виклики.
    private final class Fake: @unchecked Sendable {
        let lock = NSLock()
        var calls: [String: Int] = [:]
        var answers: [String: String] = [:]
        var hang: Set<String> = []
        @Sendable func lookup(_ h: String) -> String? {
            let wait = lock.withLock { calls[h, default: 0] += 1; return hang.contains(h) }
            if wait { Thread.sleep(forTimeInterval: 1.5) }
            return lock.withLock { answers[h] }
        }
        func count(_ h: String) -> Int { lock.withLock { calls[h] ?? 0 } }
    }

    func testHungLookupIsBoundedAndNotRepeated() async {
        let f = Fake()
        f.answers = ["ok.example.com": "192.0.2.1", "slow.example.com": "192.0.2.2"]
        f.hang = ["slow.example.com"]
        let r = HostResolver(lookup: f.lookup)
        let hosts = ["ok.example.com", "slow.example.com", "198.51.100.7"]
        var s = Date()
        var a = await r.resolve(hosts, timeout: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(s), 1)
        XCTAssertEqual(a, ["ok.example.com": "192.0.2.1", "198.51.100.7": "198.51.100.7"])
        // Поки перший getaddrinfo висить — ні нового потоку, ні нового чекання.
        s = Date()
        _ = await r.resolve(hosts, timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(s), 0.5)
        XCTAssertEqual(f.count("slow.example.com"), 1)
        // Запізніла відповідь — у кеші.
        try? await Task.sleep(for: .seconds(1.8))
        a = await r.resolve(hosts, timeout: 0.3)
        XCTAssertEqual(a["slow.example.com"], "192.0.2.2")
    }

    func testKeepsLastKnownWhenDNSDies() async {
        let f = Fake()
        f.answers = ["vpn.example.com": "192.0.2.1"]
        let r = HostResolver(lookup: f.lookup)
        _ = await r.resolve(["vpn.example.com"], timeout: 1)
        f.lock.withLock { f.answers = [:] }
        await r.invalidate()                              // сон: перевірити знову
        var a = await r.resolve(["vpn.example.com"], timeout: 1)
        XCTAssertEqual(a["vpn.example.com"], "192.0.2.1")
        a = await r.resolve(["vpn.example.com"], timeout: 1)
        XCTAssertEqual(f.count("vpn.example.com"), 2)     // невдача → пауза, без повтору щоразу
    }
}

final class SlowCacheTests: XCTestCase {
    func testFailureKeepsValue() async {
        let c = SlowCache<[String]>(ttl: 0, retry: 0)
        var v = await c.get(force: true) { ["a"] }
        XCTAssertEqual(v, ["a"])
        v = await c.get(force: true) { nil }
        XCTAssertEqual(v, ["a"])
    }

    func testExpiredValueReturnsWithoutWaiting() async {
        let c = SlowCache<[String]>(ttl: 0, retry: 0)
        _ = await c.get(force: false) { ["a"] }
        let s = Date()
        let v = await c.get(force: false) { try? await Task.sleep(for: .seconds(2)); return ["b"] }
        XCTAssertEqual(v, ["a"])
        XCTAssertLessThan(Date().timeIntervalSince(s), 1)
    }

    func testFirstFailureIsNotRetriedAtOnce() async {
        let c = SlowCache<[String]>()
        let a = await c.get(force: false) { nil }
        let b = await c.get(force: false) { ["late"] }
        XCTAssertNil(a)
        XCTAssertNil(b)
    }
}

final class SessionLivenessTests: XCTestCase {
    func testWGMappingWithoutInterfaceIsNotUp() {
        let map: [(String, String?)] = [("live", "utun4"), ("dead", "utun9"), ("nosock", "utun5"), ("hidden", nil)]
        let exists: (String) -> Bool = { $0 != "utun9" }
        XCTAssertEqual(StatusReader.wgAlive(map, socks: ["utun4", "utun9"], exists: exists).map(\.0), ["live", "hidden"])
        XCTAssertEqual(StatusReader.wgAlive(map, socks: nil, exists: exists).map(\.0), ["live", "nosock", "hidden"])
        XCTAssertEqual(StatusReader.wgAlive([("hidden", nil)], socks: [], exists: exists).count, 0)
    }

    func testOpenVPNOldLogWithoutInterface() {
        let st = Parse.ovpnLog("Opened utun device utun7\nInitialization Sequence Completed\n")
        XCTAssertEqual(StatusReader.ovpnState(st, exists: { _ in true }), .up)
        XCTAssertNotEqual(StatusReader.ovpnState(st, exists: { _ in false }), .up)
    }

    func testCiscoSilenceIsNotDisconnect() {
        XCTAssertTrue(Parse.ciscoDisconnected(">> state: Disconnected\n"))
        XCTAssertFalse(Parse.ciscoAnswered(""))
        XCTAssertFalse(Parse.ciscoDisconnected(""))
        XCTAssertFalse(Parse.ciscoDisconnected(">> state: Disconnecting\n".replacingOccurrences(of: "Disconnecting", with: "Reconnecting")))
        XCTAssertFalse(Parse.ciscoDisconnected(">> state: Connected\n>> notice: Connected to vpn.example.com.\n"))
    }

    func testPhysicalLink() {
        XCTAssertTrue(Interfaces.hasPhysicalLink(["en0": "192.0.2.10", "utun4": "198.51.100.2"]))
        XCTAssertFalse(Interfaces.hasPhysicalLink(["utun4": "198.51.100.2", "bridge100": "192.0.2.1", "en0": "169.254.3.4"]))
    }
}
