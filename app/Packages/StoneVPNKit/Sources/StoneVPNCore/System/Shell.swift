import Foundation
import StoneVPNShared

public struct ShellResult: Sendable {
    public var status: Int32
    public var out: String
    public var err: String
    /// Команду зупинено за таймаутом: `out` неповний, а відсутність чогось у ньому нічого не доводить.
    public var timedOut = false
    public var ok: Bool { status == 0 && !timedOut }
}

/// Запуск зовнішніх команд без шелу (argv напряму) з таймаутом (межу гарантує BoundedProcess).
public enum Shell {
    public static let path = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    public static func run(_ exe: String, _ args: [String] = [], stdin: String? = nil, timeout: TimeInterval = 15) async -> ShellResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runSync(exe, args, stdin: stdin, timeout: timeout))
            }
        }
    }

    /// Як `run`, але скасування Task завершує процес (SIGTERM, через 2 с — SIGKILL).
    /// Лише для дій користувача, які він може скасувати: звичайний `run` не обривають,
    /// щоб скасований debounce не лишав знімок стану напівзібраним.
    public static func runCancellable(_ exe: String, _ args: [String] = [], timeout: TimeInterval = 15) async -> ShellResult {
        let cancel = ProcessCancel()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: runSync(exe, args, timeout: timeout, cancel: cancel))
                }
            }
        } onCancel: { cancel.set() }
    }

    public static func runSync(_ exe: String, _ args: [String] = [], stdin: String? = nil, timeout: TimeInterval = 15,
                               cancel: ProcessCancel? = nil) -> ShellResult {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        env["LC_ALL"] = "en_US.UTF-8"     // стабільний англійський вивід утиліт для парсерів
        let r = BoundedProcess.run(exe, args, env: env, stdin: stdin, timeout: timeout, cancel: cancel)
        var res = ShellResult(status: r.status, out: String(decoding: r.out, as: UTF8.self), err: String(decoding: r.err, as: UTF8.self))
        switch r.end {
        case .exited: break
        case .launchFailed(let e): res.status = -1; res.err = e
        case .cancelled: if res.status == 0 { res.status = -1 }
        case .timedOut:
            res.timedOut = true
            if res.status == 0 { res.status = -1 }
            let name = (exe as NSString).lastPathComponent
            let note = String(localized: "\(name) did not respond within \(Int(timeout)) s", bundle: .module)
            res.err += (res.err.isEmpty || res.err.hasSuffix("\n") ? "" : "\n") + note
        }
        return res
    }

    public static func which(_ candidates: [String]) -> String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
