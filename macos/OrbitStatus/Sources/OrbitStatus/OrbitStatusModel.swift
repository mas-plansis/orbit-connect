import AppKit
import OrbitConnectAgentProtocol
import Combine
import Foundation

@MainActor
final class OrbitStatusModel: ObservableObject {
    enum ConnectionState {
        case alternative
        case unknown
        case orbit
        case direct
        case blocked

        var color: NSColor {
            switch self {
            case .alternative: return .systemOrange
            case .unknown: return .systemGray
            case .orbit: return .systemGreen
            case .direct: return .systemRed
            case .blocked: return .systemRed
            }
        }
    }

    @Published private(set) var baseURL: String {
        didSet { OrbitRuntime.defaults.set(baseURL, forKey: "orbit.baseURL") }
    }
    @Published var pairingKey = ""
    @Published private(set) var status: ClientStatus?
    @Published private(set) var pairedDevice = ""
    @Published private(set) var loading = false
    @Published private(set) var errorMessage = ""
    @Published private(set) var checkingForUpdate = false
    @Published private(set) var availableUpdate: ConnectUpdate?

    let egressControl = EgressControlCoordinator()

    var onStateChange: ((ConnectionState) -> Void)?

    private var controlObserver: AnyCancellable?
    private var networkRevision = 0
    private let api = OrbitAPIClient()
    private let networkMonitor = NetworkChangeMonitor()
    private var token: String?
    private var pollingTask: Task<Void, Never>?
    private var refreshing = false
    private var verifyingEgress = false
    private var discoveryRetry = DiscoveryRetrySchedule()
    private var lastPanelAccess: PanelAccess?
    @Published private(set) var panelPaused = false

    enum PanelAccess: Equatable {
        case normal
        case paused
        case allowed(TunnelServer)

        static func resolve(enabled: Bool, exceptions: [TunnelServer], endpoint: TunnelServer?) -> Self {
            guard enabled else { return .normal }
            guard let endpoint, exceptions.contains(endpoint) else { return .paused }
            return .allowed(endpoint)
        }
    }

    func panelEndpoint() -> TunnelServer? {
        OrbitAPIClient.suggestedPanel(baseURL, gateway: OrbitAPIClient.defaultGateway())
    }

    private var panelAccess: PanelAccess {
        guard egressControl.isEnabled else { return .normal }
        let entries = egressControl.confirmedExceptions
        return PanelAccess.resolve(enabled: true, exceptions: entries, endpoint: entries.isEmpty ? nil : panelEndpoint())
    }

    private var lastAutomaticRebindAttempt: Date?

