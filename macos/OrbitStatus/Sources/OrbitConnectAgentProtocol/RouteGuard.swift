import CryptoKit
import SystemConfiguration
import Darwin
import Foundation
import Network

public struct TunnelServer: Codable, Hashable, Sendable {
    public enum Transport: String, Codable, Hashable, Sendable { case tcp, udp }
    public let address: String
    public let port: UInt16
    public let transport: Transport

    public init?(address: String, port: UInt16, transport: Transport) {
        self.address = address
        self.port = port
        self.transport = transport
        guard valid else { return nil }
    }

    public var managementEndpoints: [TunnelServer] {
        let bytes = address.split(separator: ".").compactMap { UInt8($0) }
        guard valid, transport == .tcp, bytes.count == 4,
              bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 192 && bytes[1] == 168) else { return [] }
        return [UInt16(80), 443].compactMap { TunnelServer(address: address, port: $0, transport: .tcp) }
    }

    var valid: Bool {
        guard port > 0, port != 53, port != 853, address != "1.1.1.1",
              let ip = IPv4Address(address), ip.debugDescription == address,
              let first = ip.rawValue.first else { return false }
        return first > 0 && first != 127 && first < 224
    }
}

public struct RouteIdentity: Codable, Equatable, Sendable {
    public let name: String
    public let index: UInt32
    public let source: String
    public let networkID: String?
    public var tunnel: Bool { name.hasPrefix("utun") }
    public var identifiable: Bool {
        guard !tunnel else { return true }
        guard let networkID else { return false }
        return Data(base64Encoded: networkID)?.count == 32
    }

    public init?(name: String, index: UInt32, source: String, networkID: String? = nil) {
        self.networkID = networkID
        self.name = name
        self.index = index
        self.source = source
        guard valid else { return nil }
    }

    var valid: Bool {
        let prefix = tunnel ? "utun" : "en"
        let suffix = name.dropFirst(prefix.count)
        return name.hasPrefix(prefix) && !suffix.isEmpty && suffix.count <= 6
            && suffix.utf8.allSatisfy { (48...57).contains($0) }
            && index > 0 && IPv4Address(source)?.debugDescription == source
    }

    // UDP connect selects a source without transmitting an application packet.
    public static func current() -> Self? {
        guard let probe = lookup("1.1.1.1"), lookup("208.67.222.222") == probe else { return nil }
        return probe
    }

    // Distinguish two LANs that assign the same private address and gateway.
    // Only a digest crosses XPC. No network identifiers enter saved policy.
    public static func networkID(interface: String) -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Orbit route" as CFString, nil, nil),
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              global["PrimaryInterface"] as? String == interface,
              let service = global["PrimaryService"] as? String,
              let router = global["Router"] as? String,
              let state = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(service)/IPv4" as CFString) as? [String: Any],
              state["InterfaceName"] as? String == interface,
              state["Router"] as? String == router else { return nil }
        let signature = state["NetworkSignature"] as? String ?? state["ARPResolvedHardwareAddress"] as? String
        guard let signature, !signature.isEmpty else { return nil }
        let key = [interface, service, router, signature].joined(separator: "\0")
        return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    private static func lookup(_ destination: String) -> Self? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(443).bigEndian
        remote.sin_addr.s_addr = inet_addr(destination)
        var length = socklen_t(remote.sin_len)
        let result = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        var local = sockaddr_in()
        guard result == 0, withUnsafeMutablePointer(to: &local, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }) == 0 else { return nil }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        var match: Self?
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let name = String(cString: entry.ifa_name)
            guard ip.s_addr == local.sin_addr.s_addr else { continue }
            guard match == nil else { return nil }
            guard let source = IPv4Address(withUnsafeBytes(of: ip) { Data($0) }) else { return nil }
            match = Self(name: name, index: if_nametoindex(entry.ifa_name), source: source.debugDescription,
                         networkID: name.hasPrefix("en") ? networkID(interface: name) : nil)
        }
        return match
    }
}

// Revalidate every argument after decoding XPC. No user text enters PF directly.
public struct FilterPlan: Equatable {
    public let enforcement: OrbitConnectEnforcement
    public let route: RouteIdentity?
    public let exceptions: [TunnelServer]
    public let probe: RouteIdentity?
    public let routing: [RoutingRule]

