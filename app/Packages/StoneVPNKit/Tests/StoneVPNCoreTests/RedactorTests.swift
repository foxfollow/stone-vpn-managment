import XCTest
@testable import StoneVPNCore

final class RedactorTests: XCTestCase {
    func testIPv4Private() {
        let r = Redactor()
        XCTAssertEqual(r.mask("utun4 · 10.20.30.40 · 01:02:03"), "utun4 · 10.10.0.2 · 01:02:03")
        XCTAssertEqual(r.mask("via 192.168.7.1"), "via 10.10.0.3")
        // Той самий реальний адрес — та сама підміна.
        XCTAssertEqual(r.mask("10.20.30.40"), "10.10.0.2")
    }

    func testIPv4PublicGoesToDocRanges() {
        let r = Redactor()
        XCTAssertEqual(r.mask("11.22.33.44 11.22.33.45 11.22.33.46"), "192.0.2.10 198.51.100.10 203.0.113.10")
    }

    func testKeptAddresses() {
        let r = Redactor()
        for s in ["1.1.1.1 8.8.8.8", "127.0.0.1:47080", "0/1 → utun3", "128.0/1", "192.0.2.5", "224.0.0.251", "::1", "1.1.0"] {
            XCTAssertEqual(r.mask(s), s)
        }
    }

    func testNetworks() {
        let r = Redactor()
        XCTAssertEqual(r.mask("10.20.0.0/16, 172.16.5/24, 10/8"), "10.64.0.0/16, 10.65.0.0/24, 10.66.0.0/8")
        XCTAssertEqual(r.mask("11.22.33.0/24"), "192.0.2.0/24")
    }

    func testIPv6AndMAC() {
        let r = Redactor()
        XCTAssertEqual(r.mask("fe80::1c2b:3aff:fe4d:5e6f%utun3"), "fe80::1%utun3")
        XCTAssertEqual(r.mask("2a01:4f8:c0c:1234::1/64"), "2001:db8::2/64")
        XCTAssertEqual(r.mask("router 3c:22:fb:01:02:0a"), "router 00:00:5e:00:53:00")
        XCTAssertEqual(r.mask("elapsed 12:34:56"), "elapsed 12:34:56")
    }

    func testDomains() {
        let r = Redactor()
        XCTAssertEqual(r.mask("vpn.acme.com:8443"), "vpn.example.com:8443")
        XCTAssertEqual(r.mask("corp.acme.com → 10.8.0.1"), "corp.example.com → 10.10.0.2")
        XCTAssertEqual(r.mask("gw-kyiv-07.globex.com.ua"), "host-a.example.net")
        XCTAssertEqual(r.mask("https://vpn.acme.com/sso"), "https://vpn.example.com/sso")
        XCTAssertEqual(r.mask("printer.office.lan"), "printer.office.lan".replacingOccurrences(of: "printer", with: "host-b"))
        XCTAssertEqual(r.mask("Vpn.ACME.com"), "vpn.example.com")
    }

    func testNotDomains() {
        let r = Redactor()
        for s in ["config.env", "Defguard.app", "stonevpn.pac", "main-vpn-manager.sh", "com.cisco.anyconnect",
                  "e.g. Wi-Fi", "captive.apple.com", "vpn-a.example.com", "/tmp/openvpn-x.log", "v1.1.0"] {
            XCTAssertEqual(r.mask(s), s, s)
        }
    }

    func testEmailAndHome() {
        let r = Redactor()
        XCTAssertEqual(r.mask("john.smith@acme.com"), "user@example.com")
        XCTAssertEqual(r.mask("/Users/jsmith/Library/x.ovpn"), "/Users/me/Library/x.ovpn")
    }
}
