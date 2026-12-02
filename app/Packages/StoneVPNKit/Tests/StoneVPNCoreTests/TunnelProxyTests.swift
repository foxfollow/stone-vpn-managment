import Foundation
import Testing
@testable import StoneVPNCore

@Suite struct TunnelProxyPortTests {
    /// Порт під кінець діапазону не обертається через 0 (було: краш «Range requires lowerBound <= upperBound»).
    @Test func startsNearTopOfPortRange() throws {
        let p = TunnelProxy()
        defer { p.stop() }
        let port = try p.start(preferredPort: 65534)
        #expect(port >= 65534)
    }
}

@Suite struct ProxyPlanTests {
    let routes = [
        ProxyRoute(name: "A", source: "192.0.2.4", dns: ["192.0.2.53"], nets: ["198.51.100.0/23", "203.0.113.20/32"], domains: ["*.Example.com.", "corp.example.net"]),
        ProxyRoute(name: "B", source: "192.0.2.5", dns: [], nets: ["198.51.0.0/16"], domains: ["deep.corp.example.net"]),
    ]

    @Test func routesByDomainLongestMatch() {
        #expect(ProxyPlan.route(forHost: "git.example.com", in: routes)?.name == "A")
        #expect(ProxyPlan.route(forHost: "EXAMPLE.COM", in: routes)?.name == "A")
        #expect(ProxyPlan.route(forHost: "x.deep.corp.example.net", in: routes)?.name == "B")
        #expect(ProxyPlan.route(forHost: "corp.example.net", in: routes)?.name == "A")
        #expect(ProxyPlan.route(forHost: "notexample.com", in: routes) == nil)
        #expect(ProxyPlan.route(forHost: "example.org", in: routes) == nil)
    }

    @Test func dropsDomainsThatAreNotHostnames() {
        let r = ProxyRoute(name: "x", source: "192.0.2.4", dns: [], nets: [], domains: ["ok.example.com", "corp\"x", "a b", "", "-bad.example", "Good.Example.NET."])
        #expect(r.domains == ["ok.example.com", "good.example.net"])
    }

    @Test func routesByIPLongestPrefix() {
        #expect(ProxyPlan.route(forHost: "198.51.101.7", in: routes)?.name == "A")
        #expect(ProxyPlan.route(forHost: "198.51.7.1", in: routes)?.name == "B")
        #expect(ProxyPlan.route(forHost: "203.0.113.20", in: routes)?.name == "A")
        #expect(ProxyPlan.route(forHost: "203.0.113.21", in: routes) == nil)
    }

    @Test func pacListsDomainsAndNets() {
        let pac = ProxyPlan.pac(routes: routes, port: 47080)
        #expect(pac.contains("SOCKS5 127.0.0.1:47080; SOCKS 127.0.0.1:47080; DIRECT"))
        #expect(pac.contains("\"example.com\""))
        #expect(pac.contains("[\"198.51.100.0\", \"255.255.254.0\"]"))
        #expect(pac.contains("[\"203.0.113.20\", \"255.255.255.255\"]"))
        #expect(ProxyPlan.version(routes) == ProxyPlan.version(routes.reversed()))
        #expect(ProxyPlan.pacURL(port: 47080, routes: routes).hasPrefix("http://127.0.0.1:47080/stonevpn.pac?v="))
    }

