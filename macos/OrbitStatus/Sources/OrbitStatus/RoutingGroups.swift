import Foundation
import OrbitConnectAgentProtocol

struct RoutingGroup: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var enabled = true
    var text = ""
}

struct RoutingGroups: Codable, Equatable {
    var direct = [RoutingGroup(name: "Основные правила")]
    var blocked = [RoutingGroup(name: "Основные правила")]

    subscript(action: RoutingAction) -> [RoutingGroup] {
        get { action == .direct ? direct : blocked }
        set {
            if action == .direct { direct = newValue }
            else { blocked = newValue }
        }
    }

    struct Invalid: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func compile(including orbit: RoutingGroups?) throws -> [RoutingRule] {
        let local = try compile()
        guard let orbit else { return local }
        let combined = local + (try orbit.compile())
        var seen = Set<RoutingRule>()
        let unique = combined.filter { seen.insert($0).inserted }
        guard unique.count <= RoutingRule.limit else {
            throw Invalid(message: "Вместе с правилами Orbit превышен лимит в \(RoutingRule.limit) правил.")
        }
        return unique.filter { $0.action == .blocked } + unique.filter { $0.action == .direct }
    }

    func compile() throws -> [RoutingRule] {
        var result: [RoutingRule] = []
        var seen = Set<RoutingRule>()
        for action in [RoutingAction.blocked, .direct] {
            var names = Set<String>()
            for group in self[action] {
                let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, names.insert(name.lowercased()).inserted else {
                    throw Invalid(message: "У каждой группы должно быть своё название.")
                }
                for (offset, line) in group.text.components(separatedBy: "\n").enumerated() {
                    let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if value.isEmpty { continue }
                    guard let rule = RoutingRule(value, action: action) else {
                        throw Invalid(message: "«\(name)», строка \(offset + 1). Проверьте IPv4, маску, протокол и порт.")
                    }
                    if group.enabled, seen.insert(rule).inserted { result.append(rule) }
                    guard result.count <= RoutingRule.limit else {
                        throw Invalid(message: "Можно включить до \(RoutingRule.limit) правил в двух списках.")
                    }
                }
            }
        }
        return result
    }

    mutating func suspendDirect() {
        for i in direct.indices where !direct[i].text.isEmpty { direct[i].enabled = false }
    }
}

struct OrbitRules: Codable, Equatable {
    struct Group: Codable, Equatable {
        let name: String
        let entries: [String]
    }

    let direct: [Group]
    let blocked: [Group]
    let skipped: Int

    var count: Int { (direct + blocked).reduce(0) { $0 + $1.entries.count } }

    func validatedGroups() throws -> RoutingGroups {
        var groups = RoutingGroups(direct: [], blocked: [])
        for action in [RoutingAction.blocked, .direct] {
            let source = action == .blocked ? blocked : direct
            for (index, group) in source.enumerated() {
                let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name.count <= 80, !name.contains(where: \.isNewline),
                      !group.entries.isEmpty, group.entries.allSatisfy({ entry in
                          !entry.contains(where: \.isWhitespace) && !entry.contains(":") &&
                              RoutingRule(entry, action: action) != nil
                      }) else {
                    throw RoutingGroups.Invalid(message: "Orbit передал несовместимую группу.")
                }
                groups[action].append(RoutingGroup(name: "\(index + 1). \(name)", text: group.entries.joined(separator: "\n")))
            }
        }
        _ = try groups.compile()
        return groups
    }
}
