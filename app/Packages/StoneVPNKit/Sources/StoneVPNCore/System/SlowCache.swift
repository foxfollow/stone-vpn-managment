import Foundation

/// Повільне джерело (defguard-client list ~1 с, vpn -s hosts ~2 с) — не частіше раз на хвилину.
/// Прострочене значення віддається одразу, а оновлення йде у фоні: знімок стану на нього не чекає.
/// Невдача (nil) не затирає відомого — раніше один таймаут після сну «стирав» усі профілі на хвилину.
actor SlowCache<T: Sendable> {
    private let ttl: TimeInterval, retry: TimeInterval
    private var value: T?
    private var due = Date.distantPast
    private var loading: Task<Void, Never>?

    init(ttl: TimeInterval = 60, retry: TimeInterval = 15) {
        self.ttl = ttl
        self.retry = retry
    }

    func get(force: Bool, _ load: @escaping @Sendable () async -> T?) async -> T? {
        if force || Date() >= due, loading == nil {
            loading = Task {
                let v = await load()
                if let v { value = v }
                due = Date().addingTimeInterval(v == nil ? retry : ttl)
                loading = nil
            }
        }
        if force || value == nil { await loading?.value }
        return value
    }
}