    @Test func parsesSocks5() {
        #expect(ProxyPlan.parse([0x05], greeted: false) == .incomplete)
        #expect(ProxyPlan.parse([0x05, 0x02, 0x00, 0x02], greeted: false) == .socks5Greeting(consumed: 4))
        #expect(ProxyPlan.parse([0x05, 0x01, 0x02], greeted: false) == .invalid(.socks5))   // без «no auth»
        let name = Array("git.example.com".utf8)
        let req: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(name.count)] + name + [0x01, 0xBB, 0xAA]
        #expect(ProxyPlan.parse(req, greeted: true) == .connect(host: "git.example.com", port: 443, kind: .socks5, consumed: req.count - 1))
        #expect(ProxyPlan.parse(Array(req.prefix(8)), greeted: true) == .incomplete)
        #expect(ProxyPlan.parse([0x05, 0x01, 0x00, 0x01, 198, 51, 100, 7, 0x00, 0x16], greeted: true)
                == .connect(host: "198.51.100.7", port: 22, kind: .socks5, consumed: 10))
        #expect(ProxyPlan.parse([0x05, 0x02, 0x00, 0x01, 1, 2, 3, 4, 0, 80], greeted: true) == .invalid(.socks5))  // BIND
    }

    @Test func parsesSocks4a() {
        #expect(ProxyPlan.parse([0x04, 0x01, 0x00, 0x50, 198, 51, 100, 7, 0x75, 0x00], greeted: false)
                == .connect(host: "198.51.100.7", port: 80, kind: .socks4, consumed: 10))
        let r: [UInt8] = [0x04, 0x01, 0x01, 0xBB, 0, 0, 0, 1, 0x00] + Array("git.example.com".utf8) + [0x00]
        #expect(ProxyPlan.parse(r, greeted: false) == .connect(host: "git.example.com", port: 443, kind: .socks4, consumed: r.count))
    }

    @Test func parsesHTTP() {
        let c = Array("CONNECT git.example.com:443 HTTP/1.1\r\nHost: git.example.com:443\r\n\r\nXX".utf8)
        #expect(ProxyPlan.parse(c, greeted: false) == .connect(host: "git.example.com", port: 443, kind: .http, consumed: c.count - 2))
        #expect(ProxyPlan.parse(Array("CONNECT git.example.com:443 HTTP/1.1\r\n".utf8), greeted: false) == .incomplete)
        let pac = Array("GET /stonevpn.pac?v=1 HTTP/1.1\r\nHost: 127.0.0.1:47080\r\n\r\n".utf8)
        #expect(ProxyPlan.parse(pac, greeted: false) == .pac(consumed: pac.count))
        // DNS rebinding (чужий Host) і сторінка браузера (Origin / Sec-Fetch-*) PAC не отримують.
        #expect(ProxyPlan.parse(Array("GET /stonevpn.pac HTTP/1.1\r\nHost: attacker.example:47080\r\n\r\n".utf8), greeted: false) == .invalid(.http))
        #expect(ProxyPlan.parse(Array("GET /stonevpn.pac HTTP/1.1\r\n\r\n".utf8), greeted: false) == .invalid(.http))
        #expect(ProxyPlan.parse(Array("GET /stonevpn.pac HTTP/1.1\r\nHost: 127.0.0.1:47080\r\nSec-Fetch-Site: cross-site\r\n\r\n".utf8), greeted: false) == .invalid(.http))
        #expect(ProxyPlan.parse(Array("GET /stonevpn.pac HTTP/1.1\r\nHost: localhost:47080\r\nOrigin: https://example.com\r\n\r\n".utf8), greeted: false) == .invalid(.http))
        #expect(ProxyPlan.pacResponse("x").count > 0 && String(decoding: ProxyPlan.pacResponse("x"), as: UTF8.self).contains("nosniff"))
        #expect(ProxyPlan.parse(Array("GET http://example.com/ HTTP/1.1\r\n\r\n".utf8), greeted: false) == .invalid(.http))
    }

    @Test func dnsRoundTrip() throws {
        let q = try #require(ProxyPlan.dnsQuery("git.example.com", id: 0x1234))
        #expect(q.prefix(2) == [0x12, 0x34])
        // Відповідь: питання + CNAME (стиснене ім'я) + A.
        var r = q
        r[2] = 0x81; r[3] = 0x80
        r[7] = 2                                   // ANCOUNT = 2
        let cname: [UInt8] = [0xC0, 0x0C, 0, 5, 0, 1, 0, 0, 0, 60, 0, 6, 3, 0x77, 0x77, 0x77, 0xC0, 0x10]
        let a: [UInt8] = [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 198, 51, 100, 20]
        r += cname + a
        #expect(ProxyPlan.dnsAnswers(r, id: 0x1234) == ["198.51.100.20"])
        #expect(ProxyPlan.dnsAnswers(r, id: 0x9999) == nil)
        #expect(ProxyPlan.dnsQuery("bad..name", id: 1) == nil)
    }
}

