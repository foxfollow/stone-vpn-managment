import XCTest
@testable import StoneVPNCore
import StoneVPNShared

/// Таймаут команди — справжня верхня межа, а не «колись після EOF».
final class BoundedProcessTests: XCTestCase {
    private func timed(_ f: () -> ShellResult) -> (ShellResult, TimeInterval) {
        let s = Date()
        let r = f()
        return (r, Date().timeIntervalSince(s))
    }

    func testChildHoldingPipeDoesNotBlock() {
        let (r, t) = timed { Shell.runSync("/bin/sh", ["-c", "echo hi; sleep 8 & exit 0"], timeout: 5) }
        XCTAssertLessThan(t, 4)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.out, "hi\n")
    }

    func testIgnoredTermIsKilledAndIsNotSuccess() {
        let (r, t) = timed { Shell.runSync("/bin/sh", ["-c", "trap '' TERM; sleep 9; sleep 9; exit 0"], timeout: 0.5) }
        XCTAssertLessThan(t, 6)
        XCTAssertTrue(r.timedOut)
        XCTAssertFalse(r.ok)
        XCTAssertFalse(r.err.isEmpty)
    }

    /// На SIGTERM процес чемно виходить з 0 — однаково не успіх.
    func testCleanExitOnTermIsNotSuccess() {
        let (r, _) = timed { Shell.runSync("/bin/sh", ["-c", "trap 'exit 0' TERM; while :; do sleep 0.1; done"], timeout: 0.5) }
        XCTAssertTrue(r.timedOut)
        XCTAssertFalse(r.ok)
    }

    func testTimeoutStopsChildrenToo() {
        let mark = "8\(Int.random(in: 100_000...999_999))"
        _ = Shell.runSync("/bin/sh", ["-c", "sleep \(mark) & sleep \(mark)"], timeout: 0.5)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(Shell.runSync("/usr/bin/pgrep", ["-f", "sleep \(mark)"]).ok)
    }

    func testLargeOutputOnBothStreamsAndStdin() {
        let input = String(repeating: "x", count: 1_000_000)
        let (r, _) = timed { Shell.runSync("/bin/sh", ["-c", "head -c 3000000 /dev/zero >&2; cat"], stdin: input, timeout: 20) }
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.out.utf8.count, 1_000_000)
        XCTAssertEqual(r.err.utf8.count, 3_000_000)
    }

    /// Процес не читає stdin — запис не має блокувати повз дедлайн.
    func testUnreadStdinIsBounded() {
        let (r, t) = timed { Shell.runSync("/bin/sleep", ["9"], stdin: String(repeating: "x", count: 1_000_000), timeout: 0.5) }
        XCTAssertLessThan(t, 5)
        XCTAssertTrue(r.timedOut)
    }

    func testExitStatusAndLaunchFailure() {
        XCTAssertEqual(Shell.runSync("/bin/sh", ["-c", "exit 3"]).status, 3)
        XCTAssertEqual(Shell.runSync("/nonexistent/tool").status, -1)
    }
}

final class PrivOpBudgetTests: XCTestCase {
    /// Застосунок мусить чекати довше, ніж helper може працювати (черга + бюджет).
    func testClientOutwaitsHelper() {
        let ops: [PrivOp] = [.wgUp(confPath: "/x"), .wgDown(confPath: "/x"), .ovpnStop(pid: 2), .dnsFlush, .proxyPAC(url: nil),
                             .batch(Array(repeating: .dnsSet(service: "s", servers: []), count: 20))]
        for op in ops {
            XCTAssertFalse(op.isReadOnly)
            XCTAssertGreaterThan(op.replyDeadline, op.budget + PrivOp.queueWait)
            XCTAssertLessThanOrEqual(op.budget, 120)
        }
        XCTAssertTrue(PrivOp.readLog(path: "/tmp/openvpn.log").isReadOnly)
        XCTAssertFalse(PrivOp.batch([.wgRuntime, .dnsFlush]).isReadOnly)
    }

    func testKindHidesArguments() {
        let k = PrivOp.batch([.ovpnStart(profilePath: "/p/secret.ovpn", username: "user", password: "pw", addDev: true), .dnsFlush]).kind
        XCTAssertEqual(k, "batch(ovpnStart,dnsFlush)")
    }
}
