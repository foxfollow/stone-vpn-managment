import Foundation
import Network

/// Локальний проксі «пріоритету тунелю» (див. ProxyPlan): SOCKS5 / SOCKS4a / HTTP CONNECT і
/// `GET /stonevpn.pac` на одному порту 127.0.0.1. З'єднання до доменів і мереж тунелю відкриваються
/// з адреси тунелю (`requiredLocalEndpoint`) — ядро веде їх scoped у його utun, повз маршрути Cisco;
/// решта — напряму, як без проксі. Працює в процесі застосунку, root не потрібен.
///
/// Слухає лише loopback, але будь-який локальний процес (і інший користувач Mac) може ним
/// скористатися, поки він працює: так само, як дістатися мереж тунелю, будучи на цьому Mac.
public final class TunnelProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.foxfollow.stonevpnmanager.proxy")
    private var listener: NWListener?
    private var routes: [ProxyRoute] = []
    private var sessions: [ObjectIdentifier: ProxySession] = [:]
    private var dnsCache: [String: (ip: String, until: Date)] = [:]
    private var _port: UInt16 = 0
    private var _lastError: String?

    public init() {}

    public var port: UInt16 { queue.sync { _port } }
    public var isRunning: Bool { queue.sync { listener != nil && _port != 0 } }
    public var lastError: String? { queue.sync { _lastError } }
    public var activeConnections: Int { queue.sync { sessions.count } }

    /// Запустити (якщо ще не працює) на `preferredPort` або одному з наступних дев'яти.
    @discardableResult
    public func start(preferredPort: UInt16) throws -> UInt16 {
        if isRunning { return port }
        var lastErr: Error?
        let first = max(Int(preferredPort), 1024)
        for p in first..<min(first + 10, 65536) {
            do { try listen(on: UInt16(p)); return UInt16(p) } catch { lastErr = error }
        }
        throw lastErr ?? NWError.posix(.EADDRINUSE)
    }

    private func listen(on p: UInt16) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!)
        let l = try NWListener(using: params)
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        l.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready: sem.signal()
            case .waiting(let e):
                // Порт зайнятий тощо: не чекати — наступний порт.
                failure = e
                sem.signal()
            case .failed(let e):
                failure = e
                sem.signal()
                self?.queue.async { if self?.listener === l { self?.listener = nil; self?._port = 0; self?._lastError = e.localizedDescription } }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        queue.sync { listener = l }
        l.start(queue: queue)
        if sem.wait(timeout: .now() + 3) == .timedOut { failure = NWError.posix(.ETIMEDOUT) }
        if let failure {
            l.cancel()
            queue.sync { if listener === l { listener = nil } }
            throw failure
        }
        queue.sync { _port = p; _lastError = nil }
    }

    public func update(routes new: [ProxyRoute]) {
        queue.sync {
            if routes != new { dnsCache = [:] }
            routes = new
        }
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            _port = 0
            for s in sessions.values { s.close() }
            sessions = [:]
            dnsCache = [:]
        }
    }

    // MARK: на черзі проксі

    private func accept(_ c: NWConnection) {
        let s = ProxySession(client: c, proxy: self, queue: queue)
        sessions[ObjectIdentifier(s)] = s
        s.start()
    }

    func finished(_ s: ProxySession) { sessions[ObjectIdentifier(s)] = nil }

    var currentRoutes: [ProxyRoute] { routes }
    var pacBody: String { ProxyPlan.pac(routes: routes, port: _port) }

    /// Куди і з якої адреси вести з'єднання. Викликається на черзі проксі; DNS — поза нею.
    func resolve(_ host: String, completion: @escaping (_ ip: String?, _ source: String?, _ direct: NWEndpoint.Host?) -> Void) {
        let snapshot = routes
        if Parse.ipv4(host) != nil {
            completion(host, ProxyPlan.route(forIP: host, in: snapshot)?.source, nil)
            return
        }
        let key = host.lowercased()
        if let c = dnsCache[key], c.until > Date() {
            completion(c.ip, ProxyPlan.route(forIP: c.ip, in: snapshot)?.source ?? ProxyPlan.route(forHost: host, in: snapshot)?.source, nil)
            return
        }
        let byDomain = ProxyPlan.route(forHost: host, in: snapshot)
        DispatchQueue.global().async { [weak self] in
            var ip: String?
            if let r = byDomain {
                ip = TunnelProxy.tunnelLookup(host, source: r.source, servers: r.dns)
            }
            // Поза доменами (або DNS тунелю мовчить): системний резолвер — і якщо адреса в мережі тунелю,
            // все одно з адреси тунелю (ім'я міг віддати catch-all DNS Defguard).
            if ip == nil { ip = TunnelProxy.systemLookup(host) }
            self?.queue.async {
                guard let self else { return }
                guard let ip else {
                    completion(nil, nil, byDomain == nil ? NWEndpoint.Host(host) : nil)
                    return
                }
                self.dnsCache[key] = (ip, Date().addingTimeInterval(60))
                let src = ProxyPlan.route(forIP: ip, in: self.routes)?.source ?? byDomain?.source
                completion(ip, src, nil)
            }
        }
    }

    /// A-запит до DNS тунелю з адреси тунелю (UDP, scoped так само, як TCP).
    static func tunnelLookup(_ name: String, source: String, servers: [String]) -> String? {
        for server in servers {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var la = sockaddr_in()
            la.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            la.sin_family = sa_family_t(AF_INET)
            guard inet_pton(AF_INET, source, &la.sin_addr) == 1 else { return nil }
            let bound = withUnsafePointer(to: &la) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard bound == 0 else { continue }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var ra = sockaddr_in()
            ra.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            ra.sin_family = sa_family_t(AF_INET)
            ra.sin_port = in_port_t(53).bigEndian
            guard inet_pton(AF_INET, server, &ra.sin_addr) == 1 else { continue }
            // connect(): ядро віддає сокету лише відповіді від цього сервера — підроблену відповідь
            // з іншої адреси (перебір id) не прийме.
            let connected = withUnsafePointer(to: &ra) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
            guard connected == 0 else { continue }
            let id = UInt16.random(in: 1...UInt16.max)
            guard let q = ProxyPlan.dnsQuery(name, id: id) else { return nil }
            let sent = q.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            guard sent == q.count else { continue }
            var buf = [UInt8](repeating: 0, count: 1500)
            for _ in 0..<3 {
                let n = recv(fd, &buf, buf.count, 0)
                guard n > 0 else { break }
                if let a = ProxyPlan.dnsAnswers(Array(buf[0..<n]), id: id) {
                    if let first = a.first { return first }
                    break                           // відповідь без A (NXDOMAIN / лише AAAA)
                }
            }
        }
        return nil
    }

    static func systemLookup(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        guard let sa = first.pointee.ai_addr else { return nil }
        var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)).map { _ in String(cString: buf) }
    }
}

