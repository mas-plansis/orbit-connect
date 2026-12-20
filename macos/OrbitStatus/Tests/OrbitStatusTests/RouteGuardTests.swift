import ServiceManagement
import Foundation
import OrbitConnectAgentProtocol
import OrbitConnectPolicy
import XCTest
@testable import OrbitStatus

final class RouteGuardTests: XCTestCase {
    let tunnel = RouteIdentity(name: "utun7", index: 10, source: "192.0.2.8")!
    let direct = RouteIdentity(name: "en0", index: 2, source: "192.0.2.3", networkID: "one")!
    let address = "203.0.113.42"

    func testRestartProtectionFollowsActualLoginPermission() {
        XCTAssertTrue(AutostartManager.protectsRestart(controlEnabled: true, status: .enabled))
        XCTAssertFalse(AutostartManager.protectsRestart(controlEnabled: false, status: .enabled))
        XCTAssertFalse(AutostartManager.protectsRestart(controlEnabled: true, status: .requiresApproval))
        XCTAssertFalse(AutostartManager.protectsRestart(controlEnabled: true, status: .notRegistered))
        XCTAssertFalse(AutostartManager.protectsRestart(controlEnabled: true, status: .notFound))
    }

    func grant() -> OrbitConnectAgentPolicy {
        OrbitConnectAgentPolicy(enabled: true, expectedAddress: address, observedAddress: address,
            trustedUntil: Date().addingTimeInterval(7), route: tunnel)
    }

    @MainActor
    func testOutsideApplicationsCannotPersistEnableOrInstallAgent() throws {
        let suite = "io.orbit.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EgressControlStore(defaults: defaults)
        try store.saveConfiguration(EgressControlConfiguration(isEnabled: false, expectedFinalAddresses: [address]))
        let controller = EgressControlSystemController()
        XCTAssertFalse(controller.hasClientLocation)
        XCTAssertFalse(controller.isInstalled)
        guard !OrbitRuntime.isDemo else { return }
        let control = EgressControlCoordinator(store: store, systemController: controller)
        control.setEnabled(true)
        XCTAssertFalse(control.isEnabled)
        XCTAssertFalse(store.loadConfiguration().isEnabled)
        XCTAssertEqual(control.statusDetail, EgressControlSystemController.locationMessage)
        control.retrySystemAgent()
        XCTAssertEqual(control.filterState, .failed(EgressControlSystemController.locationMessage))
    }

    @MainActor
    func testPanelDiscoveryRequiresAnExactPrivateGatewayException() throws {
        let saved = "http://10.50.0.254:3000"
        for gateway in ["10.0.5.254", "172.31.0.2", "192.168.80.15"] {
            let target = try XCTUnwrap(OrbitAPIClient.suggestedPanel(saved, gateway: gateway))
            XCTAssertEqual(target.address, gateway)
            XCTAssertEqual(target.port, 3000)
            XCTAssertEqual(OrbitAPIClient.suggestedPanel("http://10.1.0.5", gateway: gateway)?.port, 80)
            XCTAssertEqual(OrbitAPIClient.suggestedPanel("http://10.1.0.5:8080", gateway: gateway)?.port, 8080)
        }
        let gateway = "172.24.0.9"
        let home = "http://\(gateway):3000"
        let endpoint = try XCTUnwrap(OrbitAPIClient.panelEndpoint(home, gateway: gateway))
        XCTAssertNil(OrbitAPIClient.panelEndpoint(home, gateway: "192.168.2.1"))
        XCTAssertNil(OrbitAPIClient.panelEndpoint("http://8.8.8.8:3000", gateway: "8.8.8.8"))
        XCTAssertNil(OrbitAPIClient.panelEndpoint("http://user@192.168.1.1:3000", gateway: "192.168.1.1"))
        typealias Access = OrbitStatusModel.PanelAccess
        XCTAssertEqual(Access.resolve(enabled: false, exceptions: [], endpoint: nil), .normal)
        XCTAssertEqual(Access.resolve(enabled: true, exceptions: [], endpoint: nil), .paused)
        XCTAssertEqual(Access.resolve(enabled: true, exceptions: [endpoint], endpoint: endpoint), .allowed(endpoint))
        let other = TunnelServer(address: endpoint.address, port: 3001, transport: .tcp)
        XCTAssertEqual(Access.resolve(enabled: true, exceptions: [try XCTUnwrap(other)], endpoint: endpoint), .paused)
        let udp = TunnelServer(address: endpoint.address, port: 3000, transport: .udp)
        XCTAssertEqual(Access.resolve(enabled: true, exceptions: [try XCTUnwrap(udp)], endpoint: endpoint), .paused)
    }

