import Foundation
import OrbitConnectAgentProtocol
import XCTest

final class AgentPolicyTests: XCTestCase {
    func testRestartDiscardsLeaseEvenDuringRapidRestart() throws {
        for enabled in [true, false] {
            let saved = OrbitConnectAgentPolicy(enabled: enabled, expectedAddress: "203.0.113.1",
                observedAddress: "203.0.113.1", trustedUntil: Date().addingTimeInterval(30))
            let restored = OrbitConnectAgentPolicy.startup { try JSONEncoder().encode(saved) }
            XCTAssertEqual(restored.enforcement(), enabled ? .blocked : .disabled)
            XCTAssertNil(restored.trustedUntil)
        }
    }

    func testUnreadablePreferencesFailClosedExceptFirstInstall() {
        XCTAssertEqual(OrbitConnectAgentPolicy.startup { Data() }.enforcement(), .blocked)
        XCTAssertEqual(OrbitConnectAgentPolicy.startup { throw CocoaError(.fileReadNoPermission) }.enforcement(), .blocked)
        XCTAssertEqual(OrbitConnectAgentPolicy.startup { throw CocoaError(.fileReadNoSuchFile) }.enforcement(), .disabled)
    }

    func testBootClosesEvenProbeAndVPNExceptions() throws {
        let server = try XCTUnwrap(TunnelServer(address: "192.0.2.1", port: 443, transport: .tcp))
        let live = OrbitConnectAgentPolicy(enabled: true, exceptions: [server], allowProbe: true)
        let saved = try JSONEncoder().encode(live)
        let restored = OrbitConnectAgentPolicy.startup { saved }
        for policy in [restored, OrbitConnectAgentPolicy.startup { Data() }] {
            let plan = FilterPlan(policy, current: nil)
            XCTAssertEqual(plan.enforcement, .blocked)
            XCTAssertFalse(plan.rules.contains("1.1.1.1"))
            XCTAssertFalse(plan.rules.contains(server.address))
            XCTAssertTrue(plan.rules.contains("block drop out quick inet all"))
            XCTAssertTrue(plan.rules.contains("block drop out quick inet6 all"))
        }
        XCTAssertFalse(FilterPlan(live, current: nil).rules.contains("1.1.1.1"))
        let tunnel = try XCTUnwrap(RouteIdentity(name: "utun3", index: 4, source: "192.0.2.3"))
        let probing = FilterPlan(live, current: tunnel)
        XCTAssertTrue(probing.rules.contains("on utun3 inet proto tcp from 192.0.2.3 to 1.1.1.1 port 443"))
        XCTAssertEqual(FilterPlan(live, current: nil, now: Date().addingTimeInterval(16)),
                       FilterPlan(restored, current: nil))
    }

    func testDisabledPolicyDoesNotBlock() {
        XCTAssertEqual(
            OrbitConnectAgentPolicy(enabled: false).enforcement(),
            .disabled
        )
    }

    func testFreshMatchingAddressIsTrusted() {
        let now = Date()
        let policy = OrbitConnectAgentPolicy(
            enabled: true,
            expectedAddress: "203.0.113.10",
            observedAddress: " 203.0.113.10 ",
            trustedUntil: now.addingTimeInterval(7),
            route: RouteIdentity(name: "utun3", index: 4, source: "192.0.2.3")
        )

        XCTAssertEqual(policy.enforcement(at: now), .trusted)
    }

    func testDifferentAddressIsBlocked() {
        let now = Date()
        let policy = OrbitConnectAgentPolicy(
            enabled: true,
            expectedAddress: "203.0.113.10",
            observedAddress: "198.51.100.20",
            trustedUntil: now.addingTimeInterval(12)
        )

        XCTAssertEqual(policy.enforcement(at: now), .blocked)
    }

    func testExpiredLeaseIsBlocked() {
        let now = Date()
        let policy = OrbitConnectAgentPolicy(
            enabled: true,
            expectedAddress: "203.0.113.10",
            observedAddress: "203.0.113.10",
            trustedUntil: now.addingTimeInterval(-1)
        )

        XCTAssertEqual(policy.enforcement(at: now), .blocked)
    }
}