/// Живий тест на справжньому тунелі — лише коли задано STONEVPN_PROXY_LIVE
/// ("<адреса тунелю>|<DNS>|<мережа>,<мережа>|<домен>|<https URL>"). Реальні дані — лише в змінній середовища.
@Suite struct TunnelProxyLiveTests {
    @Test func connectsThroughTunnelAddress() async throws {
        guard let spec = ProcessInfo.processInfo.environment["STONEVPN_PROXY_LIVE"] else { return }
        let f = spec.split(separator: "|").map(String.init)
        try #require(f.count == 5)
        let proxy = TunnelProxy()
        let port = try proxy.start(preferredPort: 47180)
        defer { proxy.stop() }
        proxy.update(routes: [ProxyRoute(name: "live", source: f[0], dns: [f[1]], nets: f[2].split(separator: ",").map(String.init), domains: [f[3]])])

        func curl(_ args: [String]) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            p.arguments = ["-k", "-sS", "-m", "10", "-o", "/dev/null", "-w", "%{http_code}"] + args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let socks = curl(["--socks5-hostname", "127.0.0.1:\(port)", f[4]])
        // PAC з чужим Host (DNS rebinding) — відмова.
        let rebind = curl(["-H", "Host: attacker.example", "http://127.0.0.1:\(port)/stonevpn.pac"])
        let http = curl(["--proxy", "http://127.0.0.1:\(port)", f[4]])
        let pac = curl(["http://127.0.0.1:\(port)/stonevpn.pac"])
        print("live proxy: socks5h=\(socks) connect=\(http) pac=\(pac) rebind=\(rebind)")
        #expect(rebind != "200")
        #expect(socks != "000")
        #expect(http != "000")
        #expect(pac == "200")
    }
}

import StoneVPNShared

@Suite struct ProxyPACTests {
    @Test func acceptsOnlyOurLocalPAC() {
        #expect(ProxyPAC.validURL("http://127.0.0.1:47080/stonevpn.pac?v=1a2b3c"))
        #expect(ProxyPAC.validURL("http://127.0.0.1:47080/stonevpn.pac"))
        #expect(!ProxyPAC.validURL("http://127.0.0.1:47080/other.pac"))
        #expect(!ProxyPAC.validURL("http://192.0.2.1:47080/stonevpn.pac"))
        #expect(!ProxyPAC.validURL("https://127.0.0.1:47080/stonevpn.pac"))
        #expect(!ProxyPAC.validURL("http://127.0.0.1:47080/stonevpn.pac?v=x;rm"))
        #expect(ProxyPAC.isOurs("http://127.0.0.1:47081/stonevpn.pac?v=1"))
        #expect(!ProxyPAC.isOurs("http://proxy.example.com/wpad.dat"))
        #expect(!ProxyPAC.isOurs(nil))
    }

    @Test func detectsForeignProxyAndStripsOurs() {
        #expect(!ProxyPAC.isForeign(nil))
        #expect(!ProxyPAC.isForeign(["FTPPassive": 1]))
        #expect(ProxyPAC.isForeign(["HTTPEnable": 1, "HTTPProxy": "proxy.example.com", "HTTPPort": 3128]))
        #expect(ProxyPAC.isForeign(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://proxy.example.com/wpad.dat"]))
        #expect(!ProxyPAC.isForeign(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://127.0.0.1:47080/stonevpn.pac?v=1"]))
        let s = ProxyPAC.strippingOurs(["FTPPassive": 1, "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://127.0.0.1:47080/stonevpn.pac"])
        #expect(s["ProxyAutoConfigURLString"] == nil && (s["ProxyAutoConfigEnable"] as? Int) == 0 && (s["FTPPassive"] as? Int) == 1)
        let keep = ProxyPAC.strippingOurs(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://proxy.example.com/wpad.dat"])
        #expect(keep["ProxyAutoConfigURLString"] as? String == "http://proxy.example.com/wpad.dat")
    }

    @Test func parsesNetworksetupAutoProxy() {
        let off = ProxyPAC.parseGetAutoProxy("URL: (null)\nEnabled: No\n")
        #expect(off.url == nil && !off.enabled)
        let on = ProxyPAC.parseGetAutoProxy("URL: http://proxy.example.com/wpad.dat\nEnabled: Yes\n")
        #expect(on.url == "http://proxy.example.com/wpad.dat" && on.enabled)
    }
}
