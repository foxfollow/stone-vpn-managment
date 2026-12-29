import Foundation

/// Адреси серверів VPN для фонових перевірок. getaddrinfo не має дедлайну: через split-правило на DNS
/// лежачого тунелю він висить десятки секунд, і після сну це тримало весь refresh. Тут:
/// - усі хости паралельно, спільний короткий дедлайн;
/// - на хост щонайбільше один getaddrinfo одночасно — повтори не накопичують завислих потоків;
/// - після невдачі — пауза `retry`; відповідь, що запізнилась, потрапляє в кеш;
/// - остання відома адреса повертається й тоді, коли DNS мертвий (він може бути саме тим, що зламано).
public actor HostResolver {
    private struct Entry { var ip: String?; var okAt: Date?; var failedAt: Date? }
    private final class Waiter {
        var left: Set<String>
        var cont: CheckedContinuation<Void, Never>?
        init(_ l: Set<String>, _ c: CheckedContinuation<Void, Never>) { left = l; cont = c }
    }

    private let ttl: TimeInterval, retry: TimeInterval
    private let lookup: @Sendable (String) -> String?
    private var cache: [String: Entry] = [:]
    private var inFlight: Set<String> = []
    private var waiters: [Waiter] = []

    public init(ttl: TimeInterval = 300, retry: TimeInterval = 30,
                lookup: @escaping @Sendable (String) -> String? = { Interfaces.resolve($0) }) {
        self.ttl = ttl
        self.retry = retry
        self.lookup = lookup
    }

    /// host → IP (свіжа або остання відома). Немає в словнику = адреса невідома.
    public func resolve(_ hosts: [String], timeout: TimeInterval) async -> [String: String] {
        let now = Date()
        var wait: Set<String> = []
        for h in Set(hosts) where Parse.ipv4(h) == nil {
            let e = cache[h]
            if let t = e?.okAt, now.timeIntervalSince(t) < ttl { continue }
            if let t = e?.failedAt, now.timeIntervalSince(t) < retry { continue }
            guard inFlight.insert(h).inserted else { continue }     // уже висить із минулого разу — не чекати знову
            wait.insert(h)
            let lookup = lookup
            DispatchQueue.global(qos: .utility).async {
                let ip = lookup(h)
                Task { await self.finished(h, ip) }
            }
        }
        if !wait.isEmpty {
            await withCheckedContinuation { c in
                let w = Waiter(wait, c)
                waiters.append(w)
                Task {
                    try? await Task.sleep(for: .seconds(timeout))
                    self.expire(w)
                }
            }
        }
        var out: [String: String] = [:]
        for h in hosts { out[h] = Parse.ipv4(h) != nil ? h : cache[h]?.ip }
        return out
    }

    /// Мережа змінилась / Mac прокинувся: адреси лишаються як останні відомі, але перевіряються знову.
    public func invalidate() {
        for h in cache.keys { cache[h]?.okAt = nil; cache[h]?.failedAt = nil }
    }

    private func finished(_ h: String, _ ip: String?) {
        inFlight.remove(h)
        if let ip { cache[h] = Entry(ip: ip, okAt: Date(), failedAt: nil) }
        else { cache[h, default: Entry()].failedAt = Date() }
        for w in waiters {
            w.left.remove(h)
            if w.left.isEmpty { release(w) }
        }
    }

    private func expire(_ w: Waiter) { release(w) }

    private func release(_ w: Waiter) {
        waiters.removeAll { $0 === w }
        w.cont?.resume()
        w.cont = nil
    }
}