/// Одне клієнтське з'єднання: розбір запиту → з'єднання з ціллю → двобічна перекачка.
final class ProxySession: @unchecked Sendable {
    private let client: NWConnection
    private weak var proxy: TunnelProxy?
    private let queue: DispatchQueue
    private var upstream: NWConnection?
    private var buffer: [UInt8] = []
    private var greeted = false
    private var closed = false

    init(client: NWConnection, proxy: TunnelProxy, queue: DispatchQueue) {
        self.client = client
        self.proxy = proxy
        self.queue = queue
    }

    func start() {
        client.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.close() }
            if case .cancelled = st { self?.close() }
        }
        client.start(queue: queue)
        read()
        // Хто за 20 с не сказав, куди йому, — геть.
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in if self?.upstream == nil { self?.close() } }
    }

    private func read() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, err in
            guard let self, !self.closed else { return }
            if let data { self.buffer += data }
            if err != nil || (done && data == nil) { self.close(); return }
            self.process()
        }
    }

    private func process() {
        switch ProxyPlan.parse(buffer, greeted: greeted) {
        case .incomplete:
            read()
        case .socks5Greeting(let n):
            buffer.removeFirst(n)
            greeted = true
            send([0x05, 0x00]) { [weak self] in self?.buffer.isEmpty == false ? self?.process() : self?.read() }
        case .pac(let n):
            buffer.removeFirst(n)
            let body = proxy?.pacBody ?? ""
            client.send(content: Data(ProxyPlan.pacResponse(body)), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.close() })
        case .invalid(let kind):
            if let kind { send(ProxyPlan.reply(kind, ok: false)) { [weak self] in self?.close() } } else { close() }
        case .connect(let host, let port, let kind, let n):
            buffer.removeFirst(n)
            connect(host: host, port: port, kind: kind)
        }
    }

    private func connect(host: String, port: UInt16, kind: ProxyPlan.Request.Kind) {
        guard let proxy, let p = NWEndpoint.Port(rawValue: port) else { fail(kind); return }
        proxy.resolve(host) { [weak self] ip, source, direct in
            guard let self, !self.closed else { return }
            let params = NWParameters.tcp
            if let source {
                params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(source), port: .any)
            }
            let target: NWEndpoint.Host
            if let ip { target = NWEndpoint.Host(ip) } else if let direct { target = direct } else { self.fail(kind); return }
            let up = NWConnection(host: target, port: p, using: params)
            self.upstream = up
            var answered = false
            up.stateUpdateHandler = { [weak self] st in
                guard let self, !self.closed else { return }
                switch st {
                case .ready:
                    guard !answered else { return }
                    answered = true
                    self.send(ProxyPlan.reply(kind, ok: true)) { [weak self] in
                        guard let self else { return }
                        if !self.buffer.isEmpty {
                            let rest = Data(self.buffer)
                            self.buffer = []
                            up.send(content: rest, completion: .contentProcessed { _ in })
                        }
                        self.pump(from: self.client, to: up)
                        self.pump(from: up, to: self.client)
                    }
                case .waiting, .failed:
                    guard !answered else { self.close(); return }
                    answered = true
                    self.fail(kind)
                case .cancelled:
                    self.close()
                default: break
                }
            }
            up.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, !answered, !self.closed else { return }
                answered = true
                self.fail(kind)
            }
        }
    }

    private var halfClosed = 0

    private func pump(from: NWConnection, to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self, !self.closed else { return }
            if err != nil { self.close(); return }
            let finish = { [weak self] in
                guard let self, !self.closed else { return }
                // Напівзакриття: FIN далі; сесія закривається, коли закінчились обидва напрямки.
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    guard let self else { return }
                    self.halfClosed += 1
                    if self.halfClosed >= 2 { self.close() }
                })
            }
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { [weak self] e in
                    guard let self, !self.closed else { return }
                    if e != nil { self.close(); return }
                    if done { finish() } else { self.pump(from: from, to: to) }
                })
            } else if done {
                finish()
            } else {
                self.pump(from: from, to: to)
            }
        }
    }

    private func send(_ bytes: [UInt8], then: @escaping () -> Void) {
        client.send(content: Data(bytes), completion: .contentProcessed { [weak self] e in
            guard let self, !self.closed else { return }
            if e != nil { self.close() } else { then() }
        })
    }

    private func fail(_ kind: ProxyPlan.Request.Kind) {
        send(ProxyPlan.reply(kind, ok: false)) { [weak self] in self?.close() }
    }

    func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        upstream?.cancel()
        proxy?.finished(self)
    }
}
