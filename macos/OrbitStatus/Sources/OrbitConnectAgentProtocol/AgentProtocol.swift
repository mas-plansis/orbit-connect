import Foundation

public enum OrbitConnectAgentConstants {
    public static let clientExecutablePath = "/Applications/OrbitConnect.app/Contents/MacOS/OrbitStatus"
    public static let routePolicyVersion = 12
    public static let maximumExceptions = 8
    public static let maximumLease: TimeInterval = 8
    public static let machServiceName = "io.orbit.connect.agent"
    public static let helperPath = "/Library/PrivilegedHelperTools/io.orbit.connect.agent"
    public static let launchDaemonPath = "/Library/LaunchDaemons/io.orbit.connect.agent.plist"
    public static let clientHashPath = "/Library/PrivilegedHelperTools/io.orbit.connect.agent.client.sha256"
    public static let statusPath = "/Library/Application Support/OrbitConnect/agent-status.json"
    public static let anchorName = "com.apple/orbit-connect"
}

public enum OrbitConnectEnforcement: String, Codable, Sendable {
    case disabled
    case blocked
    case trusted
}

public struct OrbitConnectAgentPolicy: Codable, Equatable, Sendable {
    private static let launchID = UUID()
    public var clientLaunch: UUID?
    public var prepareRestart: Bool?
    public var enabled: Bool
    public var expectedAddress: String?
    public var observedAddress: String?
    public var route: RouteIdentity?
    public var exceptions: [TunnelServer]?
    public var routing: [RoutingRule]?
    public var serverUntil: Date?
    public var probeUntil: Date?
    public var physicalNetworkID: String?
    public var trustedUntil: Date?

    public init(
        enabled: Bool,
        expectedAddress: String? = nil,
        observedAddress: String? = nil,
        trustedUntil: Date? = nil,
        route: RouteIdentity? = nil,
        exceptions: [TunnelServer] = [],
        routing: [RoutingRule] = [],
        allowProbe: Bool = false
    ) {
        self.clientLaunch = Self.launchID
        self.enabled = enabled
        self.route = route
        self.exceptions = exceptions
        self.routing = routing
        self.serverUntil = exceptions.isEmpty && routing.isEmpty ? nil : Date().addingTimeInterval(15)
        self.probeUntil = enabled && allowProbe ? Date().addingTimeInterval(12) : nil
        self.expectedAddress = expectedAddress
        self.observedAddress = observedAddress
        self.trustedUntil = trustedUntil
    }

    // A previous process can persist the preference, never a live network grant.
    public static func startup(read: () throws -> Data) -> Self {
        do {
            let saved = try JSONDecoder().decode(Self.self, from: read())
            return Self(enabled: saved.enabled)
        } catch CocoaError.fileReadNoSuchFile {
            return Self(enabled: false)
        } catch {
            return Self(enabled: true)
        }
    }

    func matchesNetwork(_ route: RouteIdentity) -> Bool {
        guard route.valid else { return false }
        if route.tunnel { return true }
        return route.identifiable && route.networkID == physicalNetworkID
    }

    public func enforcement(at now: Date = Date()) -> OrbitConnectEnforcement {
        guard enabled else { return .disabled }
        let expected = normalized(expectedAddress)
        let observed = normalized(observedAddress)
        guard let route, matchesNetwork(route), !expected.isEmpty,
              expected == observed,
              let trustedUntil, trustedUntil > now,
              trustedUntil.timeIntervalSince(now) <= OrbitConnectAgentConstants.maximumLease
        else { return .blocked }
        return .trusted
    }

    private func normalized(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public struct OrbitConnectAgentStatus: Codable, Equatable, Sendable {
    public var enforcement: OrbitConnectEnforcement
    public var trustedUntil: Date?
    public var routePolicyVersion: Int?
    public var message: String?
    public var appliedExceptions: [TunnelServer]?
    public var appliedRouting: [RoutingRule]?

    public func confirms(_ policy: OrbitConnectAgentPolicy, at now: Date = Date()) -> Bool {
        guard message == nil, routePolicyVersion == OrbitConnectAgentConstants.routePolicyVersion,
              appliedRouting == (policy.routing ?? []),
              enforcement == policy.enforcement(at: now), appliedExceptions == (policy.exceptions ?? []) else { return false }
        if policy.route != nil && enforcement != .trusted { return false }
        return (appliedExceptions?.isEmpty == true && appliedRouting?.isEmpty == true) || (policy.serverUntil ?? .distantPast) > now
    }

    public init(
        enforcement: OrbitConnectEnforcement,
        trustedUntil: Date? = nil,
        appliedExceptions: [TunnelServer] = [],
        appliedRouting: [RoutingRule] = [],
        message: String? = nil
    ) {
        self.routePolicyVersion = OrbitConnectAgentConstants.routePolicyVersion
        self.enforcement = enforcement
        self.trustedUntil = trustedUntil
        self.appliedExceptions = appliedExceptions
        self.appliedRouting = appliedRouting
        self.message = message
    }
}

public struct OrbitConnectAgentReply: Codable, Sendable {
    public var status: OrbitConnectAgentStatus?
    public var error: String?

    public init(status: OrbitConnectAgentStatus? = nil, error: String? = nil) {
        self.status = status
        self.error = error
    }
}

@objc public protocol OrbitConnectAgentXPCProtocol {
    func status(withReply reply: @escaping (Data) -> Void)
    func apply(policy: Data, withReply reply: @escaping (Data) -> Void)
}
