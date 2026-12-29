import Foundation

/// Чим закінчився запуск зовнішньої команди.
public struct ProcessOutcome: Sendable {
    public enum End: Sendable, Equatable { case exited, timedOut, cancelled, launchFailed(String) }
    public var end: End
    public var status: Int32
    public var out: Data
    public var err: Data
    /// Таймаут чи скасування — ніколи не успіх, навіть якщо процес на SIGTERM вийшов з кодом 0.
    public var ok: Bool { end == .exited && status == 0 }
}

/// Скасування запущеної команди з іншого потоку.
public final class ProcessCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var handler: (() -> Void)?
    public init() {}
    public var isSet: Bool { lock.withLock { value } }
    public func set() {
        let h = lock.withLock { value = true; return handler }
        h?()
    }
    func attach(_ h: @escaping () -> Void) { lock.withLock { handler = h } }
}

/// Запуск команди з *гарантованою* верхньою межею часу — спільний для застосунку й root-helper-а.
///
/// `readDataToEndOfFile` + `waitUntilExit` межі не мають: EOF не приходить, поки pipe тримає хоч один
/// нащадок (PostUp у фоні), а SIGTERM можна ігнорувати. Після сну так зависав увесь refresh. Тут дедлайн
/// діє від старту і охоплює stdin, вивід і вихід: SIGTERM групі процесу → `grace` → SIGKILL → повертаємось.
/// Процес вийшов, а pipe хтось тримає — дочитуємо щонайбільше `drain` і не чіпаємо того нащадка.
/// Час — uptime: сон Mac не з'їдає дедлайн команди, що саме працювала.
public enum BoundedProcess {
    static let drain: TimeInterval = 0.5
    /// Більше не зберігаємо (але дочитуємо, щоб не заблокувати процес).
    static let maxOutput = 32 << 20

    /// Pipe, що будить poll(): вихід процесу або скасування. Живе, доки його тримає terminationHandler.
    private final class Wake: @unchecked Sendable {
        private let pipe = Pipe()
        private let lock = NSLock()
        private var done = false
        var fd: Int32 { pipe.fileHandleForReading.fileDescriptor }
        var exited: Bool { lock.withLock { done } }
        init() {
            for h in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { nonblocking(h.fileDescriptor) }
        }
        func poke() { var b: UInt8 = 1; _ = write(pipe.fileHandleForWriting.fileDescriptor, &b, 1) }
        func markExited() { lock.withLock { done = true }; poke() }
        func clear() { var b = [UInt8](repeating: 0, count: 16); while read(fd, &b, b.count) > 0 {} }
    }

    private static func nonblocking(_ fd: Int32) { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

    /// `mergeStderr`: stderr іде в `out` (як `2>&1`).
    public static func run(_ exe: String, _ args: [String], env: [String: String], stdin: String? = nil,
                           mergeStderr: Bool = false, timeout: TimeInterval, grace: TimeInterval = 2,
                           cancel: ProcessCancel? = nil) -> ProcessOutcome {
        var res = ProcessOutcome(end: .exited, status: -1, out: Data(), err: Data())
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = mergeStderr ? out : err
        p.standardInput = stdin == nil ? FileHandle.nullDevice : inp
        let wake = Wake()
        p.terminationHandler = { _ in wake.markExited() }
        cancel?.attach { wake.poke() }
        let start = ProcessInfo.processInfo.systemUptime
        do { try p.run() } catch {
            res.end = .launchFailed(error.localizedDescription)
            return res
        }
        let pid = p.processIdentifier
        // Foundation запускає процес в окремій групі — тоді сигнал дістається і його дітям.
        let ownGroup = getpgid(pid) == pid
        func signalTree(_ s: Int32) { _ = kill(ownGroup ? -pid : pid, s) }

        var outFD = out.fileHandleForReading.fileDescriptor
        var errFD = mergeStderr ? -1 : err.fileHandleForReading.fileDescriptor
        var inFD = stdin == nil ? -1 : inp.fileHandleForWriting.fileDescriptor
        for fd in [outFD, errFD, inFD] where fd >= 0 { nonblocking(fd) }
        if inFD >= 0 { _ = fcntl(inFD, F_SETNOSIGPIPE, 1) }
        let input = Array((stdin ?? "").utf8)
        var sent = 0
        var buf = [UInt8](repeating: 0, count: 64 << 10)

        /// false — EOF або помилка.
        func pump(_ fd: Int32, _ into: inout Data) -> Bool {
            while true {
                let n = read(fd, &buf, buf.count)
                if n > 0 { if into.count < maxOutput { into.append(contentsOf: buf[0..<n]) }; continue }
                if n < 0, errno == EINTR { continue }
                return n < 0 && errno == EAGAIN
            }
        }

        var stopping = 0                          // 0 — працює, 1 — SIGTERM, 2 — SIGKILL
        var deadline = start + timeout
        var exitedAt: TimeInterval?
        loop: while true {
            let now = ProcessInfo.processInfo.systemUptime
            if exitedAt == nil, wake.exited { exitedAt = now }
            if let e = exitedAt {
                if (outFD < 0 && errFD < 0) || now >= e + drain { break }
            } else if stopping == 0, cancel?.isSet == true || now >= deadline {
                res.end = cancel?.isSet == true ? .cancelled : .timedOut
                stopping = 1
                deadline = now + grace
                signalTree(SIGTERM)
            } else if now >= deadline {
                if stopping == 2 { break loop }   // не вбити (uninterruptible) — не чекаємо вічно
                stopping = 2
                deadline = now + 1
                signalTree(SIGKILL)
            }
            let until = exitedAt.map { $0 + drain } ?? deadline
            var fds = [pollfd(fd: outFD, events: Int16(POLLIN), revents: 0), pollfd(fd: errFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: inFD, events: Int16(POLLOUT), revents: 0), pollfd(fd: wake.fd, events: Int16(POLLIN), revents: 0)]
            guard poll(&fds, nfds_t(fds.count), Int32(min(max(until - now, 0) * 1000, 3_600_000)) + 1) > 0 else { continue }
            if fds[3].revents != 0 { wake.clear() }
            if fds[0].revents != 0, !pump(outFD, &res.out) { outFD = -1 }
            if fds[1].revents != 0, !pump(errFD, &res.err) { errFD = -1 }
            if fds[2].revents != 0 {
                let n = input[sent...].withUnsafeBytes { write(inFD, $0.baseAddress, $0.count) }
                if n > 0 { sent += n }
                if sent >= input.count || (n < 0 && errno != EAGAIN && errno != EINTR) {
                    try? inp.fileHandleForWriting.close()
                    inFD = -1
                }
            }
        }
        // Решта групи, що пережила SIGTERM разом із головним процесом.
        if stopping > 0, ownGroup { signalTree(SIGKILL) }
        if exitedAt != nil { res.status = p.terminationStatus }
        for h in [out.fileHandleForReading, err.fileHandleForReading] { try? h.close() }
        if inFD >= 0 { try? inp.fileHandleForWriting.close() }
        return res
    }
}
