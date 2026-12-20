import Foundation
import OrbitConnectAgentProtocol
import OrbitConnectPolicy
@testable import OrbitStatus
import XCTest

final class RoutingTests: XCTestCase {
    func testOrbitRulesAreIndependentAndRespectCombinedLimit() throws {
        var local = RoutingGroups()
        local.direct[0].text = "192.0.2.1"
        var remote = RoutingGroups()
        remote.direct[0].text = "192.0.2.1\n192.0.2.2"
        remote.blocked[0].text = "192.0.2.1"
        let merged = try local.compile(including: remote)
        XCTAssertEqual(merged.map(\.action), [.blocked, .direct, .direct])
        XCTAssertEqual(try local.compile(including: nil), [try XCTUnwrap(RoutingRule("192.0.2.1", action: .direct))])
        remote.direct[0].text = "192.0.0.0/16"
        XCTAssertThrowsError(try local.compile(including: remote))
        remote.direct[0].text = ""
        remote.blocked[0].text = (1...RoutingRule.limit).map { "198.51.100.\($0)" }.joined(separator: "\n")
        XCTAssertThrowsError(try local.compile(including: remote))
    }

    @MainActor
    func testSyncRequiresConsentAndIsScopedToCurrentPairing() throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EgressControlStore(defaults: defaults)
        let control = EgressControlCoordinator(store: store, routingDefaults: defaults)
        control.loadDevelopmentDemo()
        var local = RoutingGroups()
        local.blocked[0].text = "198.51.100.1"
        try control.saveGroups(local)
        let wire = #"{"device":"Test","using_orbit":true,"mac_changed":false,"chain":[],"routing":{"direct":[{"name":"Example","entries":["192.0.2.1"]}],"blocked":[{"name":"Blocked","entries":["203.0.113.1"]}],"skipped":2}}"#
        let status = try JSONDecoder().decode(ClientStatus.self, from: Data(wire.utf8))
        let rules = try XCTUnwrap(status.routing)
        let empty = OrbitRules(direct: [], blocked: [], skipped: 0)
        control.bindRules(to: "first")
        control.offerRules(rules)
        XCTAssertNil(control.accepted)
        control.acceptRules(empty)
        XCTAssertNil(control.accepted)
        control.acceptRules(rules)
        XCTAssertEqual(control.accepted, rules)
        XCTAssertEqual(control.groups, local)
        control.offerRules(nil)
        XCTAssertEqual(control.accepted, rules)
        control.resetNetwork()
        XCTAssertTrue(control.directPaused)
        let restarted = EgressControlCoordinator(store: store, routingDefaults: defaults)
        restarted.bindRules(to: "first")
        XCTAssertTrue(restarted.directPaused)
        XCTAssertEqual(restarted.accepted, rules)
        restarted.offerRules(empty)
        XCTAssertEqual(restarted.accepted, rules)
        restarted.acceptRules(empty)
        XCTAssertEqual(restarted.accepted, empty)
        restarted.bindRules(to: "second")
        XCTAssertNil(restarted.accepted)
        restarted.offerRules(rules)
        restarted.acceptRules(rules)
        restarted.bindRules(to: nil)
        restarted.bindRules(to: "second")
        XCTAssertNil(restarted.imported)
        XCTAssertEqual(restarted.groups, local)
        let invalid = OrbitRules(direct: [.init(name: "Bad", entries: ["192.0.2.1\n192.0.2.2"])], blocked: [], skipped: 0)
        XCTAssertThrowsError(try invalid.validatedGroups())
    }

    func testInvalidTextAndForgedWireDataFailClosed() throws {
        for line in ["", "any", "example.org", "10.0.0.1/24", "10.1.0.0/16", "10.0.0.1:0",
                     "udp 10.1.1.1:53", "tcp 1.1.1.1:443", "127.0.0.1", "10.0.0.1\npass all"] {
            XCTAssertNil(RoutingRule(line, action: .direct), line)
        }
        let malicious = #"{"action":"direct","address":"10.1.1.1\npass all","prefix":32}"#
        let rule = try JSONDecoder().decode(RoutingRule.self, from: Data(malicious.utf8))
        let plan = FilterPlan(OrbitConnectAgentPolicy(enabled: true, routing: [rule]), current: nil)
        XCTAssertTrue(plan.routing.isEmpty)
        XCTAssertFalse(plan.rules.contains("pass all"))
    }

    func testPriorityLeaseAndAgentAcknowledgement() throws {
        let direct = try XCTUnwrap(RoutingRule("192.0.2.0/24", action: .direct))
        let deny = try XCTUnwrap(RoutingRule("TCP 192.0.2.9:443", action: .blocked))
        let udp = try XCTUnwrap(RoutingRule("udp 198.51.100.1:8443", action: .direct))
        let rules = [direct, deny, udp]
        var policy = OrbitConnectAgentPolicy(enabled: true, routing: rules)
        let blocked = FilterPlan(policy, current: nil)
        XCTAssertFalse(OrbitConnectAgentStatus(enforcement: .blocked).confirms(policy))
        XCTAssertTrue(OrbitConnectAgentStatus(enforcement: .blocked, appliedRouting: rules).confirms(policy))
        XCTAssertTrue(FilterPlan(policy, current: nil, now: Date().addingTimeInterval(17)).routing.isEmpty)
        XCTAssertTrue(FilterPlan(.startup { try JSONEncoder().encode(policy) }, current: nil).routing.isEmpty)
        let path = try XCTUnwrap(RouteIdentity(name: "utun3", index: 4, source: "192.0.2.1"))
        policy.route = path
        policy.expectedAddress = "203.0.113.1"
        policy.observedAddress = policy.expectedAddress
        policy.trustedUntil = Date().addingTimeInterval(6)
        let trusted = FilterPlan(policy, current: path)
        XCTAssertEqual(trusted.enforcement, .trusted)
        for plan in [blocked, trusted] {
            let text = plan.rules
            let denyIndex = try XCTUnwrap(text.range(of: "block drop out quick inet proto tcp to 192.0.2.9 port 443"))
            let passIndex = try XCTUnwrap(text.range(of: "pass out quick inet proto { tcp udp } to 192.0.2.0/24"))
            XCTAssertLessThan(denyIndex.lowerBound, passIndex.lowerBound)
            if let grant = text.range(of: "pass out quick on utun3") {
                XCTAssertLessThan(denyIndex.lowerBound, grant.lowerBound)
            }
            let pf = Process()
            pf.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            pf.arguments = ["-n", "-f", "-"]
            let pipe = Pipe()
            pf.standardInput = pipe
            try pf.run()
            pipe.fileHandleForWriting.write(Data(text.utf8))
            try pipe.fileHandleForWriting.close()
            pf.waitUntilExit()
            XCTAssertEqual(pf.terminationStatus, 0)
        }
    }

    @MainActor
    func testSaveRestoreAndNetworkChange() throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EgressControlStore(defaults: defaults)
        let control = EgressControlCoordinator(store: store, routingDefaults: defaults)
        control.loadDevelopmentDemo()
        var groups = RoutingGroups()
        groups.direct[0].text = "tcp 192.0.2.1:443"
        groups.blocked[0].text = "198.51.100.0/24"
        groups.blocked.append(RoutingGroup(name: "Optional", enabled: false, text: "203.0.113.8"))
        try control.saveGroups(groups)
        XCTAssertEqual(try control.groups.compile().map(\.action), [.blocked, .direct])
        var invalid = groups
        invalid.direct[0].text = "bad input"
        XCTAssertThrowsError(try control.saveGroups(invalid))
        XCTAssertEqual(control.groups, groups)
        control.resetNetwork(clearExceptions: false)
        XCTAssertEqual(control.groups, groups)
        control.resetNetwork()
        XCTAssertFalse(control.groups.direct[0].enabled)
        let restored = EgressControlCoordinator(store: store, routingDefaults: defaults)
        XCTAssertEqual(restored.groups, control.groups)
        XCTAssertEqual(try restored.groups.compile().map(\.action), [.blocked])
    }

    func testGroupsRejectBadNamesAndOverflow() throws {
        var groups = RoutingGroups()
        groups.direct.append(groups.direct[0])
        XCTAssertThrowsError(try groups.compile())
        groups.direct = []
        groups.blocked[0].text = (1...129).map { "192.0.2.2:\($0)" }.joined(separator: "\n")
        XCTAssertThrowsError(try groups.compile())
        groups.blocked[0].text = "192.0.2.2:443\n192.0.2.2:443"
        XCTAssertEqual(try groups.compile().count, 1)
    }
}
