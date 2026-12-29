import Foundation

/// Межі часу привілейованих дій. Helper не працює довше за `budget`, а застосунок чекає відповіді довше,
/// ніж helper узагалі може її готувати (`replyDeadline`), — тож таймаут на боці застосунку означає
/// «результат невідомий», а не «helper ще зробить це пізніше».
extension PrivOp {
    /// Лише читає: не стає в чергу мережевих змін, тож статус не чекає на чужий wg-quick.
    public var isReadOnly: Bool {
        switch self {
        case .ping, .wgRuntime, .wgConfigs, .readWGConf, .readLog, .accessInfo: true
        case .batch(let ops): ops.allSatisfy(\.isReadOnly)
        default: false
        }
    }

    /// Скільки helper-у дозволено виконувати дію (усі її команди разом).
    public var budget: TimeInterval {
        switch self {
        case .ping, .wgRuntime, .wgConfigs, .readWGConf, .readLog, .accessInfo, .accessSetPolicy, .accessClaim, .wgDelete: 5
        case .wgUp: 90                       // PostUp користувача, wireguard-go, networksetup на кожен сервіс
        case .wgDown: 60
        case .ovpnStart: 30
        case .ovpnStop: 20                   // SIGTERM → до 10 с → SIGKILL
        case .proxyPAC: 45                   // networksetup на кожен сервіс
        case .dnsSet, .orderServices: 20
        case .routeHostSet, .routeHostDelete, .routeNetAdd, .dnsPurge, .dnsFlush, .resolverSet, .resolverRemove,
             .dnsOverride, .dnsOverrideClear, .killPid: 10
        case .batch(let ops): min(120, ops.map(\.budget).reduce(0, +))
        }
    }

    /// Скільки мережева зміна чекає, поки helper закінчить попередню; далі — «зайнятий».
    public static let queueWait: TimeInterval = 20

    /// Скільки застосунок чекає відповіді по XPC. Запас — на зупинку команди, що вичерпала бюджет.
    public var replyDeadline: TimeInterval { isReadOnly ? 8 : budget + Self.queueWait + 10 }

    /// Назва дії без аргументів (у них шляхи, адреси, паролі) — для логу.
    public var kind: String {
        if case .batch(let ops) = self { return "batch(\(ops.map(\.kind).joined(separator: ",")))" }
        return Mirror(reflecting: self).children.first?.label ?? String(describing: self)
    }
}
