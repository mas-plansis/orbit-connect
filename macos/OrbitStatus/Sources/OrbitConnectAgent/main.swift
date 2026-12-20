import CryptoKit
import OrbitConnectRestart
import Darwin
import Foundation
import OrbitConnectAgentProtocol

private final class PFController {
    enum PFError: LocalizedError {
        case command(String)

        var errorDescription: String? {
            switch self {
            case let .command(message): message
            }
        }
    }

    private let pfctl = URL(fileURLWithPath: "/sbin/pfctl")

    func apply(_ plan: FilterPlan) throws {
        if plan.enforcement != .disabled {
            // Stage the deny rules first, including when PF is still disabled at boot.
            try run(["-a", OrbitConnectAgentConstants.anchorName, "-f", "-"], input: plan.rules)
            try ensurePFEnabled()
            // Existing PF states otherwise keep established public connections alive.
            try run(["-F", "states"])
            installed = try readback()
        } else {
            installed = nil
            _ = try run(
                ["-a", OrbitConnectAgentConstants.anchorName, "-F", "all"]
            )
        }
    }

    private var installed: FilterReadback?

    private func readback() throws -> FilterReadback {
        let root = try run(["-sr"])
        let anchor = try run(["-a", OrbitConnectAgentConstants.anchorName, "-sr"])
        let enabled = try run(["-s", "info"]).contains("Status: Enabled")
        guard let result = FilterReadback(root: root, anchor: anchor, enabled: enabled) else {
            throw PFError.command("macOS не подтвердила активные правила Orbit Connect")
        }
        return result
    }

    func verifyFilter() throws {
        guard let installed, try readback() == installed else {
            throw PFError.command("Сетевые правила изменились. Требуется повторная проверка.")
        }
    }

    private func ensurePFEnabled() throws {
        let info = try run(["-s", "info"], acceptsFailure: true)
        guard !info.contains("Status: Enabled") else { return }
        try run(["-e"])
    }

