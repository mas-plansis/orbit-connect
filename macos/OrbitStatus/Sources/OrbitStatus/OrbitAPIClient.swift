import Darwin
import CryptoKit
import OrbitConnectAgentProtocol
import Foundation

struct PairResponse: Decodable {
    let token: String
    let device: String
}

struct ConnectUpdate {
    let version: String
    let downloadURL: URL
    let checksumURL: URL
    let assetName: String

    func matchesRelease(in repository: String) -> Bool {
        guard ["orbit-connect", "orbit"].contains(repository),
              version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
              assetName == "OrbitConnect_v\(version).zip"
        else { return false }
        let base = "https://github.com/mas-plansis/\(repository)/releases/download/connect-macos-v\(version)/"
        return downloadURL.absoluteString == base + assetName &&
            checksumURL.absoluteString == base + "SHA256SUMS"
    }
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tag: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tag = "tag_name"
        case draft, prerelease, assets
    }
}

private struct OrbitHealth: Decodable {
    let orbitVersion: String

    enum CodingKeys: String, CodingKey {
        case orbitVersion = "orbit_version"
    }
}

struct ClientStatus: Decodable {
    var routing: OrbitRules? = nil
    let device: String
    let usingOrbit: Bool
    let macChanged: Bool
    let finalIP: String?
    let countryCode: String?
    let chain: [String]
    let routeSteps: [ClientRouteStep]?
    let checkedAt: Date?
    let statusDetail: String?
    let staticExitEnabled: Bool?
    let staticExitBlocked: Bool?
    let staticExitError: String?
    let trafficBlocked: Bool?

    enum CodingKeys: String, CodingKey {
        case routing
        case device
        case usingOrbit = "using_orbit"
        case macChanged = "mac_changed"
        case finalIP = "final_ip"
        case countryCode = "country_code"
        case chain
        case routeSteps = "route_steps"
        case checkedAt = "checked_at"
        case statusDetail = "status_detail"
        case staticExitEnabled = "static_exit_enabled"
        case staticExitBlocked = "static_exit_blocked"
        case staticExitError = "static_exit_error"
        case trafficBlocked = "traffic_blocked"
    }
}

struct ClientRouteStep: Decodable {
    let role: String
    let label: String
    let server: String?
    let `protocol`: String?
    let ip: String?
    let countryCode: String?

    enum CodingKeys: String, CodingKey {
        case role
        case label
        case server
        case `protocol`
        case ip
        case countryCode = "country_code"
    }
}

extension ClientStatus {
    func confirmsExit(_ address: String) -> Bool {
        !device.isEmpty && usingOrbit && !macChanged && staticExitEnabled == true
            && staticExitBlocked != true && trafficBlocked != true
            && !address.isEmpty && finalIP == address
    }

    struct HomeExitSummary {
        let notice: String?
    }

    func homeExitSummary(expected: String?) -> HomeExitSummary {
        HomeExitSummary(notice: homeExitNotice(expected: expected))
    }

    private func homeExitNotice(expected: String?) -> String? {
        if trafficBlocked == true || staticExitBlocked == true {
            return "Orbit заблокировал внешний трафик устройства."
        }
        if macChanged { return "Orbit обновляет привязку устройства." }
        if staticExitEnabled == false { return "Статический выход отключён в Orbit." }
        guard usingOrbit, staticExitEnabled == true, let finalIP, !finalIP.isEmpty else {
            return "Orbit пока не подтвердил статический выход."
        }
        guard let expected, !expected.isEmpty else { return "Доверенный адрес не задан." }
        if finalIP != expected { return "Адрес выхода отличается от доверенного." }
        return nil
    }

    static let developmentDemo = ClientStatus(
        device: "Тестовый MacBook",
        usingOrbit: true,
        macChanged: false,
        finalIP: "203.0.113.42",
        countryCode: "DE",
        chain: [],
        routeSteps: [
            ClientRouteStep(
                role: "device",
                label: "Устройство",
                server: nil,
                protocol: nil,
                ip: nil,
                countryCode: nil
            ),
            ClientRouteStep(
                role: "primary",
                label: "Основной выход",
                server: "primary-server-with-a-long-name.example:443",
                protocol: "VLESS",
                ip: "198.51.100.10",
                countryCode: nil
            ),
            ClientRouteStep(
                role: "static_exit",
                label: "Статический выход",
                server: "exit.example:443",
                protocol: "Trojan",
                ip: "203.0.113.42",
                countryCode: nil
            ),
            ClientRouteStep(
                role: "internet",
                label: "Интернет",
                server: nil,
                protocol: nil,
                ip: nil,
                countryCode: nil
            ),
        ],
        checkedAt: Date(),
        statusDetail: "Демонстрационный маршрут подтверждён",
        staticExitEnabled: true,
        staticExitBlocked: false,
        staticExitError: nil,
        trafficBlocked: false
    )
}

