import OSLog

/// Журнал для діагностики зависань (`log show --predicate 'subsystem == "com.foxfollow.stonevpnmanager"'`).
/// Лише етапи, тривалості й назви дій: жодних адрес, доменів, логінів чи аргументів команд.
enum Log {
    static let refresh = Logger(subsystem: "com.foxfollow.stonevpnmanager", category: "refresh")
    static let helper = Logger(subsystem: "com.foxfollow.stonevpnmanager", category: "helper")
    static let power = Logger(subsystem: "com.foxfollow.stonevpnmanager", category: "power")
}