    init(isDemo: Bool = OrbitRuntime.isDemo) {
        baseURL = OrbitRuntime.defaults.string(forKey: "orbit.baseURL") ?? "http://orbit.home"
        if isDemo {
            token = "development-demo"
            status = .developmentDemo
            pairedDevice = ClientStatus.developmentDemo.device
            egressControl.loadDevelopmentDemo(force: true)
            return
        }
        controlObserver = egressControl.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.objectWillChange.send()
                self.onStateChange?(self.state)
            }
        }
        token = KeychainStore.loadToken()
        egressControl.bindRules(to: token)
        networkMonitor.onChange = { [weak self] physicalChange in
            Task { @MainActor in
                self?.networkDidChange(physicalChange: physicalChange)
            }
        }
        networkMonitor.start()
        startPolling()
    }

    var homeExitSummary: ClientStatus.HomeExitSummary? {
        guard let status, egressControl.homeRouter != nil else { return nil }
        return status.homeExitSummary(expected: egressControl.configuration.expectedFinalAddresses.first)
    }

    var isPaired: Bool { token != nil }
    var routeBlocked: Bool {
        status?.trafficBlocked == true || status?.staticExitBlocked == true ||
            (egressControl.isEnabled && egressControl.filterState == .enabled && egressControl.snapshot.state == .blocked)
    }

    var routeConfirmed: Bool {
        !routeBlocked && state == .orbit && egressControl.isEnabled &&
            egressControl.filterState == .enabled && egressControl.snapshot.state == .trusted &&
            (egressControl.granted != nil || OrbitRuntime.isDemo)
    }

    var state: ConnectionState {
        if egressControl.alternativeClosed { return .blocked }
        if egressControl.alternative { return .alternative }
        if egressControl.isEnabled && !OrbitRuntime.isDemo {
            if egressControl.hasSystemControlProblem || egressControl.granted == nil { return .blocked }
        }
        guard isPaired, let status else { return .unknown }
        if status.trafficBlocked == true || status.staticExitBlocked == true { return .blocked }
        return status.usingOrbit && !status.macChanged ? .orbit : .direct
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }
    private static let countryCodes = Set(Locale.Region.isoRegions.map(\.identifier))

    static func regionCode(_ raw: String?) -> String? {
        guard let code = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }),
              countryCodes.contains(code) else { return nil }
        return code
    }

    static func flag(for country: String?) -> String? {
        guard let code = regionCode(country) else { return nil }
        let indicators = code.utf8.compactMap { UnicodeScalar(0x1F1E6 + UInt32($0) - 65) }
        return String(String.UnicodeScalarView(indicators))
    }

    var regionFlag: String? { Self.flag(for: status?.countryCode) }

    var regionName: String {
        guard let code = Self.regionCode(status?.countryCode) else { return "Не определён" }
        return Locale(identifier: "ru_RU").localizedString(forRegionCode: code) ?? code
    }

    func pair() {
        let key = normalizePairingKey(pairingKey)
        guard !key.isEmpty else {
            errorMessage = "Введите одноразовый ключ"
            return
        }
        Task {
            await perform {
                let baseURL = try await self.resolveOrbit()
                let revision = self.networkRevision
                guard let before = self.api.router(baseURL, token: key) else {
                    throw OrbitAPIError.rejected("Не удалось определить роутер для привязки.")
                }
                let result = try await self.api.pair(baseURL: baseURL, key: key)
                guard revision == self.networkRevision, self.api.router(baseURL, token: key) == before,
                      let router = self.api.router(baseURL, token: result.token) else { throw CancellationError() }
                do {
                    try KeychainStore.saveToken(result.token)
                } catch {
                    try? await self.api.revoke(baseURL: baseURL, token: result.token, justPaired: router)
                    throw error
                }
                self.api.remember(router)
                self.baseURL = baseURL
                self.token = result.token
                self.egressControl.bindRules(to: result.token)
                self.pairedDevice = result.device
                self.pairingKey = ""
                do {
                    let latest = try await self.api.status(baseURL: baseURL, token: result.token)
                    guard self.token == result.token, revision == self.networkRevision,
                          self.api.router(baseURL, token: result.token) == router else { return }
                    self.status = latest
                    self.egressControl.offerRules(latest.macChanged ? nil : latest.routing)
                } catch {
                    self.status = nil
                }
            }
        }
    }

    func refresh() {
        if OrbitRuntime.isDemo {
            status = .developmentDemo
            pairedDevice = ClientStatus.developmentDemo.device
            updateState()
            return
        }
        if egressControl.isEnabled {
            egressControl.setPanel(panelEndpoint())
            if let home = egressControl.homeRouter,
               token.flatMap({ api.router(baseURL, token: $0) }) != home {
                egressControl.updateHome(nil)
            }
        }
        egressControl.retryInterruptedPolicy()
        if egressControl.homeRouter == nil {
            verifyExternalEgress()
        }
        let access = panelAccess
        if lastPanelAccess != access {
            lastPanelAccess = access
            panelPaused = access == .paused
            discoveryRetry.reset()
            networkRevision &+= 1
            errorMessage = ""
            if panelPaused {
                egressControl.updateHome(nil)
                egressControl.offerRules(nil)
                status = nil
                updateState()
            }
        }
        guard let token else {
            status = nil
            updateState()
            return
        }
        guard !panelPaused, !loading, !refreshing, discoveryRetry.canAttempt() else { return }
        let revision = networkRevision
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let baseURL = try await resolveOrbit()
                guard let router = api.router(baseURL, token: token) else {
                    throw OrbitAPIError.rejected("Не удалось проверить роутер. Ключ не отправлен.")
                }
                var latest = try await api.pairedStatus(
                    baseURL: baseURL, savedURL: self.baseURL, token: token, candidate: router,
                    expectedExit: egressControl.configuration.expectedFinalAddresses.first,
                    stillCurrent: {
                        revision == self.networkRevision && access == self.panelAccess && self.token == token
                    }
                )
                guard revision == networkRevision, access == panelAccess else { return }
                guard self.token == token, api.router(baseURL, token: token) == router else { return }
                if self.baseURL != baseURL { self.baseURL = baseURL }
                egressControl.offerRules(api.recognizes(router) && !latest.device.isEmpty && !latest.macChanged ? latest.routing : nil)
                if api.recognizes(router), !latest.device.isEmpty {
                    egressControl.updateHome(router)
                } else {
                    egressControl.updateHome(nil)
                }
                pairedDevice = latest.device
                status = latest
                if latest.macChanged, shouldAttemptAutomaticRebind() {
                    lastAutomaticRebindAttempt = Date()
                    latest = try await api.rebind(baseURL: baseURL, token: token)
                    guard revision == networkRevision, access == panelAccess else { return }
                    guard self.token == token, api.router(baseURL, token: token) == router else { return }
                    status = latest
                    pairedDevice = latest.device
                }
                if egressControl.homeRouter == router {
                    verifyExternalEgress(home: router)
                }
                errorMessage = ""
            } catch OrbitAPIError.linkUnauthorized {
                guard revision == networkRevision, access == panelAccess, self.token == token else { return }
                egressControl.updateHome(nil)
                egressControl.bindRules(to: nil)
                status = nil
                errorMessage = OrbitAPIError.linkUnauthorized.localizedDescription
            } catch OrbitAPIError.notFound {
                guard revision == networkRevision, access == panelAccess else { return }
                egressControl.updateHome(nil)
                egressControl.offerRules(nil)
                status = nil
                registerUnavailableNetwork()
            } catch {
                guard revision == networkRevision, access == panelAccess else { return }
                egressControl.updateHome(nil)
                egressControl.offerRules(nil)
                status = nil
                errorMessage = error.localizedDescription
            }
            updateState()
        }
    }

    func checkForUpdates(completion: ((Result<ConnectUpdate?, Error>) -> Void)? = nil) {
        guard !checkingForUpdate else { return }
        Task {
            checkingForUpdate = true
            do {
                availableUpdate = try await api.latestConnectUpdate(currentVersion: currentVersion)
                completion?(.success(availableUpdate))
            } catch {
                availableUpdate = nil
                completion?(.failure(error))
            }
            checkingForUpdate = false
        }
    }

    func downloadAvailableUpdate() {
        guard let url = availableUpdate?.downloadURL else {
            checkForUpdates()
            return
        }
        NSWorkspace.shared.open(url)
    }

    func rebind() {
        guard let token else { return }
        Task {
            await perform {
                let baseURL = try await self.resolveOrbit()
                self.status = try await self.api.rebind(baseURL: baseURL, token: token)
                self.pairedDevice = self.status?.device ?? self.pairedDevice
            }
        }
    }

    func retryStaticExit() {
        guard let token else { return }
        Task {
            await perform {
                let baseURL = try await self.resolveOrbit()
                self.status = try await self.api.retryStaticExit(baseURL: baseURL, token: token)
            }
        }
    }

    func disableStaticExit() {
        guard let token else { return }
        Task {
            await perform {
                let baseURL = try await self.resolveOrbit()
                self.status = try await self.api.disableStaticExit(baseURL: baseURL, token: token)
            }
        }
    }

    func deleteLink() {
        networkRevision &+= 1
        egressControl.resetNetwork()
        let previousToken = token
        KeychainStore.deleteToken()
        token = nil
        egressControl.bindRules(to: nil)
        status = nil
        pairedDevice = ""
        pairingKey = ""
        errorMessage = ""
        discoveryRetry.reset()
        updateState()

        guard let previousToken else { return }
        Task {
            do {
                let baseURL = try await self.resolveOrbit()
                try await self.api.revoke(
                    baseURL: baseURL,
                    token: previousToken
                )
            } catch {
                // The local link is already removed. A subsequent successful
                // pairing replaces the stale router-side credential.
            }
        }
    }

    func openPrimaryServerSelection() {
        openOrbit(path: "/servers")
    }

    func openOrbit(path: String = "") {
        Task {
            do {
                let baseURL = try await resolveOrbit()
                guard let url = URL(string: baseURL + path) else { return }
                NSWorkspace.shared.open(url)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func openKeeneticOS() {
        guard let url = api.keeneticURL(preferredURL: baseURL) else { return }
        if egressControl.isEnabled {
            guard let token, let router = api.router(baseURL, token: token),
                  router == egressControl.homeRouter, url.host == router.endpoint.address,
                  router.endpoint.managementEndpoints.count == 2,
                  router.endpoint.managementEndpoints.allSatisfy(egressControl.confirmedExceptions.contains)
            else {
                errorMessage = "Ожидаем подтверждения от Keenetic"
                refresh()
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.refresh()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) async {
        loading = true
        errorMessage = ""
        do {
            try await action()
        } catch {
            errorMessage = error.localizedDescription
            status = nil
        }
        loading = false
        updateState()
    }

    private func resolveOrbit() async throws -> String {
        let revision = networkRevision
        let access = panelAccess
        let endpoint: TunnelServer?
        switch access {
        case .normal: endpoint = nil
        case .allowed(let allowed): endpoint = allowed
        case .paused:
            throw OrbitAPIError.rejected("Ожидаем доступ к локальной панели Orbit.")
        }
        let resolved = try await api.discover(preferredURL: baseURL, restrictedTo: endpoint)
        guard revision == networkRevision, access == panelAccess else { throw CancellationError() }
        if case .allowed(let endpoint) = access {
            guard OrbitAPIClient.panelEndpoint(resolved, gateway: endpoint.address) == endpoint else {
                throw OrbitAPIError.notFound
            }
        }
        discoveryRetry.reset()
        return resolved
    }

    private func updateState() {
        egressControl.update(status: status)
        onStateChange?(state)
    }

    private func verifyExternalEgress(home: HomeRouter? = nil) {
        guard egressControl.isEnabled, egressControl.filterState == .enabled, !verifyingEgress else { return }
        let revision = egressControl.generation
        let network = networkRevision
        verifyingEgress = true
        Task {
            defer { verifyingEgress = false }
            guard network == networkRevision, revision == egressControl.generation else { return }
            guard let route = RouteIdentity.current() else {
                egressControl.invalidate(reason: "Не удалось определить маршрут Mac. Доступ приложений закрыт.")
                return
            }
            guard route.identifiable else {
                egressControl.invalidate(reason: "Не удалось определить текущую сеть")
                return
            }
            if !route.tunnel, let home {
                guard let expected = egressControl.configuration.expectedFinalAddresses.first,
                      status?.confirmsExit(expected) == true, home == egressControl.homeRouter else {
                    egressControl.invalidate(reason: "Ждём подтверждения статического выхода от Orbit")
                    return
                }
            }
            do {
                let address = try await api.currentPublicIPAddress(source: route.source)
                guard revision == egressControl.generation, network == networkRevision,
                      home == egressControl.homeRouter else { return }
                if let home {
                    guard let token, api.router(baseURL, token: token) == home, api.recognizes(home) else {
                        egressControl.updateHome(nil)
                        return
                    }
                }
                guard RouteIdentity.current() == route else {
                    egressControl.resetNetwork(clearExceptions: false)
                    return
                }
                egressControl.update(observedFinalAddress: address, route: route, homeStatus: status)
            } catch {
                guard revision == egressControl.generation else { return }
                egressControl.invalidate(reason: error.localizedDescription)
            }
        }
    }

    private func registerUnavailableNetwork() {
        guard let delay = discoveryRetry.recordFailure() else {
            errorMessage = "Ищем Orbit в локальной сети"
            return
        }
        errorMessage = "Orbit не найдена в локальной сети. Повторим поиск через \(delayDescription(delay))."
    }

    private func networkDidChange(physicalChange: Bool) {
        networkRevision &+= 1
        egressControl.resetNetwork(clearExceptions: physicalChange)
        status = nil
        updateState()
        discoveryRetry.reset()
        errorMessage = ""
        refresh()
    }

    private func delayDescription(_ delay: TimeInterval) -> String {
        let hours = Int(delay) / 3600
        if hours > 0 {
            return hours == 1 ? "1 час" : "\(hours) ч"
        }
        return "\(Int(delay) / 60) мин"
    }

    private func shouldAttemptAutomaticRebind() -> Bool {
        guard let lastAutomaticRebindAttempt else { return true }
        return Date().timeIntervalSince(lastAutomaticRebindAttempt) >= 300
    }

    private func normalizePairingKey(_ value: String) -> String {
        String(value.uppercased().unicodeScalars.filter { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90)
        })
    }
}
