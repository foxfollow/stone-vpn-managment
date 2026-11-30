import XCTest
@testable import StoneVPNCore

/// Cancel у вікні підключення має вбити дочірній процес, а не лишити його жити фоном.
final class ShellCancelTests: XCTestCase {
    func testCancelKillsProcess() async {
        let started = Date()
        let t = Task { await Shell.runCancellable("/bin/sleep", ["30"], timeout: 60) }
        try? await Task.sleep(for: .milliseconds(300))
        t.cancel()
        let r = await t.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertFalse(r.ok)
    }

    func testCancelBeforeStart() async {
        let t = Task { () -> ShellResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await Shell.runCancellable("/bin/sleep", ["30"], timeout: 60)
        }
        let started = Date()
        _ = await t.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testNotCancelledRunsNormally() async {
        let r = await Shell.runCancellable("/bin/echo", ["ok"])
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.out.trimmingCharacters(in: .whitespacesAndNewlines), "ok")
    }
}

final class CiscoCancelTests: XCTestCase {
    /// Фальшивий `vpn`, що «підключається» вічно: Cancel має обірвати і script, і його дочірній процес.
    func testCancelStopsConnect() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cisco-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appendingPathComponent("vpn").path
        try "#!/bin/sh\necho 'Contacting vpn.example.com.'\nexec sleep 47\n".write(toFile: cli, atomically: true, encoding: .utf8)
        chmod(cli, 0o755)
        let creds = CiscoCredentials(host: "vpn.example.com", group: "", user: "user", password: "x", secondPassword: "")
        let t = Task { try await CiscoDriver.connect(cli: cli, creds, timeout: 60) { _ in } }
        try await Task.sleep(for: .milliseconds(800))
        let started = Date()
        t.cancel()
        do { _ = try await t.value; XCTFail("must throw") } catch is CancellationError {} catch { XCTFail("\(error)") }
        // stop() сам чекає до ~1.5 с, reapOrphans — 0.5 с; запас на навантажену машину.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        // Процес може зникнути з таблиці не миттєво після SIGKILL — чекаємо до 3 с.
        var alive = true
        for _ in 0..<30 where alive {
            alive = Shell.runSync("/usr/bin/pgrep", ["-f", "sleep 47"]).ok
            if alive { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertFalse(alive, "child left running")
    }
}