    public init(_ policy: OrbitConnectAgentPolicy, current: RouteIdentity?, now: Date = Date()) {
        let requested = policy.enforcement(at: now)
        let matches = current.map(policy.matchesNetwork) ?? false
        let entriesToRoute = policy.routing ?? []
        let remaining = policy.serverUntil?.timeIntervalSince(now) ?? 0
        let routingValid = entriesToRoute.isEmpty || (remaining > 0 && remaining <= 16
            && entriesToRoute.count <= RoutingRule.limit && entriesToRoute.allSatisfy(\.valid))
        routing = policy.enabled && routingValid ? entriesToRoute : []
        let allow = routingValid && requested == .trusted && matches && current == policy.route
        enforcement = allow ? .trusted : (policy.enabled ? .blocked : .disabled)
        route = allow ? current : nil
        let probeRemaining = policy.probeUntil?.timeIntervalSince(now) ?? 0
        let checking = policy.enabled && policy.route == nil && probeRemaining > 0 && probeRemaining <= 12
        probe = checking && matches ? current : nil
        // A route grant never owns the user's narrowly scoped exceptions.
        let entries = policy.exceptions ?? []
        // Only web management on the panel host may use the two extra slots.
        let management = entries.first?.managementEndpoints ?? []
        let extra = entries.dropFirst().filter { management.contains($0) }.count
        if policy.enabled, remaining > 0, remaining <= 16,
           entries.count <= OrbitConnectAgentConstants.maximumExceptions + extra,
           entries.allSatisfy(\.valid), Set(entries).count == entries.count {
            exceptions = entries
        } else {
            exceptions = []
        }
    }

    // A grant can only follow a scoped probe or renew the same live rule.
    // A restarted agent or a restored block must not accept a stale UI grant.
    public func permitsGrant(_ next: OrbitConnectAgentPolicy,
                             previous: OrbitConnectAgentPolicy, now: Date = Date()) -> Bool {
        guard let requested = next.route, next.matchesNetwork(requested),
              let owner = next.clientLaunch, owner == previous.clientLaunch,
              next.expectedAddress == previous.expectedAddress,
              next.enforcement(at: now) == .trusted else { return false }
        if probe == requested {
            return (previous.probeUntil ?? .distantPast) > now
        }
        return route == requested && previous.enforcement(at: now) == .trusted
    }

    public var rules: String {
        guard enforcement != .disabled else { return "" }
        var lines = ["pass out quick on lo0 all no state"]
        for server in exceptions {
            lines.append("pass out quick inet proto \(server.transport.rawValue) to \(server.address) port \(server.port) no state")
        }
        lines += [
            "pass out quick inet proto udp from any port 68 to any port 67 no state",
            "pass out quick inet6 proto udp from any port 546 to ff02::1:2 port 547 no state",
            "pass out quick inet6 proto ipv6-icmp to { fe80::/10, ff02::/16 } icmp6-type { 133, 135, 136 } no state",
        ]
        if let probe {
            lines.append("pass out quick on \(probe.name) inet proto tcp from \(probe.source) to 1.1.1.1 port 443 no state")
        }
        // Keep local recovery endpoints available. User denies precede every user pass.
        lines += routing.filter { $0.action == .blocked }.map(\.pf)
        if let route {
            lines.append("pass out quick on \(route.name) inet from \(route.source) to any no state")
        }
        lines.append("block drop out quick proto { tcp udp } to any port { 53 853 }")
        lines += routing.filter { $0.action == .direct }.map(\.pf)
        lines += [
            "block drop out quick inet all",
            "block drop out quick inet6 all",
        ]
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Compare PF's canonical output with its own readback after loading. Both
/// stacks must still be blocked and the root rules must invoke our anchor.
public struct FilterReadback: Equatable {
    private let rules: [String]

    public init?(root: String, anchor: String, enabled: Bool) {
        let hooks = root.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
        guard enabled, hooks.contains(where: {
            guard $0.count >= 2, $0[0] == "anchor" else { return false }
            return $0[1] == "\"com.apple/*\"" || $0[1] == "\"com.apple/orbit-connect\""
        }) else { return nil }
        rules = anchor.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard rules.contains("block drop out quick inet all"),
              rules.contains("block drop out quick inet6 all") else { return nil }
    }
}
