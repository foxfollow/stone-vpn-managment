import Testing
@testable import StoneVPNShared

@Suite struct PFSteerTests {
    @Test func normalizesNetworks() {
        #expect(PFSteer.normalizedNet("198.51.100.0/23") == "198.51.100.0/23")
        #expect(PFSteer.normalizedNet("198.51.101.7/23") == "198.51.100.0/23")
        #expect(PFSteer.normalizedNet("192.0.2.20/32") == "192.0.2.20/32")
        #expect(PFSteer.normalizedNet("198.51.100.0/24") == "198.51.100.0/24")
        #expect(PFSteer.normalizedNet("10.0.0.0/8") == "10.0.0.0/8")
    }

    @Test func rejectsWideOrMalformedNetworks() {
        #expect(PFSteer.normalizedNet("0.0.0.0/0") == nil)
        #expect(PFSteer.normalizedNet("10.0.0.0/7") == nil)
        #expect(PFSteer.normalizedNet("10.0.0.0/33") == nil)
        #expect(PFSteer.normalizedNet("10.0.0.0") == nil)
        #expect(PFSteer.normalizedNet("2001:db8::/64") == nil)
        #expect(PFSteer.normalizedNet("10.0.0.0/24; pass all") == nil)
        #expect(PFSteer.normalizedNet("evil/24") == nil)
        #expect(PFSteer.validNets([]) == nil)
        #expect(PFSteer.validNets(["10.1.0.0/16", "nope"]) == nil)
        #expect(PFSteer.validNets(Array(repeating: "10.1.0.0/16", count: PFSteer.maxNets + 1)) == nil)
        #expect(PFSteer.validNets(["10.1.2.3/16"]) == ["10.1.0.0/16"])
    }

    @Test func validatesInterfaces() {
        #expect(PFSteer.validIface("utun8"))
        #expect(PFSteer.validIface("ipsec0"))
        #expect(!PFSteer.validIface("en0"))
        #expect(!PFSteer.validIface("utun8 "))
        #expect(!PFSteer.validIface("utun8;"))
        #expect(!PFSteer.validIface("utun12345"))
    }

    @Test func buildsRules() {
        let r = PFSteer.rules(iface: "utun8", address: "192.0.2.4", nets: ["198.51.100.0/24", "203.0.113.20/32"])
        #expect(r == """
        nat on utun8 inet from ! 192.0.2.4 to { 198.51.100.0/24, 203.0.113.20/32 } -> 192.0.2.4
        pass out quick on ! utun8 route-to utun8 inet from any to { 198.51.100.0/24, 203.0.113.20/32 } keep state

        """)
        #expect(PFSteer.anchor("utun8") == "com.apple/250.StoneVPNManager.utun8")
    }

    @Test func detectsAppleAnchors() {
        let nat = """
        nat-anchor "com.apple/*" all
        rdr-anchor "com.apple/*" all
        """
        let rules = """
        scrub-anchor "com.apple/*" all fragment reassemble
        anchor "com.apple/*" all
        """
        #expect(PFSteer.mainRulesetLoadsAnchors(nat: nat, rules: rules))
        #expect(!PFSteer.mainRulesetLoadsAnchors(nat: "", rules: rules))
        #expect(!PFSteer.mainRulesetLoadsAnchors(nat: nat, rules: "scrub-anchor \"com.apple/*\" all"))
    }

    @Test func parsesEnableToken() {
        #expect(PFSteer.token(fromEnableOutput: "No ALTQ support in kernel\npf enabled\nToken : 13432942370283\n") == "13432942370283")
        #expect(PFSteer.token(fromEnableOutput: "pfctl: pf already enabled") == nil)
    }

    @Test func roundTripsStoreState() {
        let s = PFSteer.State(address: "192.0.2.4", nets: ["198.51.100.0/24"], token: "42")
        let back = PFSteer.states(["utun8": s.dict, "junk": "x"])
        #expect(back == ["utun8": s])
        #expect(PFSteer.states(nil).isEmpty)
    }
}