enum OrbitAPIError: LocalizedError {
    case linkUnauthorized
    case invalidAddress
    case notFound
    case rejected(String)
    case invalidResponse
    case updateUnavailable

    var errorDescription: String? {
        switch self {
        case .linkUnauthorized: return "Привязка больше не действует. Свяжите Connect с Orbit заново."
        case .invalidAddress:
            return "Проверьте адрес Orbit"
        case .notFound:
            return "Orbit не найден в локальной сети"
        case let .rejected(message):
            return message
        case .invalidResponse:
            return "Orbit вернул неожиданный ответ"
        case .updateUnavailable:
            return "Не удалось проверить обновления Orbit Connect"
        }
    }
}

struct HomeRouter: Equatable {
    let endpoint: TunnelServer
    let fingerprint: String

    static func hardwareAddress(_ host: String) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
        process.arguments = ["-n", host]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let line = String(data: data, encoding: .utf8) else { return nil }
        return parseARP(line, host: host)
    }

    static func parseARP(_ line: String, host: String) -> String? {
        let rows = line.split(whereSeparator: \.isNewline)
        guard rows.count == 1 else { return nil }
        let fields = rows[0].split(whereSeparator: \.isWhitespace)
        guard fields.count >= 6, fields[1] == "(\(host))", fields[2] == "at", fields[4] == "on" else { return nil }
        let parts = fields[3].split(separator: ":", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { (1...2).contains($0.count) ? UInt8($0, radix: 16) : nil }
        guard parts.count == 6, bytes.count == 6, bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }) else { return nil }
        return Data(bytes).base64EncodedString()
    }
}

struct OrbitAPIClient {
    static let connectReleaseURLs = [
        URL(string: "https://api.github.com/repos/mas-plansis/orbit-connect/releases?per_page=20")!,
        URL(string: "https://api.github.com/repos/mas-plansis/orbit/releases?per_page=20")!,
    ]

    private let session: URLSession
    private let panelSession: URLSession
    private let gateway: () -> String?
    private let hardwareAddress: (String) -> String?
    private let preferences: UserDefaults
    private static let routerKey = "orbit.homeRouter.v1"

    // A LAN hint bound to this pairing, never permission to open internet traffic.
    func router(_ baseURL: String, token: String) -> HomeRouter? {
        guard let endpoint = Self.panelEndpoint(baseURL, gateway: gateway()),
              let hardware = hardwareAddress(endpoint.address), !token.isEmpty else { return nil }
        let key = SymmetricKey(data: Data(token.utf8))
        let input = Data("router/v1/\(hardware)/\(endpoint.port)".utf8)
        let digest = HMAC<SHA256>.authenticationCode(for: input, using: key)
        return HomeRouter(endpoint: endpoint, fingerprint: Data(digest).base64EncodedString())
    }

    func remember(_ router: HomeRouter) {
        preferences.set(router.fingerprint, forKey: Self.routerKey)
    }

    func recognizes(_ router: HomeRouter) -> Bool {
        router.fingerprint == preferences.string(forKey: Self.routerKey)
    }

