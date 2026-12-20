import Foundation
import Network

public enum RoutingAction: String, Codable, Sendable, Identifiable {
    public var id: String { rawValue }
    case direct, blocked
}

/// Only canonical addresses and numeric ports may cross into a PF rule.
public struct RoutingRule: Equatable, Hashable, Codable, Sendable {
    public static let limit = 128
    public let action: RoutingAction
    let address: String
    let prefix: Int
    let port: UInt16?
    let transport: TunnelServer.Transport?

    public init?(_ line: String, action: RoutingAction) {
        let fields = line.lowercased().split(whereSeparator: \.isWhitespace)
        guard (1...2).contains(fields.count), let target = fields.last else { return nil }
        if fields.count == 2 {
            guard let proto = TunnelServer.Transport(rawValue: String(fields[0])) else { return nil }
            transport = proto
        } else {
            transport = nil
        }
        let parts = target.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        if parts.count == 2 {
            guard let value = UInt16(parts[1]), String(value) == parts[1] else { return nil }
            port = value
        } else {
            port = nil
        }
        let network = parts[0].split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(network.count) else { return nil }
        address = String(network[0])
        if network.count == 2 {
            guard let value = Int(network[1]), String(value) == network[1] else { return nil }
            prefix = value
        } else {
            prefix = 32
        }
        self.action = action
        guard valid else { return nil }
    }

    var valid: Bool {
        guard let ip = IPv4Address(address), ip.debugDescription == address,
              (1...32).contains(prefix), port != 0 else { return false }
        let number = ip.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let mask = UInt32.max << (32 - prefix)
        guard number & mask == number else { return false }
        if action == .direct {
            guard prefix >= 24, let first = ip.rawValue.first, first > 0, first < 224,
                  first != 127, port != 53, port != 853,
                  number != (0x01010101 & mask) else { return false }
        }
        return true
    }

    var pf: String {
        let verb = action == .direct ? "pass" : "block drop"
        let target = prefix == 32 ? address : "\(address)/\(prefix)"
        var line = "\(verb) out quick inet"
        if let transport { line += " proto \(transport.rawValue)" }
        else { line += " proto { tcp udp }" }
        line += " to \(target)"
        if let port { line += " port \(port)" }
        if action == .direct { line += " no state" }
        return line
    }
}
