import Foundation
import SystemConfiguration
@testable import OrbitConnectRestart
import OrbitConnectAgentProtocol
import XCTest

final class RestartGuardTests: XCTestCase {
    let owner = UUID()
    let fresh = UUID()

    private func saved() throws -> RestartGuard {
        let marker = try RestartGuard(owner: owner, location: "test",
                                      enabledServices: ["wired", "wifi", "wifi"])
        let data = try JSONEncoder().encode(marker)
        return try JSONDecoder().decode(RestartGuard.self, from: data)
    }

    func testPrivatePreferencesSurviveRestartAndApplyFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("synthetic.plist")
        let fixture: [String: Any] = [
            "CurrentSet": "/Sets/test",
            "Sets": ["test": ["Network": ["Service": [
                "active": ["__LINK__": "/NetworkServices/active"],
                "inactive": ["__LINK__": "/NetworkServices/inactive"],
            ]]]],
            "NetworkServices": [
                "active": ["Interface": ["DeviceName": "en99", "Type": "Ethernet"]],
                "inactive": ["Interface": ["DeviceName": "en98", "Type": "Ethernet"], "__INACTIVE__": 1],
            ],
        ]
        try PropertyListSerialization.data(fromPropertyList: fixture, format: .xml, options: 0).write(to: path)
        func open() throws -> SCPreferences {
            let prefs = try XCTUnwrap(SCPreferencesCreate(nil, "Orbit Test" as CFString, path.path as CFString))
            guard SCPreferencesGetValue(prefs, "CurrentSet" as CFString) as? String == "/Sets/test"
            else { throw RestartGuard.Failure.configuration }
            return prefs
        }
        // The real lock and commit need administrator rights even for a private plist.
        func save(_ prefs: SCPreferences) throws -> Bool {
            let keys = try XCTUnwrap(SCPreferencesCopyKeyList(prefs) as? [String])
            var values: [String: Any] = [:]
            for key in keys { values[key] = SCPreferencesGetValue(prefs, key as CFString) }
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
                .write(to: path, options: .atomic)
            return true
        }
        func active(_ id: String) throws -> Bool {
            let service = try XCTUnwrap(SCNetworkServiceCopy(try open(), id as CFString))
            return SCNetworkServiceGetEnabled(service)
        }
        XCTAssertTrue(try active("active"))
        XCTAssertFalse(try active("inactive"))
        try RestartNetwork.transition(client: owner, preparing: true, enforcement: .blocked,
                                      in: open(), commit: save, apply: { _ in true })
        XCTAssertFalse(try active("active"))
        XCTAssertEqual(try RestartNetwork.record(in: open())?.services, ["active"])
        XCTAssertThrowsError(try RestartNetwork.transition(client: fresh, preparing: false,
            enforcement: .blocked, in: open(), commit: save, apply: { _ in false }))
        XCTAssertNotNil(try RestartNetwork.record(in: open()))
        try RestartNetwork.transition(client: fresh, preparing: false, enforcement: .blocked,
                                      in: open(), commit: save, apply: { _ in true })
        XCTAssertTrue(try active("active"))
        XCTAssertFalse(try active("inactive"))
        XCTAssertNil(try RestartNetwork.record(in: open()))
    }

    func testRestartOnlyReturnsPreviouslyEnabledServices() throws {
        let saved = try saved()
        XCTAssertEqual(try saved.restore(for: fresh, location: "test",
            existing: ["wifi", "wired", "disabled"], enforcement: .blocked), ["wifi", "wired"])
        XCTAssertEqual(try saved.restore(for: fresh, location: "test",
            existing: ["wired", "new"], enforcement: .blocked), ["wired"])
    }

    func testPreviouslyAuthorizedProcessCannotReopenNetwork() throws {
        let saved = try saved()
        XCTAssertThrowsError(try saved.restore(for: owner, location: "test",
            existing: ["wifi"], enforcement: .blocked))
    }

    func testNoRestoreUntilBlockIsVerified() throws {
        let saved = try saved()
        for state in [OrbitConnectEnforcement.disabled, .trusted] {
            XCTAssertThrowsError(try saved.restore(for: fresh, location: "test",
                existing: ["wifi"], enforcement: state))
        }
    }

    func testDifferentNetworkLocationRemainsUntouched() throws {
        let saved = try saved()
        XCTAssertThrowsError(try saved.restore(for: fresh, location: "other",
            existing: ["wifi"], enforcement: .blocked))
    }

    func testNoEmptyRecoveryRecordAndNoInheritingShutdownAcrossLaunches() {
        XCTAssertThrowsError(try RestartGuard(owner: owner, location: "test", enabledServices: []))
        var shutdown = OrbitConnectAgentPolicy(enabled: true)
        shutdown.prepareRestart = true
        let restored = OrbitConnectAgentPolicy.startup { try JSONEncoder().encode(shutdown) }
        XCTAssertNil(restored.prepareRestart)
        XCTAssertEqual(restored.enforcement(), .blocked)
    }
}