    private func authorize(_ request: inout URLRequest, baseURL: String, token: String) throws {
        guard let candidate = router(baseURL, token: token), recognizes(candidate) else {
            throw OrbitAPIError.rejected("Роутер не подтверждён. Ключ не отправлен.")
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    private static let publicIPAddressURLs = [
        URL(string: "https://1.1.1.1/cdn-cgi/trace")!,
    ]

    init(session: URLSession = .shared, gateway: @escaping () -> String? = OrbitAPIClient.defaultGateway,
         hardwareAddress: @escaping (String) -> String? = HomeRouter.hardwareAddress,
         preferences: UserDefaults = OrbitRuntime.defaults) {
        self.hardwareAddress = hardwareAddress
        self.preferences = preferences
        self.session = session
        self.gateway = gateway
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.protocolClasses = session.configuration.protocolClasses
        panelSession = URLSession(configuration: config)
    }

    func discover(preferredURL: String?, restrictedTo endpoint: TunnelServer? = nil) async throws -> String {
        for candidate in Self.discoveryCandidates(preferredURL: preferredURL, gateway: gateway()) {
            if let endpoint, Self.panelEndpoint(candidate, gateway: endpoint.address) != endpoint { continue }
            guard let url = URL(string: candidate + "/api/v1/health") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 2
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            do {
                let health: OrbitHealth = try await perform(request)
                if !health.orbitVersion.isEmpty {
                    return candidate
                }
            } catch {
                continue
            }
        }
        throw OrbitAPIError.notFound
    }

    func keeneticURL(preferredURL: String?) -> URL? {
        if let gateway = Self.defaultGateway() {
            return URL(string: "http://\(gateway)")
        }
        return nil
    }

    func pair(baseURL: String, key: String) async throws -> PairResponse {
        var request = try request(baseURL: baseURL, path: "/api/v1/client/pair")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["key": key])
        return try await perform(request)
    }

    func status(baseURL: String, token: String) async throws -> ClientStatus {
        var request = try request(baseURL: baseURL, path: "/api/v1/client/status")
        try authorize(&request, baseURL: baseURL, token: token)
        request.setValue("ipv4-v1", forHTTPHeaderField: "X-Orbit-Routing")
        return try await perform(request)
    }

    // Older pairings have no LAN fingerprint. Limit migration to a status read.
    @MainActor
    func pairedStatus(
        baseURL: String, savedURL: String, token: String, candidate: HomeRouter,
        expectedExit: String?, route: () -> RouteIdentity? = RouteIdentity.current,
        measure: ((String) async throws -> String)? = nil,
        stillCurrent: () -> Bool
    ) async throws -> ClientStatus {
        guard stillCurrent(), router(baseURL, token: token) == candidate else { throw CancellationError() }
        if recognizes(candidate) {
            return try await status(baseURL: baseURL, token: token)
        }

        let refusal = OrbitAPIError.rejected("Не удалось распознать привязанный Orbit. Проверьте сеть и привязку.")
        guard preferences.object(forKey: Self.routerKey) == nil,
              Self.panelEndpoint(savedURL, gateway: gateway()) == candidate.endpoint,
              let expectedExit, Self.isIPv4Address(expectedExit),
              let path = route(), !path.tunnel else { throw refusal }
        let observed = try await (measure ?? currentPublicIPAddress)(path.source)
        func unchanged() -> Bool {
            stillCurrent() && route() == path && preferences.object(forKey: Self.routerKey) == nil
                && router(baseURL, token: token) == candidate
        }
        guard observed == expectedExit, unchanged() else { throw refusal }
        var request = try request(baseURL: baseURL, path: "/api/v1/client/status")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let result: ClientStatus = try await perform(request)
        guard unchanged(), !result.device.isEmpty, result.finalIP == expectedExit,
              result.usingOrbit, result.staticExitEnabled == true, result.staticExitBlocked != true,
              result.trafficBlocked != true else { throw refusal }
        remember(candidate)
        return result
    }

    func currentPublicIPAddress(source: String) async throws -> String {
        let options = URLSessionConfiguration.ephemeral
        options.connectionProxyDictionary = [:]
        options.urlCache = nil
        let probe = URLSession(configuration: options)
        defer { probe.invalidateAndCancel() }
        for url in Self.publicIPAddressURLs {
            var request = URLRequest(url: url)
            request.timeoutInterval = 4
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            do {
                let path = ProbePath()
                let (data, response) = try await probe.data(for: request, delegate: path)
                guard path.source == source, response.url == url, let http = response as? HTTPURLResponse,
                      (200 ... 299).contains(http.statusCode),
                      let body = String(data: data, encoding: .utf8),
                      let address = Self.publicIPAddress(from: body),
                      Self.isIPAddress(address)
                else { continue }
                return address
            } catch {
                continue
            }
        }
        throw OrbitAPIError.rejected("Не удалось подтвердить текущий конечный адрес")
    }

    static func publicIPAddress(from body: String) -> String? {
        let lines = body.split(whereSeparator: \.isNewline)
        if let line = lines.first(where: { $0.hasPrefix("ip=") }) {
            return String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return lines.first.map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func isIPAddress(_ value: String) -> Bool {
        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return true
        }
        var ipv6 = in6_addr()
        return value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1
    }

    func rebind(baseURL: String, token: String) async throws -> ClientStatus {
        var request = try request(baseURL: baseURL, path: "/api/v1/client/rebind")
        request.httpMethod = "POST"
        try authorize(&request, baseURL: baseURL, token: token)
        return try await perform(request)
    }

    func revoke(baseURL: String, token: String, justPaired: HomeRouter? = nil) async throws {
        var request = try request(baseURL: baseURL, path: "/api/v1/client/link")
        request.httpMethod = "DELETE"
        if let justPaired, router(baseURL, token: token) == justPaired {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else {
            try authorize(&request, baseURL: baseURL, token: token)
        }
        let (_, response) = try await panelSession.data(for: request, delegate: NoPanelRedirect())
        guard let http = response as? HTTPURLResponse else {
            throw OrbitAPIError.invalidResponse
        }
        guard (200 ... 299).contains(http.statusCode) else {
            throw OrbitAPIError.rejected("Orbit не смог удалить связь")
        }
    }

    func retryStaticExit(baseURL: String, token: String) async throws -> ClientStatus {
        var request = try request(baseURL: baseURL, path: "/api/v1/client/static-exit/retry")
        request.httpMethod = "POST"
        try authorize(&request, baseURL: baseURL, token: token)
        return try await perform(request)
    }

    func disableStaticExit(baseURL: String, token: String) async throws -> ClientStatus {
        var request = try request(baseURL: baseURL, path: "/api/v1/client/static-exit")
        request.httpMethod = "DELETE"
        try authorize(&request, baseURL: baseURL, token: token)
        return try await perform(request)
    }

    func latestConnectUpdate(currentVersion: String) async throws -> ConnectUpdate? {
        async let primary = connectReleases(
            at: Self.connectReleaseURLs[0],
            currentVersion: currentVersion
        )
        async let legacy = connectReleases(
            at: Self.connectReleaseURLs[1],
            currentVersion: currentVersion
        )
        let (primaryReleases, legacyReleases) = await (primary, legacy)
        guard primaryReleases != nil || legacyReleases != nil else {
            throw OrbitAPIError.updateUnavailable
        }
        let channels = [("orbit-connect", primaryReleases ?? []), ("orbit", legacyReleases ?? [])]
        var updates: [ConnectUpdate] = []
        let prefix = "connect-macos-v"
        for (repository, releases) in channels {
            for release in releases where !release.draft && !release.prerelease && release.tag.hasPrefix(prefix) {
                let version = String(release.tag.dropFirst(prefix.count))
                let name = "OrbitConnect_v\(version).zip"
                guard let asset = release.assets.first(where: { $0.name == name }),
                      let checksum = release.assets.first(where: { $0.name == "SHA256SUMS" })
                else { continue }
                let candidate = ConnectUpdate(
                    version: version,
                    downloadURL: asset.browserDownloadURL,
                    checksumURL: checksum.browserDownloadURL,
                    assetName: name
                )
                if candidate.matchesRelease(in: repository) {
                    updates.append(candidate)
                }
            }
        }
        guard let newest = updates.max(by: {
            $0.version.compare($1.version, options: .numeric) == .orderedAscending
        }) else {
            return nil
        }
        guard newest.version.compare(currentVersion, options: .numeric) == .orderedDescending else {
            return nil
        }
        return newest
    }

    private func connectReleases(
        at url: URL,
        currentVersion: String
    ) async -> [GitHubRelease]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("OrbitConnect/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return try? await perform(request)
    }

    private func request(baseURL: String, path: String) throws -> URLRequest {
        let normalized = Self.normalizeBaseURL(baseURL)
        guard let url = URL(string: normalized + path) else {
            throw OrbitAPIError.invalidAddress
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let adapter = Self.activeAdapter() {
            request.setValue(adapter.id, forHTTPHeaderField: "X-Orbit-Adapter-ID")
            request.setValue(adapter.name, forHTTPHeaderField: "X-Orbit-Adapter-Name")
        }
        return request
    }

    static func discoveryCandidates(preferredURL: String?, gateway: String?) -> [String] {
        var candidates: [String] = []
        func append(_ value: String?) {
            guard let value else { return }
            let normalized = normalizeBaseURL(value)
            guard !normalized.isEmpty, !candidates.contains(normalized) else { return }
            candidates.append(normalized)
        }

        guard let gateway, isPrivateGateway(gateway) else { return candidates }
        if let preferredURL,
           let components = URLComponents(string: normalizeBaseURL(preferredURL)),
           components.scheme == "http",
           let previous = components.host, isPrivateGateway(previous),
           components.user == nil,
           components.password == nil,
           components.path.isEmpty || components.path == "/",
           components.query == nil,
           components.fragment == nil
        {
            if previous == gateway {
                append(preferredURL)
            } else if let port = components.port, (1...65535).contains(port) {
                append("http://\(gateway):\(port)")
            } else if components.port == nil {
                append("http://\(gateway)")
            }
        }
        append("http://\(gateway):3000")
        return candidates
    }

    private static func isIPv4Address(_ value: String) -> Bool {
        var address = in_addr()
        return value.withCString { inet_pton(AF_INET, $0, &address) == 1 }
    }

    private static func normalizeBaseURL(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func suggestedPanel(_ preferredURL: String, gateway: String?) -> TunnelServer? {
        discoveryCandidates(preferredURL: preferredURL, gateway: gateway)
            .compactMap { panelEndpoint($0, gateway: gateway) }.first
    }

    private static func isPrivateGateway(_ gateway: String) -> Bool {
        let bytes = gateway.split(separator: ".").compactMap { UInt8($0) }
        guard isIPv4Address(gateway), bytes.count == 4 else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    static func panelEndpoint(_ preferredURL: String, gateway: String?) -> TunnelServer? {
        guard let gateway,
              discoveryCandidates(preferredURL: preferredURL, gateway: gateway).contains(normalizeBaseURL(preferredURL)),
              let url = URLComponents(string: preferredURL), url.host == gateway,
              let port = UInt16(exactly: url.port ?? 80)
        else { return nil }
        return TunnelServer(address: gateway, port: port, transport: .tcp)
    }

    static func defaultGateway() -> String? {
        defaultRouteValue(named: "gateway")
    }

    private static func activeAdapter() -> (id: String, name: String)? {
        guard let interface = defaultRouteValue(named: "interface"), !interface.isEmpty else {
            return nil
        }
        let name = interface == "en0" ? "Wi-Fi" : interface
        return (id: "macos:\(interface)", name: name)
    }

    private static func defaultRouteValue(named key: String) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/sbin/route")
        process.arguments = ["-n", "get", "default"]
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count == 2, parts[0] == key, !parts[1].isEmpty {
                return parts[1]
            }
        }
        return nil
    }

    private func perform<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let data: Data
        let response: URLResponse
        if request.url?.scheme == "http" {
            (data, response) = try await panelSession.data(for: request, delegate: NoPanelRedirect())
            guard response.url == request.url else { throw OrbitAPIError.invalidResponse }
        } else {
            (data, response) = try await session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OrbitAPIError.invalidResponse
        }
        guard (200 ... 299).contains(http.statusCode) else {
            if let value = try? JSONDecoder().decode([String: String].self, from: data),
               let message = value["error"]
            {
                if http.statusCode == 401, value["code"] == "link_unauthorized",
                   request.value(forHTTPHeaderField: "X-Orbit-Routing") == "ipv4-v1" {
                    throw OrbitAPIError.linkUnauthorized
                }
                throw OrbitAPIError.rejected(message)
            }
            throw OrbitAPIError.rejected("Orbit отклонил запрос")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            for formatter in Self.dateFormatters {
                if let date = formatter.date(from: value) {
                    return date
                }
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported ISO 8601 date: \(value)"
            )
        }
        return try decoder.decode(Response.self, from: data)
    }

    private static let dateFormatters: [ISO8601DateFormatter] = {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return [fractional, standard]
    }()
}

private final class NoPanelRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Reject proxy responses and requests routed differently from the selected interface.
private final class ProbePath: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var measured: String?
    var source: String? { lock.withLock { measured } }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard metrics.transactionMetrics.count == 1, let request = metrics.transactionMetrics.first,
              !request.isProxyConnection, request.remoteAddress == "1.1.1.1",
              request.resourceFetchType == .networkLoad else { return }
        lock.withLock { measured = request.localAddress }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