    @discardableResult
    private func run(
        _ arguments: [String],
        input: String? = nil,
        acceptsFailure: Bool = false
    ) throws -> String {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = pfctl
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = error
        if let input {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            pipe.fileHandleForWriting.write(Data(input.utf8))
            try? pipe.fileHandleForWriting.close()
        } else {
            try process.run()
        }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(decoding: outputData, as: UTF8.self)
        let stderr = String(decoding: errorData, as: UTF8.self)
        guard process.terminationStatus == 0 || acceptsFailure else {
            throw PFError.command(
                stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "pfctl завершился с кодом \(process.terminationStatus)"
                    : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return stdout + stderr
    }
}

private final class AgentService: NSObject, OrbitConnectAgentXPCProtocol {
    private let queue = DispatchQueue(label: "io.orbit.connect.agent.policy")
    private let pf = PFController()
    private let policyURL = URL(
        fileURLWithPath: "/Library/Application Support/OrbitConnect/agent-policy.json"
    )
    private var policy: OrbitConnectAgentPolicy
    private var enforcement: OrbitConnectEnforcement = .disabled
    private var lastError: String?
    private var timer: DispatchSourceTimer?
    private var applied: FilterPlan?
    private var lastAudit = ContinuousClock.now
    private var checkRestart = true

    override init() {
        let url = URL(
            fileURLWithPath: "/Library/Application Support/OrbitConnect/agent-policy.json"
        )
        policy = .startup { try Data(contentsOf: url) }
        super.init()
        reconcile()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.reconcile() }
        timer.resume()
        self.timer = timer
    }

    func status(withReply reply: @escaping (Data) -> Void) {
        queue.async { [self] in
            reply(encodeReply(status: currentStatus()))
        }
    }

    func apply(policy data: Data, withReply reply: @escaping (Data) -> Void) {
        queue.async { [self] in
            do {
                let proposed = try JSONDecoder().decode(OrbitConnectAgentPolicy.self, from: data)
                if try handleRestart(proposed) {
                    reply(encodeReply(status: currentStatus()))
                    return
                }
                let previous = policy
                if proposed.enabled && (applied?.enforcement == .disabled || applied == nil || lastError != nil) {
                    // Establish the closed baseline before accepting any client exceptions.
                    policy = OrbitConnectAgentPolicy(enabled: true)
                    do {
                        if !previous.enabled { try persistPolicy() }
                    } catch {
                        policy = previous
                        throw error
                    }
                    reconcile()
                    if let lastError { throw PFController.PFError.command(lastError) }
                }
                if proposed.enabled, proposed.route != nil,
                   applied?.permitsGrant(proposed, previous: policy) != true {
                    policy = OrbitConnectAgentPolicy(enabled: true)
                    reconcile()
                    throw PFController.PFError.command("Требуется новая проверка защищённого подключения.")
                }
                policy = proposed
                reconcile()
                do {
                    if let lastError { throw PFController.PFError.command(lastError) }
                    // A crash during teardown must not leave the next boot unprotected.
                    if previous.enabled && !proposed.enabled { try persistPolicy() }
                } catch {
                    if previous.enabled && !proposed.enabled {
                        policy = OrbitConnectAgentPolicy(enabled: true)
                        reconcile()
                    }
                    throw error
                }
                reply(encodeReply(status: currentStatus()))
            } catch {
                reply(encodeReply(error: error.localizedDescription))
            }
        }
    }

    private func handleRestart(_ request: OrbitConnectAgentPolicy) throws -> Bool {
        let preparing = request.prepareRestart == true
        guard preparing || checkRestart else { return false }
        let pending = try RestartNetwork.pending()
        guard preparing || pending != nil else {
            checkRestart = false
            return false
        }
        guard let client = request.clientLaunch, policy.enabled, request.enabled else {
            throw RestartGuard.Failure.unprotected
        }
        if pending?.owner == client { throw RestartGuard.Failure.previousSession }
        policy = OrbitConnectAgentPolicy(enabled: true)
        applied = nil
        reconcile()
        guard lastError == nil, enforcement == .blocked else { throw RestartGuard.Failure.unprotected }
        checkRestart = true
        if !preparing { try pf.verifyFilter() }
        try RestartNetwork.transition(client: client, preparing: preparing, enforcement: enforcement)
        checkRestart = preparing
        // Never apply a grant measured before the services were restored.
        return true
    }

    private func reconcile() {
        let needsRoute = policy.route != nil || (policy.probeUntil ?? .distantPast) > Date()
        let current = needsRoute ? RouteIdentity.current() : nil
        let plan = FilterPlan(policy, current: current)
        if plan.enforcement == .blocked {
            policy.trustedUntil = nil
            policy.route = nil
        }
        if applied == plan && lastError == nil {
            guard policy.enabled, lastAudit.duration(to: .now) >= .seconds(2) else { return }
            lastAudit = .now
            if (try? pf.verifyFilter()) != nil { return }
            policy = OrbitConnectAgentPolicy(enabled: true)
            applied = nil
            reconcile()
            if lastError == nil {
                lastError = "Сетевые правила изменились. Повторите проверку подключения."
                persistStatus()
            }
            return
        }
        do {
            try pf.apply(plan)
            lastAudit = .now
            applied = plan
            enforcement = plan.enforcement
            lastError = nil
            persistStatus()
        } catch {
            if policy.enabled {
                policy = OrbitConnectAgentPolicy(enabled: true)
                let closed = FilterPlan(policy, current: nil)
                if closed != plan, (try? pf.apply(closed)) != nil {
                    applied = closed
                    enforcement = .blocked
                }
            }
            lastError = error.localizedDescription
            persistStatus()
        }
    }

    private func currentStatus() -> OrbitConnectAgentStatus {
        OrbitConnectAgentStatus(
            enforcement: enforcement,
            trustedUntil: policy.trustedUntil,
            appliedExceptions: applied?.exceptions ?? [],
            appliedRouting: applied?.routing ?? [],
            message: lastError
        )
    }

    private func persistPolicy() throws {
        try FileManager.default.createDirectory(
            at: policyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [
                .posixPermissions: 0o700,
                .ownerAccountID: 0,
                .groupOwnerAccountID: 0,
            ]
        )
        try JSONEncoder().encode(OrbitConnectAgentPolicy(enabled: policy.enabled)).write(to: policyURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: policyURL.path
        )
    }

    private func persistStatus() {
        let status = currentStatus()
        guard let data = try? JSONEncoder().encode(status) else { return }
        let url = URL(fileURLWithPath: OrbitConnectAgentConstants.statusPath)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private func encodeReply(
        status: OrbitConnectAgentStatus? = nil,
        error: String? = nil
    ) -> Data {
        (try? JSONEncoder().encode(OrbitConnectAgentReply(status: status, error: error))) ?? Data()
    }
}

private final class AgentDelegate: NSObject, NSXPCListenerDelegate {
    private let service = AgentService()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(
            connection.processIdentifier,
            &buffer,
            UInt32(buffer.count)
        )
        guard length > 0 else { return false }
        let path = String(cString: buffer)
        guard path == OrbitConnectAgentConstants.clientExecutablePath,
              let expected = try? String(
                  contentsOfFile: OrbitConnectAgentConstants.clientHashPath,
                  encoding: .utf8
              ).trimmingCharacters(in: .whitespacesAndNewlines),
              let executable = try? Data(contentsOf: URL(fileURLWithPath: path))
        else { return false }
        let actual = SHA256.hash(data: executable)
            .map { String(format: "%02x", $0) }
            .joined()
        guard actual == expected else { return false }
        connection.exportedInterface = NSXPCInterface(
            with: OrbitConnectAgentXPCProtocol.self
        )
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

private let delegate = AgentDelegate()
private let listener = NSXPCListener(
    machServiceName: OrbitConnectAgentConstants.machServiceName
)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
