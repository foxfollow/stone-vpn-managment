import Foundation

/// Маршрути NE-тунелю, які стер інший VPN.
///
/// Cisco Secure Client стежить за таблицею маршрутизації і «виправляє» її: маршрут іншого тунелю
/// в мережу, яку Cisco вважає своєю (split-include), він видаляє — у лозі vpnagentd
/// `Routing table - fixed - deleted route … 10.x.0.0 255.255.254.0 … utunN`. NetworkExtension
/// (Defguard) свої маршрути назад не ставить: сесія Connected, але трафік і її DNS ідуть повз
/// тунель. Після відключення Cisco маршрутів теж немає, доки сесію не перепідключити.
extension Parse {
    /// `scutil --nc status <uuid>`: IPv4 AdditionalRoutes / IncludedRoutes → "a.b.c.d/plen".
    /// Host-маршрут на власну адресу тунелю (Gateway == Destination, /32) і default не беруться.
    public static func ncStatusRoutes(_ s: String) -> [String] {
        var out: [String] = []
        var inIPv4 = false, inRoutes = false, depth = 0
        var dest: String?, mask: String?, gw: String?
        func flush() {
            defer { dest = nil; mask = nil; gw = nil }
            guard let d = dest, let m = mask, let plen = maskPrefix(m), plen > 0 else { return }
            if plen == 32, gw == d { return }
            out.append("\(d)/\(plen)")
        }
        for l in s.split(separator: "\n") {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("IPv4 : <dictionary>") { inIPv4 = true; depth = 0; continue }
            if inIPv4 {
                if t.hasSuffix("{") { depth += 1 }
                if t.hasPrefix("AdditionalRoutes :") || t.hasPrefix("IncludedRoutes :") { inRoutes = true; continue }
                if t == "}" {
                    if inRoutes, dest != nil { flush() }
                    if depth == 0 { inIPv4 = false; inRoutes = false; continue }
                    depth -= 1
                    if depth == 0 { inRoutes = false }
                    continue
                }
                guard inRoutes else { continue }
                let kv = t.components(separatedBy: " : ")
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "DestinationAddress": dest = kv[1]
                case "SubnetMask": mask = kv[1]
                case "GatewayAddress": gw = kv[1]
                default: break
                }
            }
        }
        return out
    }

    static func maskPrefix(_ m: String) -> Int? {
        guard let v = ipv4(m) else { return nil }
        let n = v.nonzeroBitCount
        // Неперервна маска: n одиниць зліва.
        return n == 0 || v == ~UInt32(0) << UInt32(32 - n) ? n : nil
    }

    /// Оголошені маршрути, яких у таблиці ядра немає через `iface` (scoped-записи не рахуються).
    public static func missingRoutes(_ declared: [String], iface: String, rows: [RouteRow]) -> [String] {
        let have = Set(rows.filter { $0.iface == iface && !$0.flags.contains("I") }
            .compactMap { network($0.dest) }.map { "\($0.0)/\($0.1)" })
        return declared.filter { d in
            guard let (n, p) = network(d) else { return false }
            let mask: UInt32 = p == 0 ? 0 : ~UInt32(0) << UInt32(32 - p)
            return !have.contains("\(n & mask)/\(p)")
        }
    }

    /// Лог vpnagentd: які мережі Cisco стер і з якого інтерфейсу.
    public static func ciscoDeletedRoutes(_ log: String) -> [(net: String, iface: String)] {
        var out: [(String, String)] = []
        let re = #"deleted route.*?Metric\s+(\d+\.\d+\.\d+\.\d+)\s+(\d+\.\d+\.\d+\.\d+)\s+\S+\s+\S+\s+(\S+)"#
        for l in log.split(separator: "\n") {
            let line = String(l)
            guard let r = line.range(of: re, options: .regularExpression) else { continue }
            let m = String(line[r])
            let parts = m.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let i = parts.firstIndex(of: "Metric"), parts.count > i + 5,
                  let plen = maskPrefix(parts[i + 2]) else { continue }
            out.append(("\(parts[i + 1])/\(plen)", parts[i + 5]))
        }
        return out
    }
}