    @MainActor
    func testAutomaticPanelSurvivesFullExceptionListAndFollowsGateway() throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = "io.orbit.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let control = EgressControlCoordinator(store: EgressControlStore(defaults: defaults))
        control.loadDevelopmentDemo()
        for port in 1000..<1010 {
            control.addException(try XCTUnwrap(TunnelServer(address: "192.0.2.9", port: UInt16(port), transport: .udp)))
        }
        XCTAssertFalse(control.canAddException)
        let saved = "http://10.2.0.254:3200"
        let first = try XCTUnwrap(OrbitAPIClient.suggestedPanel(saved, gateway: "10.2.0.254"))
        let next = try XCTUnwrap(OrbitAPIClient.suggestedPanel(saved, gateway: "172.20.1.2"))
        control.setPanel(first)
        control.removeException(first)
        XCTAssertEqual(control.policyExceptions.count, OrbitConnectAgentConstants.maximumExceptions)
        XCTAssertTrue(control.policyExceptions.contains(first))
        control.setPanel(next)
        let request = OrbitConnectAgentPolicy(enabled: true, exceptions: control.policyExceptions)
        let plan = FilterPlan(request, current: direct)
        XCTAssertEqual(plan.enforcement, .blocked)
        XCTAssertFalse(plan.rules.contains(first.address))
        XCTAssertTrue(plan.rules.contains("proto tcp to 172.20.1.2 port 3200 no state"))
        XCTAssertFalse(plan.rules.contains("to any no state"))
        control.resetNetwork()
        XCTAssertTrue(control.policyExceptions.isEmpty)
        control.setPanel(next)
        XCTAssertEqual(control.policyExceptions, [next])
    }

    @MainActor
    func testHomeManagementFollowsPairingWithoutOpeningInternet() throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = "io.orbit.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let control = EgressControlCoordinator(store: EgressControlStore(defaults: defaults))
        control.loadDevelopmentDemo()
        let url = "http://172.18.6.10:3177"
        var hardware = "first"
        let api = OrbitAPIClient(gateway: { "172.18.6.10" }, hardwareAddress: { _ in hardware }, preferences: defaults)
        let home = try XCTUnwrap(api.router(url, token: "synthetic"))
        api.remember(home)
        control.setPanel(home.endpoint)
        XCTAssertEqual(control.policyExceptions, [home.endpoint])
        for port in 1000..<1007 {
            control.addException(try XCTUnwrap(TunnelServer(address: "192.0.2.9", port: UInt16(port), transport: .udp)))
        }
        control.updateHome(home)
        let request = OrbitConnectAgentPolicy(enabled: true, exceptions: control.policyExceptions)
        let plan = FilterPlan(request, current: direct)
        XCTAssertEqual(plan.exceptions.count, 10)
        XCTAssertEqual(plan.enforcement, .blocked)
        for port in [80, 443, 3177] {
            XCTAssertTrue(plan.rules.contains("proto tcp to 172.18.6.10 port \(port) no state"))
        }
        XCTAssertFalse(plan.rules.contains("to any no state"))
        XCTAssertTrue(FilterPlan(request, current: direct, now: Date().addingTimeInterval(17)).exceptions.isEmpty)
        control.updateHome(nil)
        XCTAssertEqual(control.policyExceptions.count, 8)
        control.updateHome(home)
        control.resetNetwork(clearExceptions: false)
        XCTAssertEqual(control.policyExceptions.count, 8)
        hardware = "foreign"
        XCTAssertFalse(api.recognizes(try XCTUnwrap(api.router(url, token: "synthetic"))))
        control.resetNetwork()
        XCTAssertTrue(control.policyExceptions.isEmpty)
        control.setPanel(OrbitAPIClient.suggestedPanel(url, gateway: "10.1.1.1"))
        control.updateHome(home)
        XCTAssertNil(control.homeRouter)
        XCTAssertEqual(control.policyExceptions.count, 1)
        let publicHost = try XCTUnwrap(TunnelServer(address: "203.0.113.1", port: 3177, transport: .tcp))
        XCTAssertTrue(publicHost.managementEndpoints.isEmpty)
    }

    @MainActor
    func testPanelExceptionExpiresOnNetworkChange() throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = "io.orbit.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let control = EgressControlCoordinator(store: EgressControlStore(defaults: defaults))
        control.loadDevelopmentDemo()
        let panel = try XCTUnwrap(TunnelServer(address: "192.168.1.1", port: 3000, transport: .tcp))
        let peer = try XCTUnwrap(TunnelServer(address: "192.0.2.120", port: 443, transport: .udp))
        control.addException(panel)
        control.addException(peer)
        control.addException(panel)
        control.resetNetwork(clearExceptions: false)
        XCTAssertEqual(control.exceptions, [panel, peer])
        control.removeException(peer)
        XCTAssertEqual(control.exceptions, [panel])
        XCTAssertNil(control.granted)
        control.resetNetwork()
        XCTAssertTrue(control.exceptions.isEmpty)
        XCTAssertNil(control.granted)
    }

    func testLocalAccessRequiresAnExplicitEndpoint() throws {
        let endpoint = try XCTUnwrap(TunnelServer(address: "192.168.1.1", port: 3000, transport: .tcp))
        var request = OrbitConnectAgentPolicy(enabled: true)
        let blocked = FilterPlan(request, current: direct).rules
        for network in ["10.0.0.0/8", "192.168.", "172.16.", "fc00::/7", "224.0.0.0/4"] {
            XCTAssertFalse(blocked.contains(network))
        }
        XCTAssertTrue(blocked.contains("port 68 to any port 67"))
        request.exceptions = [endpoint]
        request.serverUntil = Date().addingTimeInterval(10)
        let rules = FilterPlan(request, current: direct).rules
        XCTAssertTrue(rules.contains("proto tcp to 192.168.1.1 port 3000 no state"))
    }

    func testTunnelLossAndInterfaceReuseBlockBeforeLeaseExpires() {
        let reused = RouteIdentity(name: tunnel.name, index: 12, source: tunnel.source)
        let changed = RouteIdentity(name: tunnel.name, index: tunnel.index, source: "192.0.2.5")
        for fallback in [nil, direct, reused, changed] {
            let plan = FilterPlan(grant(), current: fallback)
            XCTAssertEqual(plan.enforcement, .blocked)
            XCTAssertFalse(plan.rules.contains("pass out quick on utun"))
        }
        let expired = FilterPlan(grant(), current: tunnel, now: Date().addingTimeInterval(13))
        XCTAssertEqual(expired.enforcement, .blocked)
    }

    func testMatchingAddressNeverGrantsPhysicalAccessOrDirectProbes() {
        var policy = grant()
        policy.route = direct
        let now = Date()
        policy.trustedUntil = now.addingTimeInterval(2)
        XCTAssertEqual(policy.enforcement(at: now), .blocked)
        let checking = OrbitConnectAgentPolicy(enabled: true, allowProbe: true)
        for request in [policy, checking] {
            for path in [nil, direct] {
                let plan = FilterPlan(request, current: path)
                XCTAssertEqual(plan.enforcement, .blocked)
                XCTAssertFalse(plan.rules.contains("on en"))
                XCTAssertFalse(plan.rules.contains("1.1.1.1"))
                XCTAssertFalse(plan.rules.contains("to any no state"))
            }
        }
        let probe = FilterPlan(checking, current: tunnel)
        XCTAssertTrue(probe.rules.contains("on utun7 inet proto tcp from 192.0.2.8 to 1.1.1.1 port 443"))
        XCTAssertFalse(probe.rules.contains("to any no state"))
    }

    func testPanelAndExceptionsSurviveLossWithoutGeneralPass() throws {
        let panel = try XCTUnwrap(TunnelServer(address: "192.168.1.1", port: 3000, transport: .tcp))
        let peer = try XCTUnwrap(TunnelServer(address: "192.0.2.120", port: 443, transport: .udp))
        var request = grant()
        request.exceptions = [panel, peer]
        request.serverUntil = Date().addingTimeInterval(10)
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(OrbitConnectAgentPolicy.self, from: data)
        for path in [direct, nil] {
            let plan = FilterPlan(decoded, current: path)
            XCTAssertEqual(plan.enforcement, .blocked)
            XCTAssertTrue(plan.rules.contains("proto tcp to 192.168.1.1 port 3000 no state"))
            XCTAssertTrue(plan.rules.contains("proto udp to 192.0.2.120 port 443 no state"))
            XCTAssertFalse(plan.rules.contains("proto tcp to 192.0.2.120"))
            XCTAssertFalse(plan.rules.contains("to any no state"))
            XCTAssertTrue(plan.rules.hasSuffix("block drop out quick inet all\nblock drop out quick inet6 all\n"))
        }
        XCTAssertTrue(FilterPlan(.startup { data }, current: direct).exceptions.isEmpty)
        request.exceptions = [panel, panel]
        XCTAssertTrue(FilterPlan(request, current: direct).exceptions.isEmpty)
        request.exceptions = (1...9).compactMap { TunnelServer(address: panel.address, port: UInt16($0), transport: .tcp) }
        XCTAssertTrue(FilterPlan(request, current: direct).exceptions.isEmpty)
    }

    @MainActor
    func testUnidentifiedLANRemainsBlockedDespiteMatchingExit() async throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = "io.orbit.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let control = EgressControlCoordinator(store: EgressControlStore(defaults: defaults),
                                                currentRoute: { self.direct })
        control.loadDevelopmentDemo()
        for status in [nil, ClientStatus.developmentDemo] {
            control.update(status: status)
            control.update(observedFinalAddress: address, route: direct)
            XCTAssertFalse(control.alternative)
            XCTAssertEqual(control.snapshot.state, .blocked)
            control.approveAlternative()
            XCTAssertNil(control.approval)
            XCTAssertNil(control.granted)
        }
    }

    private func lan(_ byte: UInt8) throws -> RouteIdentity {
        try XCTUnwrap(RouteIdentity(name: "en0", index: 2, source: "192.0.2.3",
                                    networkID: Data(repeating: byte, count: 32).base64EncodedString()))
    }

    func testPhysicalGrantRequiresSameNetworkAndLiveProbe() throws {
        let home = try lan(1)
        let other = try lan(2)
        var checking = OrbitConnectAgentPolicy(enabled: true, expectedAddress: address, allowProbe: true)
        checking.physicalNetworkID = home.networkID
        let plan = FilterPlan(checking, current: home)
        XCTAssertTrue(plan.rules.contains("to 1.1.1.1 port 443"))
        XCTAssertFalse(plan.rules.contains("to any no state"))
        var next = grant()
        next.route = home
        XCTAssertFalse(plan.permitsGrant(next, previous: checking))
        next.physicalNetworkID = home.networkID
        XCTAssertTrue(plan.permitsGrant(next, previous: checking))
        let active = FilterPlan(next, current: home)
        XCTAssertTrue(active.rules.contains("pass out quick on en0 inet from 192.0.2.3 to any no state"))
        XCTAssertTrue(active.permitsGrant(next, previous: next))
        XCTAssertEqual(FilterPlan(next, current: other).enforcement, .blocked)
        XCTAssertEqual(FilterPlan(next, current: home, now: Date().addingTimeInterval(9)).enforcement, .blocked)
        XCTAssertNil(FilterPlan(checking, current: other).probe)
        checking.probeUntil = .distantPast
        XCTAssertFalse(plan.permitsGrant(next, previous: checking))
    }

    @MainActor
    func testPairedHomeRequiresBothMeasurementsAndRevokesOnLoss() throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let route = try lan(1)
        let control = EgressControlCoordinator(store: EgressControlStore(defaults: defaults), currentRoute: { route })
        control.loadDevelopmentDemo()
        let panel = try XCTUnwrap(TunnelServer(address: "10.0.2.4", port: 3123, transport: .tcp))
        control.setPanel(panel)
        control.updateHome(HomeRouter(endpoint: panel, fingerprint: "demo"))
        control.update(observedFinalAddress: address, route: route)
        XCTAssertEqual(control.snapshot.state, .blocked)
        control.update(observedFinalAddress: "203.0.113.1", route: route, homeStatus: .developmentDemo)
        XCTAssertEqual(control.snapshot.state, .blocked)
        control.update(observedFinalAddress: address, route: route, homeStatus: .developmentDemo)
        XCTAssertEqual(control.snapshot.state, .trusted)
        XCTAssertNil(control.granted)
        XCTAssertFalse(control.alternative)
        control.updateHome(nil)
        XCTAssertEqual(control.snapshot.state, .blocked)
        XCTAssertEqual(control.policyExceptions, [panel])
        control.resetNetwork()
        control.update(observedFinalAddress: address, route: route)
        XCTAssertTrue(control.alternative)
        XCTAssertEqual(control.snapshot.state, .blocked)
        control.approveAlternative()
        XCTAssertEqual(control.snapshot.state, .blocked)
        control.update(observedFinalAddress: address, route: route)
        XCTAssertEqual(control.snapshot.state, .trusted)
        control.resetNetwork()
        XCTAssertNil(control.approval)
        XCTAssertEqual(control.snapshot.state, .blocked)
    }

    func testOldAgentCannotAcknowledgeAProtectedRoute() throws {
        var old = OrbitConnectAgentStatus(enforcement: .trusted)
        old.routePolicyVersion = nil
        let payload = try JSONEncoder().encode(OrbitConnectAgentReply(status: old))
        EgressControlSystemController.decode(payload) { result in
            guard case .failure = result else { return XCTFail("Legacy agent accepted") }
        }
        let current = OrbitConnectAgentStatus(enforcement: .blocked)
        let updated = try JSONEncoder().encode(OrbitConnectAgentReply(status: current))
        EgressControlSystemController.decode(updated) { result in
            XCTAssertEqual(try? result.get().enforcement, .blocked)
        }
    }

    func testRestartAndLostProbeRejectOldClientGrants() {
        let next = grant()
        let checking = OrbitConnectAgentPolicy(enabled: true, expectedAddress: address, allowProbe: true)
        let plan = FilterPlan(checking, current: tunnel)
        XCTAssertTrue(plan.permitsGrant(next, previous: checking))
        let active = FilterPlan(next, current: tunnel)
        XCTAssertTrue(active.permitsGrant(next, previous: next))
        let blocked = FilterPlan(OrbitConnectAgentPolicy(enabled: true), current: tunnel)
        XCTAssertFalse(blocked.permitsGrant(next, previous: checking))
        var previous = checking
        previous.clientLaunch = UUID()
        XCTAssertFalse(plan.permitsGrant(next, previous: previous))
        previous = checking
        previous.probeUntil = .distantPast
        XCTAssertFalse(plan.permitsGrant(next, previous: previous))
        var changed = next
        changed.route = RouteIdentity(name: "utun8", index: 11, source: tunnel.source)
        XCTAssertFalse(plan.permitsGrant(changed, previous: checking))
        XCTAssertFalse(active.permitsGrant(changed, previous: next))
    }

    func testFilterReadbackDetectsMissingHooksAndChangedRules() throws {
        let root = "anchor \"com.apple/*\" all"
        let rules = "block drop out quick inet all\nblock drop out quick inet6 all"
        let original = try XCTUnwrap(FilterReadback(root: root, anchor: rules, enabled: true))
        XCTAssertNil(FilterReadback(root: "nat-" + root, anchor: rules, enabled: true))
        XCTAssertNil(FilterReadback(root: "", anchor: rules, enabled: true))
        XCTAssertNil(FilterReadback(root: root, anchor: rules, enabled: false))
        XCTAssertNil(FilterReadback(root: root, anchor: "block drop out quick inet all", enabled: true))
        let changed = try XCTUnwrap(FilterReadback(root: root, anchor: "pass out quick all\n" + rules, enabled: true))
        XCTAssertNotEqual(original, changed)
    }

    func testRulesPinSourceAndInterfaceAndBlockFallback() {
        let plan = FilterPlan(grant(), current: tunnel)
        XCTAssertEqual(plan.enforcement, .trusted)
        XCTAssertTrue(plan.rules.contains("pass out quick on utun7 inet from 192.0.2.8 to any no state"))
        XCTAssertFalse(plan.rules.contains("on en"))
        XCTAssertTrue(plan.rules.contains("block drop out quick inet all"))
        XCTAssertTrue(plan.rules.contains("block drop out quick inet6 all"))
        XCTAssertTrue(plan.rules.contains("port { 53 853 }"))
    }

    func testRefusesInvalidOrUnscopedGrants() throws {
        var policy = grant()
        policy.route = nil
        XCTAssertEqual(FilterPlan(policy, current: direct).enforcement, .blocked)
        policy = grant()
        policy.observedAddress = "203.0.113.43"
        XCTAssertEqual(FilterPlan(policy, current: tunnel).enforcement, .blocked)
        XCTAssertNil(RouteIdentity(name: "utun1\npass all", index: 2, source: tunnel.source))
        XCTAssertNil(TunnelServer(address: "192.0.2.1\npass all", port: 443, transport: .tcp))
        XCTAssertNil(TunnelServer(address: "192.0.2.1", port: 53, transport: .udp))
        let encoded = try JSONEncoder().encode(grant())
        let bad = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "utun7", with: "utun7 all")
        let decoded = try JSONDecoder().decode(OrbitConnectAgentPolicy.self, from: Data(bad.utf8))
        XCTAssertEqual(FilterPlan(decoded, current: decoded.route).enforcement, .blocked)
    }

    func testPFParserWithoutLoadingRules() throws {
        let server = try XCTUnwrap(TunnelServer(address: "192.0.2.9", port: 443, transport: .udp))
        let panel = try XCTUnwrap(TunnelServer(address: "192.168.1.1", port: 3000, transport: .tcp))
        let bootstrap = OrbitConnectAgentPolicy(enabled: true, exceptions: [server, panel] + panel.managementEndpoints)
        let initial = FilterPlan(bootstrap, current: nil)
        XCTAssertTrue(initial.rules.contains("proto udp to 192.0.2.9 port 443 no state"))
        XCTAssertTrue(FilterPlan(bootstrap, current: nil, now: Date().addingTimeInterval(17)).exceptions.isEmpty)
        var home = grant()
        home.route = try lan(1)
        home.physicalNetworkID = home.route?.networkID
        home.trustedUntil = Date().addingTimeInterval(7)
        let probe = OrbitConnectAgentPolicy(enabled: true, allowProbe: true)
        for plan in [initial, FilterPlan(probe, current: tunnel),
                     FilterPlan(home, current: home.route), FilterPlan(grant(), current: tunnel),
                     FilterPlan(grant(), current: nil)] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            task.arguments = ["-n", "-f", "-"]
            let input = Pipe()
            task.standardInput = input
            try task.run()
            input.fileHandleForWriting.write(Data(plan.rules.utf8))
            try input.fileHandleForWriting.close()
            task.waitUntilExit()
            XCTAssertEqual(task.terminationStatus, 0)
        }
    }

    @MainActor
    func testApprovalNeedsFreshMeasurementAndAgentAcknowledgement() async throws {
        guard OrbitRuntime.isDemo else { throw XCTSkip("Requires isolated demo preferences") }
        let suite = "io.orbit.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let control = EgressControlCoordinator(store: EgressControlStore(defaults: defaults),
                                                currentRoute: { self.tunnel })
        control.loadDevelopmentDemo()
        control.update(observedFinalAddress: address, route: direct)
        XCTAssertEqual(control.snapshot.state, .blocked)
        control.update(observedFinalAddress: address, route: tunnel)
        XCTAssertTrue(control.alternative)
        XCTAssertEqual(control.statusDetail, "Открыть доступ к этой сети?")
        control.closeAlternative()
        control.update(observedFinalAddress: address, route: tunnel)
        XCTAssertTrue(control.alternativeClosed)
        XCTAssertNil(control.approval)
        control.approveAlternative()
        XCTAssertEqual(control.snapshot.state, .blocked)
        control.update(observedFinalAddress: address, route: tunnel)
        XCTAssertEqual(control.snapshot.state, .trusted)
        XCTAssertFalse(control.alternativeActive)
        control.closeAlternative()
        XCTAssertEqual(control.snapshot.state, .blocked)
        XCTAssertNil(control.approval)
        control.resetNetwork()
        XCTAssertFalse(control.alternativeClosed)
        XCTAssertNil(control.approval)
        XCTAssertNil(control.candidate)
        control.update(observedFinalAddress: address, route: tunnel)
        control.approveAlternative()
        control.update(observedFinalAddress: "203.0.113.7", route: tunnel)
        XCTAssertNil(control.approval)
        XCTAssertEqual(control.snapshot.state, .blocked)
    }
}
