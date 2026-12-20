import Foundation
import OrbitConnectAgentProtocol
import SystemConfiguration

/// The recovery record and enabled flags are committed in the same locked
/// preferences transaction. Do not copy or replace entire network locations.
public enum RestartNetwork {
    private static let key = "io.orbit.connect.restart.v1" as CFString
    private typealias Failure = RestartGuard.Failure

    public static func pending() throws -> RestartGuard? {
        try record(in: preferences())
    }

    public static func transition(client: UUID, preparing: Bool, enforcement: OrbitConnectEnforcement) throws {
        guard enforcement == .blocked else { throw Failure.unprotected }
        let prefs = try preferences()
        guard SCPreferencesLock(prefs, false) else { throw Failure.configuration }
        defer { SCPreferencesUnlock(prefs) }
        SCPreferencesSynchronize(prefs)
        try transition(client: client, preparing: preparing, enforcement: enforcement,
                       in: prefs, commit: SCPreferencesCommitChanges, apply: SCPreferencesApplyChanges)
    }

    static func transition(client: UUID, preparing: Bool, enforcement: OrbitConnectEnforcement,
                           in prefs: SCPreferences, commit: (SCPreferences) throws -> Bool,
                           apply: (SCPreferences) -> Bool) throws {
        guard enforcement == .blocked else { throw Failure.unprotected }
        guard let set = SCNetworkSetCopyCurrent(prefs),
              let location = SCNetworkSetGetSetID(set) as String?,
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService]
        else { throw Failure.configuration }

        var byID: [String: SCNetworkService] = [:]
        for service in services {
            guard let id = SCNetworkServiceGetServiceID(service) as String? else {
                throw Failure.configuration
            }
            byID[id] = service
        }
        let previous = try record(in: prefs)
        let targets: [String]
        if preparing {
            guard previous == nil else { throw Failure.previousSession }
            let enabled = byID.compactMap { SCNetworkServiceGetEnabled($0.value) ? $0.key : nil }
            let guardState = try RestartGuard(owner: client, location: location, enabledServices: enabled)
            let data = try JSONEncoder().encode(guardState)
            guard SCPreferencesSetValue(prefs, key, data as CFData) else { throw Failure.configuration }
            targets = guardState.services
        } else {
            guard let previous else { return }
            targets = try previous.restore(for: client, location: location, existing: Set(byID.keys),
                                           enforcement: enforcement)
        }
        for id in targets {
            guard let service = byID[id], SCNetworkServiceSetEnabled(service, !preparing) else {
                throw Failure.configuration
            }
        }
        guard try commit(prefs), apply(prefs) else { throw Failure.configuration }
        // Keep the journal through apply so a failed restoration can be retried.
        if !preparing {
            guard SCPreferencesRemoveValue(prefs, key), try commit(prefs) else {
                throw Failure.configuration
            }
        }
    }

    private static func preferences() throws -> SCPreferences {
        guard let prefs = SCPreferencesCreate(nil, "Orbit Connect" as CFString, nil) else {
            throw Failure.configuration
        }
        return prefs
    }

    static func record(in prefs: SCPreferences) throws -> RestartGuard? {
        guard let value = SCPreferencesGetValue(prefs, key) else { return nil }
        guard let data = value as? Data else { throw Failure.configuration }
        return try JSONDecoder().decode(RestartGuard.self, from: data)
    }
}
