@testable import OrbitStatus
import Foundation
import OrbitConnectAgentProtocol
import XCTest

private final class ConnectUpdateURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: OrbitAPIError.invalidResponse)
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class ConnectUpdaterTests: XCTestCase {
    override func tearDown() {
        ConnectUpdateURLProtocol.handler = nil
        super.tearDown()
    }

    func testHomeExitSummarySeparatesPanelReportFromLocalAccess() throws {
        let status = ClientStatus.developmentDemo
        XCTAssertNil(status.homeExitSummary(expected: status.finalIP).notice)
        XCTAssertEqual(status.homeExitSummary(expected: "203.0.113.8").notice, "Адрес выхода отличается от доверенного.")
        XCTAssertEqual(status.homeExitSummary(expected: nil).notice, "Доверенный адрес не задан.")
        let body = #"{"device":"test","using_orbit":true,"mac_changed":false,"chain":[],"static_exit_enabled":true,"final_ip":"203.0.113.8","traffic_blocked":true}"#
        let blocked = try JSONDecoder().decode(ClientStatus.self, from: Data(body.utf8))
        XCTAssertEqual(blocked.homeExitSummary(expected: blocked.finalIP).notice, "Orbit заблокировал внешний трафик устройства.")
    }

    func testTrafficPauseAlertIsShownOncePerBlockedEpisode() {
        var tracker = TrafficPauseAlertTracker()

        XCTAssertEqual(tracker.update(isBlocked: true), .present)
        tracker.didDismiss()
        XCTAssertEqual(tracker.update(isBlocked: true), .none)
        XCTAssertEqual(tracker.update(isBlocked: false), .none)
        XCTAssertEqual(tracker.update(isBlocked: true), .present)
    }

    func testTrafficPauseAlertIsDismissedAfterRecovery() {
        var tracker = TrafficPauseAlertTracker()

        XCTAssertEqual(tracker.update(isBlocked: true), .present)
        XCTAssertEqual(tracker.update(isBlocked: false), .dismiss)
        XCTAssertFalse(tracker.episodeAcknowledged)
        XCTAssertFalse(tracker.isPresented)
    }

    func testDiscoveryRetryScheduleUsesThreeAttemptsAndCappedBackoff() {
        var schedule = DiscoveryRetrySchedule()
        var now = Date(timeIntervalSince1970: 1_000)

        for expectedDelay in DiscoveryRetrySchedule.delays {
            XCTAssertNil(schedule.recordFailure(at: now))
            XCTAssertNil(schedule.recordFailure(at: now))
            XCTAssertEqual(schedule.recordFailure(at: now), expectedDelay)
            XCTAssertFalse(schedule.canAttempt(at: now))
            now = now.addingTimeInterval(expectedDelay)
            XCTAssertTrue(schedule.canAttempt(at: now))
        }

        XCTAssertNil(schedule.recordFailure(at: now))
        XCTAssertNil(schedule.recordFailure(at: now))
        XCTAssertEqual(schedule.recordFailure(at: now), 24 * 60 * 60)
    }

    func testDiscoveryRetryScheduleResetsForNewSessionOrNetwork() {
        var schedule = DiscoveryRetrySchedule()
        let now = Date(timeIntervalSince1970: 1_000)

        _ = schedule.recordFailure(at: now)
        _ = schedule.recordFailure(at: now)
        _ = schedule.recordFailure(at: now)
        schedule.reset()

        XCTAssertTrue(schedule.canAttempt(at: now))
        XCTAssertNil(schedule.retryAfter)
        XCTAssertEqual(schedule.attemptsInRound, 0)
        XCTAssertEqual(schedule.delayIndex, 0)
    }

    func testDiscoveryCandidatesStayOnActiveGateway() {
        XCTAssertEqual(
            OrbitAPIClient.discoveryCandidates(
                preferredURL: "http://192.168.50.1:3000/",
                gateway: "192.168.50.1"
            ),
            ["http://192.168.50.1:3000"]
        )
        XCTAssertEqual(
            OrbitAPIClient.discoveryCandidates(
                preferredURL: "http://192.168.1.1:3000",
                gateway: "192.168.50.1"
            ),
            ["http://192.168.50.1:3000"]
        )
        XCTAssertEqual(
            OrbitAPIClient.discoveryCandidates(preferredURL: "http://orbit.home", gateway: nil),
            []
        )
    }

    @MainActor
    func testLegacyPairingLearnsOnlyAfterVerifiedStatus() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConnectUpdateURLProtocol.self]
        let client = OrbitAPIClient(session: URLSession(configuration: config), gateway: { "10.5.0.2" },
                                    hardwareAddress: { _ in "home" }, preferences: prefs)
        let url = "http://10.5.0.2:3200"
        let candidate = try XCTUnwrap(client.router(url, token: "synthetic"))
        let path = try XCTUnwrap(RouteIdentity(name: "en0", index: 4, source: "10.5.0.8"))
        let exit = "203.0.113.8"
        var checks = 0
        func read(_ saved: String, _ observed: String, stale: Bool = false) async throws -> ClientStatus {
            checks = 0
            return try await client.pairedStatus(
                baseURL: url, savedURL: saved, token: "synthetic", candidate: candidate,
                expectedExit: exit, route: { path }, measure: { _ in observed },
                stillCurrent: { checks += 1; return !stale || checks < 3 }
            )
        }

        ConnectUpdateURLProtocol.handler = { _ in XCTFail("Unexpected request"); throw OrbitAPIError.invalidResponse }
        for (saved, observed) in [(url, "203.0.113.9"), ("http://10.5.0.2:3201", exit)] {
            do {
                _ = try await read(saved, observed)
                XCTFail("Unexpected migration")
            } catch OrbitAPIError.rejected {}
            XCTAssertFalse(client.recognizes(candidate))
        }
        ConnectUpdateURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
        }
        do {
            _ = try await read(url, exit)
            XCTFail("Rejected pairing accepted")
        } catch OrbitAPIError.rejected {}
        XCTAssertFalse(client.recognizes(candidate))
        ConnectUpdateURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/client/status")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
            let body = #"{"device":"test","using_orbit":true,"mac_changed":false,"chain":[],"static_exit_enabled":true,"final_ip":"203.0.113.8"}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        do {
            _ = try await read(url, exit, stale: true)
            XCTFail("Network changed")
        } catch OrbitAPIError.rejected {}
        XCTAssertFalse(client.recognizes(candidate))
        _ = try await read(url, exit)
        XCTAssertTrue(client.recognizes(candidate))
    }

    func testHomeRouterSurvivesRenumberingButNotReplacement() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        var host = "10.10.0.254"
        var hardware = "first"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConnectUpdateURLProtocol.self]
        let client = OrbitAPIClient(session: URLSession(configuration: config), gateway: { host },
                                    hardwareAddress: { _ in hardware }, preferences: prefs)
        let old = "http://\(host):3200"
        let first = try XCTUnwrap(client.router(old, token: "synthetic"))
        XCTAssertFalse(client.recognizes(first))
        client.remember(first)
        host = "172.20.8.9"
        let moved = "http://\(host):3200"
        XCTAssertNil(client.router(old, token: "synthetic"))
        XCTAssertTrue(client.recognizes(try XCTUnwrap(client.router(moved, token: "synthetic"))))
        XCTAssertFalse(client.recognizes(try XCTUnwrap(client.router(moved, token: "other"))))
        hardware = "replacement"
        XCTAssertFalse(client.recognizes(try XCTUnwrap(client.router(moved, token: "synthetic"))))
        ConnectUpdateURLProtocol.handler = { _ in XCTFail("Key sent to another router"); throw OrbitAPIError.invalidResponse }
        do {
            _ = try await client.status(baseURL: moved, token: "synthetic")
            XCTFail("Expected rejection")
        } catch OrbitAPIError.rejected {}
        XCTAssertNotNil(HomeRouter.parseARP("? (10.0.0.5) at 2:0:1:a:03:f on en0", host: "10.0.0.5"))
        XCTAssertNil(HomeRouter.parseARP("? (10.0.0.5) at (incomplete) on en0", host: "10.0.0.5"))
    }

    func testBlockedPanelDiscoveryAndStatusUseOnlyConfirmedEndpoint() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConnectUpdateURLProtocol.self]
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let client = OrbitAPIClient(session: URLSession(configuration: config), gateway: { "192.168.1.1" },
                                    hardwareAddress: { _ in "example" }, preferences: prefs)
        client.remember(try XCTUnwrap(client.router("http://192.168.1.1:3001", token: "synthetic")))
        let panel = try XCTUnwrap(TunnelServer(address: "192.168.1.1", port: 3001, transport: .tcp))
        let peer = try XCTUnwrap(TunnelServer(address: "192.0.2.9", port: 443, transport: .udp))
        let policy = OrbitConnectAgentPolicy(enabled: true, exceptions: [peer, panel])
        let plan = FilterPlan(policy, current: nil)
        XCTAssertEqual(plan.enforcement, .blocked)
        XCTAssertFalse(OrbitConnectAgentStatus(enforcement: .blocked, appliedExceptions: [peer]).confirms(policy))
        let reply = OrbitConnectAgentStatus(enforcement: .blocked, appliedExceptions: plan.exceptions)
        XCTAssertTrue(reply.confirms(policy))
        XCTAssertFalse(reply.confirms(policy, at: Date().addingTimeInterval(17)))
        ConnectUpdateURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, panel.address)
            XCTAssertEqual(url.port, 3001)
            let health = url.path == "/api/v1/health"
            if !health {
                XCTAssertEqual(url.path, "/api/v1/client/status")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Orbit-Routing"), "ipv4-v1")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
            }
            let body = health ? #"{"orbit_version":"1"}"# : #"{"device":"test","using_orbit":true,"mac_changed":false,"chain":[]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let url = try await client.discover(preferredURL: "http://192.168.1.1:3001", restrictedTo: panel)
        let result = try await client.status(baseURL: url, token: "synthetic")
        XCTAssertTrue(result.usingOrbit)
        XCTAssertNil(result.routing)
        for code in [401, 503] {
            ConnectUpdateURLProtocol.handler = { request in
                let data = Data(#"{"error":"Test","code":"link_unauthorized"}"#.utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, data)
            }
            do {
                _ = try await client.status(baseURL: url, token: "synthetic")
                XCTFail("Expected failure")
            } catch OrbitAPIError.linkUnauthorized {
                XCTAssertEqual(code, 401)
            } catch OrbitAPIError.rejected {
                XCTAssertEqual(code, 503)
            }
        }
        do {
            _ = try await client.discover(preferredURL: url, restrictedTo: peer)
            XCTFail("Unrelated exception must not enable panel discovery")
        } catch OrbitAPIError.notFound {}
    }

    func testPublicIPAddressParsesPlainResponse() {
        XCTAssertEqual(
            OrbitAPIClient.publicIPAddress(from: "203.0.113.42\n"),
            "203.0.113.42"
        )
    }

    func testPublicIPAddressParsesCloudflareTrace() {
        XCTAssertEqual(
            OrbitAPIClient.publicIPAddress(
                from: "fl=123f1\nip=2001:db8::42\nts=123456\n"
            ),
            "2001:db8::42"
        )
    }

    func testChecksumUsesExactAssetName() throws {
        let expected = String(repeating: "a", count: 64)
        let text = """
        \(String(repeating: "b", count: 64))  other.zip
        \(expected)  OrbitConnect_v1.2.3.zip
        """

        XCTAssertEqual(
            try ConnectUpdater.checksum(in: text, filename: "OrbitConnect_v1.2.3.zip"),
            expected
        )
    }

    func testChecksumRejectsMissingAsset() {
        let text = "\(String(repeating: "a", count: 64))  other.zip\n"

        XCTAssertThrowsError(
            try ConnectUpdater.checksum(in: text, filename: "OrbitConnect_v1.2.3.zip")
        )
    }

    func testChecksumRejectsMalformedDigest() {
        let text = "\(String(repeating: "z", count: 64))  OrbitConnect_v1.2.3.zip\n"

        XCTAssertThrowsError(
            try ConnectUpdater.checksum(in: text, filename: "OrbitConnect_v1.2.3.zip")
        )
    }

    func testUpdateCheckFallsBackToLegacyRepository() async throws {
        let version = "9.8.7"
        ConnectUpdateURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.path.contains("/orbit-connect/") {
                return (
                    try XCTUnwrap(HTTPURLResponse(
                        url: url,
                        statusCode: 503,
                        httpVersion: nil,
                        headerFields: nil
                    )),
                    Data()
                )
            }
            let release: [[String: Any]] = [[
                "tag_name": "connect-macos-v\(version)", "draft": false, "prerelease": false,
                "assets": [
                    [
                        "name": "OrbitConnect_v\(version).zip",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-macos-v\(version)/OrbitConnect_v\(version).zip",
                    ],
                    [
                        "name": "SHA256SUMS",
                        "browser_download_url": "https://github.com/mas-plansis/orbit/releases/download/connect-macos-v\(version)/SHA256SUMS",
                    ],
                ],
            ]]
            return (
                try XCTUnwrap(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )),
                try JSONSerialization.data(withJSONObject: release)
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConnectUpdateURLProtocol.self]
        let client = OrbitAPIClient(session: URLSession(configuration: configuration))

        let update = try await client.latestConnectUpdate(currentVersion: "0.1.14")

        XCTAssertEqual(update?.version, version)
        XCTAssertEqual(update?.downloadURL.host, "github.com")
        XCTAssertTrue(update?.downloadURL.path.contains("/mas-plansis/orbit/") == true)
    }

    func testOnlyPublishedMacReleaseFromSameChannelIsOffered() async throws {
        ConnectUpdateURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let releases = ["1.2.0", "1.3.0", "1.4.0", "1.5.0", "1.6.0"].map { version -> [String: Any] in
                let repository = version == "1.6.0" ? "orbit" : "orbit-connect"
                let platform = version == "1.5.0" ? "linux" : "macos"
                let tag = "connect-\(platform)-v\(version)"
                let base = "https://github.com/mas-plansis/\(repository)/releases/download/\(tag)/"
                return [
                    "tag_name": tag, "draft": version == "1.3.0", "prerelease": version == "1.4.0",
                    "assets": ["OrbitConnect_v\(version).zip", "SHA256SUMS"].map {
                        ["name": $0, "browser_download_url": base + $0]
                    },
                ]
            }
            let body = url.path.contains("/orbit-connect/") ? releases : []
            return (try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)),
                    try JSONSerialization.data(withJSONObject: body))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConnectUpdateURLProtocol.self]
        let client = OrbitAPIClient(session: URLSession(configuration: configuration))
        let next = try await client.latestConnectUpdate(currentVersion: "0.1.18")
        XCTAssertEqual(next?.version, "1.2.0")
        let current = try await client.latestConnectUpdate(currentVersion: "1.2.0")
        XCTAssertNil(current)
    }

    func testUpdateRequiresMatchingRepositoryVersionAndChecksum() throws {
        for repository in ["orbit-connect", "orbit"] {
            let base = "https://github.com/mas-plansis/\(repository)/releases/download/connect-macos-v1.2.0/"
            let name = "OrbitConnect_v1.2.0.zip"
            func matches(_ package: String, _ checksum: String) throws -> Bool {
                ConnectUpdate(version: "1.2.0", downloadURL: try XCTUnwrap(URL(string: package)),
                    checksumURL: try XCTUnwrap(URL(string: checksum)), assetName: name)
                    .matchesRelease(in: repository)
            }
            let sums = base + "SHA256SUMS"
            XCTAssertTrue(try matches(base + name, sums))
            for invalid in ["github.com@evil.example", "github.com:443", "another.example"] {
                XCTAssertFalse(try matches(base.replacingOccurrences(of: "github.com", with: invalid) + name, sums))
            }
            XCTAssertFalse(try matches(base + name + "?redirect=1", sums))
            XCTAssertFalse(try matches(base + name, sums.replacingOccurrences(of: "1.2.0", with: "1.2.1")))
            XCTAssertFalse(try matches(base + name, sums.replacingOccurrences(of: "/\(repository)/", with: "/other/")))
        }
    }

    func testDeferredReplacementMovesPreparedApplicationIntoPlace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("OrbitConnect.app", isDirectory: true)
        let stagedRoot = root.appendingPathComponent("update", isDirectory: true)
        let staged = stagedRoot.appendingPathComponent("OrbitConnect.app", isDirectory: true)
        let backup = root.appendingPathComponent(
            ".OrbitConnect-previous-test.app",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: current.appendingPathComponent("version"))
        try Data("new".utf8).write(to: staged.appendingPathComponent("version"))
        let plan = ConnectUpdateInstallationPlan(
            currentApplicationURL: current,
            stagedApplicationURL: staged,
            backupApplicationURL: backup,
            workDirectoryURL: stagedRoot,
            sourceProcessIdentifier: 0
        )

        try ConnectUpdater.replaceApplication(using: plan)

        XCTAssertEqual(
            try String(contentsOf: current.appendingPathComponent("version")),
            "new"
        )
        XCTAssertEqual(
            try String(contentsOf: backup.appendingPathComponent("version")),
            "old"
        )
    }

    func testDeferredReplacementRestoresCurrentApplicationWhenMoveFails() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("OrbitConnect.app", isDirectory: true)
        let stagedRoot = root.appendingPathComponent("update", isDirectory: true)
        let staged = stagedRoot.appendingPathComponent("missing.app", isDirectory: true)
        let backup = root.appendingPathComponent(
            ".OrbitConnect-previous-test.app",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: current.appendingPathComponent("version"))
        let plan = ConnectUpdateInstallationPlan(
            currentApplicationURL: current,
            stagedApplicationURL: staged,
            backupApplicationURL: backup,
            workDirectoryURL: stagedRoot,
            sourceProcessIdentifier: 0
        )

        XCTAssertThrowsError(try ConnectUpdater.replaceApplication(using: plan))
        XCTAssertEqual(
            try String(contentsOf: current.appendingPathComponent("version")),
            "old"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }
}
