import Foundation

// Save only identifiers of services we actually turned off. Credentials and
// interface configuration stay in SystemConfiguration.
public struct RestartGuard: Codable, Equatable {
    public let owner: UUID
    public let location: String
    public let services: [String]

    public enum Failure: LocalizedError {
        case configuration, previousSession, unprotected, locationChanged

        public var errorDescription: String? {
            switch self {
            case .configuration: return "Не удалось сохранить состояние сетевых служб macOS."
            case .previousSession: return "Сеть подготовлена к перезагрузке. Для отмены перезапустите Connect."
            case .unprotected: return "Сначала необходимо подтвердить блокировку трафика."
            case .locationChanged: return "Изменилось сетевое размещение. Проверьте службы в настройках сети macOS."
            }
        }
    }

    public init(owner: UUID, location: String, enabledServices: [String]) throws {
        guard !location.isEmpty, !enabledServices.isEmpty,
              enabledServices.allSatisfy({ !$0.isEmpty }) else { throw Failure.configuration }
        self.owner = owner
        self.location = location
        self.services = Array(Set(enabledServices)).sorted()
    }

    public func restore(for client: UUID, location: String, existing: Set<String>,
                        enforcement: OrbitConnectEnforcement) throws -> [String] {
        guard client != owner else { throw Failure.previousSession }
        guard enforcement == .blocked else { throw Failure.unprotected }
        guard self.location == location else { throw Failure.locationChanged }
        return services.filter { existing.contains($0) }
    }
}
