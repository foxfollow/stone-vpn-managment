import XCTest
@testable import StoneVPNCore

/// Синтетичний вивід (документаційні/приватні адреси), форма — як на реальній машині.
final class NERoutesTests: XCTestCase {
    let status = """
    Connected
    Extended Status <dictionary> {
      DNSServers : <array> {
        0 : 10.20.0.53
      }
      IPv4 : <dictionary> {
        AdditionalRoutes : <array> {
          0 : <dictionary> {
            DestinationAddress : 10.20.2.4
            GatewayAddress : 10.20.2.4
            SubnetMask : 255.255.255.255
          }
          1 : <dictionary> {
            DestinationAddress : 10.20.0.0
            SubnetMask : 255.255.254.0
          }
          2 : <dictionary> {
            DestinationAddress : 10.20.4.0
            SubnetMask : 255.255.255.0
          }
        }
        Addresses : <array> {
          0 : 10.20.2.4
        }
        InterfaceName : utun8
        Router : 10.20.2.4
      }
      IsPrimaryInterface : 0
    }
    """

    func testDeclared() {
        XCTAssertEqual(Parse.ncStatusRoutes(status), ["10.20.0.0/23", "10.20.4.0/24"])
        XCTAssertEqual(Parse.ncStatus(status).iface, "utun8")
        XCTAssertEqual(Parse.ncStatusRoutes("Connected\n"), [])
    }

    func testMissing() {
        let ok = [RouteRow(dest: "10.20/23", gateway: "link#32", flags: "UCS", iface: "utun8"),
                  RouteRow(dest: "10.20.4/24", gateway: "link#32", flags: "UCS", iface: "utun8")]
        XCTAssertEqual(Parse.missingRoutes(["10.20.0.0/23", "10.20.4.0/24"], iface: "utun8", rows: ok), [])
        // Cisco стер обидва; лишився лише клонований scoped-хост.
        let wiped = [RouteRow(dest: "default", gateway: "192.0.2.1", flags: "UGScg", iface: "en0"),
                     RouteRow(dest: "10.20.0.53", gateway: "link#32", flags: "UHWIig", iface: "utun8")]
        XCTAssertEqual(Parse.missingRoutes(["10.20.0.0/23", "10.20.4.0/24"], iface: "utun8", rows: wiped),
                       ["10.20.0.0/23", "10.20.4.0/24"])
        // Та сама мережа, але через інший utun — для цього тунелю її теж немає.
        let other = [RouteRow(dest: "10.20/23", gateway: "link#29", flags: "UCS", iface: "utun4")]
        XCTAssertEqual(Parse.missingRoutes(["10.20.0.0/23"], iface: "utun8", rows: other), ["10.20.0.0/23"])
    }

    func testCiscoLog() {
        let log = """
        2026-01-01 12:03:52.750 Df vpnagentd[1:2] [com.cisco.secureclient.vpn:csc_vpnagent] A routing table change notification has been received.
        2026-01-01 12:03:52.756 Df vpnagentd[1:2] [com.cisco.secureclient.vpn:csc_vpnagent] Routing table - fixed - deleted route     Destination          Netmask          Gateway           IfAddr        IfName IfIndex LL  Metric      10.20.0.0    255.255.254.0          0.0.0.0       10.20.2.4      utun8      32  Y       0
        2026-01-01 12:03:52.756 Df vpnagentd[1:2] [com.cisco.secureclient.vpn:csc_vpnagent] Routing table - fixed - deleted route     Destination          Netmask          Gateway           IfAddr        IfName IfIndex LL  Metric      10.20.4.0    255.255.255.0          0.0.0.0       10.20.2.4      utun8      32  Y       0
        """
        let d = Parse.ciscoDeletedRoutes(log)
        XCTAssertEqual(d.map(\.net), ["10.20.0.0/23", "10.20.4.0/24"])
        XCTAssertEqual(d.map(\.iface), ["utun8", "utun8"])
    }

    func testMask() {
        XCTAssertEqual(Parse.maskPrefix("255.255.254.0"), 23)
        XCTAssertEqual(Parse.maskPrefix("255.255.255.255"), 32)
        XCTAssertNil(Parse.maskPrefix("255.0.255.0"))
    }
}
