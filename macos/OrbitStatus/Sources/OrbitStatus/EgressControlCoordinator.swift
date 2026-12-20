import CryptoKit
import AppKit
import OrbitConnectAgentProtocol
import Foundation
import OrbitConnectPolicy

@MainActor
final class EgressControlCoordinator: ObservableObject {
    enum FilterState: Equatable {
        case disabled
        case requiresInstallation
        case installing
        case enabling
        case enabled
        case failed(String)
    }

    @Published private(set) var configuration: EgressControlConfiguration
    @Published private(set) var snapshot: EgressTrustSnapshot
    @Published private(set) var filterState: FilterState = .disabled
    @Published private(set) var flowEvents: [EgressFlowEvent] = []

    @Published private(set) var candidate: RouteIdentity?
    @Published private(set) var granted: RouteIdentity?
    @Published private(set) var exceptions: [TunnelServer] = []
    @Published private(set) var confirmedExceptions: [TunnelServer] = []
    private static let routingKey = "egress-control.routing.v1"
    private let routingDefaults: UserDefaults
    @Published private(set) var groups = RoutingGroups()
    @Published private(set) var routingConfirmed = false
    @Published private(set) var routingError: String?
    private var routing: [RoutingRule] = []
    private static let linkedKey = "egress-control.linked-routing.v1"
    private struct SavedRules: Codable {
        let owner: Data
        let rules: OrbitRules
    }
    private var owner: Data?
    @Published private(set) var offered: OrbitRules?
    @Published private(set) var accepted: OrbitRules?
    @Published private(set) var imported: RoutingGroups?
    @Published private(set) var syncError: String?
    var directPaused: Bool { imported?.direct.contains { !$0.enabled } == true }

    func bindRules(to token: String?) {
        owner = token.map { Data(SHA256.hash(data: Data(("routing/v1/" + $0).utf8))) }
        offered = nil
        accepted = nil
        imported = nil
        syncError = nil
        if let data = routingDefaults.data(forKey: Self.linkedKey) {
            if let saved = try? JSONDecoder().decode(SavedRules.self, from: data), saved.owner == owner {
                do {
                    var value = try saved.rules.validatedGroups()
                    value.suspendDirect()
                    imported = value
                    accepted = saved.rules
                } catch {
                    syncError = error.localizedDescription
                }
            } else {
                routingDefaults.removeObject(forKey: Self.linkedKey)
            }
        }
        routingConfirmed = false
        do {
            routing = try groups.compile(including: imported)
        } catch {
            routing = []
            routingError = error.localizedDescription
        }
        reconcilePolicy()
    }

    func offerRules(_ rules: OrbitRules?) {
        guard (owner != nil || OrbitRuntime.isDemo), rules != offered else { return }
        offered = rules
        syncError = nil
    }

    func acceptRules(_ rules: OrbitRules) {
        guard let owner, rules == offered else { return }
        do {
            let value = try rules.validatedGroups()
            let combined = try groups.compile(including: value)
            let data = try JSONEncoder().encode(SavedRules(owner: owner, rules: rules))
            routingDefaults.set(data, forKey: Self.linkedKey)
            accepted = rules
            imported = value
            routing = combined
            routingConfirmed = false
            syncError = nil
            reconcilePolicy()
        } catch {
            syncError = error.localizedDescription
        }
    }

    private(set) var panel: TunnelServer?
    private(set) var homeRouter: HomeRouter?
    private var homeTimeout: Task<Void, Never>?
    // Reserve one agent slot even while the default gateway is unavailable.
    var canAddException: Bool { exceptions.count < OrbitConnectAgentConstants.maximumExceptions - 1 }
    var policyExceptions: [TunnelServer] {
        guard let panel else { return exceptions }
        var entries = [panel]
        if homeRouter?.endpoint == panel {
            entries += panel.managementEndpoints.filter { $0 != panel }
        }
        return entries + exceptions.filter { !entries.contains($0) }
    }
    @Published private var closedNetwork: RouteIdentity?
    var alternativeClosed: Bool { alternative && candidate == closedNetwork }
    private var requested: RouteIdentity?
    private var candidateAt: Date?
    private(set) var approval: RouteIdentity?
    private(set) var generation = 0

    var alternative: Bool { candidate != nil && filterState == .enabled }
    var alternativeActive: Bool { alternative && granted == candidate && snapshot.state == .trusted }

    private let currentRoute: () -> RouteIdentity?
    private let store: EgressControlStore
    private let systemController: EgressControlSystemController
    private var trustExpirationTask: Task<Void, Never>?
    private var reconcileInProgress = false
    private var reconcilePending = false
    private var pendingDisable: (() -> Void)?
    private var disabling = false
    private var preparingRestart = false
    private var installationPromptVisible = false

    var protectRestart: Bool {
        AutostartManager.protectsRestart(controlEnabled: isEnabled)
    }

    func prepareRestart(completion: @escaping (Result<Void, Error>) -> Void) {
        guard protectRestart, !disabling else {
            completion(.failure(RestartGuard.Failure.unprotected))
            return
        }
        preparingRestart = true
        resetNetwork()
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, self.preparingRestart else { return }
            self.preparingRestart = false
            completion(.failure(EgressControlSystemController.ControllerError.unavailable(
                "Агент не ответил. Если сеть отключена, перезапустите Connect."
            )))
        }
        systemController.prepareRestart { [weak self] result in
            Task { @MainActor in
                guard let self, self.preparingRestart else { return }
                timeout.cancel()
                if case .failure = result { self.preparingRestart = false }
                completion(result)
            }
        }
    }

    init(
        store: EgressControlStore = EgressControlStore(),
        currentRoute: @escaping () -> RouteIdentity? = RouteIdentity.current,
        routingDefaults: UserDefaults = OrbitRuntime.defaults,
        systemController: EgressControlSystemController = EgressControlSystemController()
    ) {
        self.routingDefaults = routingDefaults
        self.store = store
        self.currentRoute = currentRoute
        self.systemController = systemController
        let saved = store.loadConfiguration().normalized
        configuration = saved
        snapshot = saved.isEnabled
            ? EgressTrustSnapshot(state: .blocked, reason: "Проверяем маршрут после запуска")
            : .disabled
        if let data = routingDefaults.data(forKey: Self.routingKey) {
            do {
                var restored = try JSONDecoder().decode(RoutingGroups.self, from: data)
                restored.suspendDirect()
                routing = try restored.compile()
                groups = restored
            } catch {
                routingError = "Не удалось прочитать правила. Проверьте и сохраните маршрутизацию."
            }
        }
        flowEvents = store.loadFlowEvents()
        refreshFilterState()
        if configuration.isEnabled,
           !systemController.isInstalled,
           !OrbitRuntime.isDemo
        {
            DispatchQueue.main.async { [weak self] in
                self?.promptToInstallSystemAgent()
            }
        }
    }

    var needsInstalledClient: Bool { !OrbitRuntime.isDemo && !systemController.hasClientLocation }

    var isEnabled: Bool { configuration.isEnabled }

    var hasSystemControlProblem: Bool {
        if case .failed = filterState { return true }
        guard configuration.isEnabled else { return false }
        return filterState != .enabled && filterState != .enabling
    }

    var statusTitle: String {
        if case .failed = filterState { return "Системный контроль недоступен" }
        guard configuration.isEnabled else { return "Контроль выключен" }
        switch filterState {
        case .requiresInstallation: return "Нужен системный агент Orbit Connect"
        case .installing: return "Устанавливаем системный агент"
        case .enabling: return "Включаем строгий контроль"
        case .disabled: return "Системный агент выключен"
        case .failed: return "Системный контроль недоступен"
        case .enabled: break
        }
        if alternative {
            if alternativeClosed { return "Доступ закрыт" }
            if alternativeActive { return "Доступ открыт" }
            if approval != nil { return "Проверяем сеть" }
            return "Сеть соответствует требованиям"
        }
        if snapshot.state == .trusted && granted == nil && !OrbitRuntime.isDemo { return "Проверяем разрешение агента" }
        switch snapshot.state {
        case .trusted: return "Доверенный выход подтверждён"
        case .verifying: return "Проверяем доверенный выход"
        case .blocked: return "Внешний трафик остановлен"
        case .disabled: return "Контроль выключен"
        }
    }

    var statusDetail: String {
        if case let .failed(message) = filterState { return message }
        if configuration.isEnabled {
            switch filterState {
            case .requiresInstallation:
                return "Установите внутренний агент Orbit Connect. Потребуется пароль администратора macOS."
            case .installing:
                return "macOS устанавливает локальную службу Orbit Connect. Сторонние приложения не используются."
            case .enabling:
                return "Сначала закрываем внешний трафик, затем проверяем конечный публичный IP."
            case .disabled:
                return "Системный агент установлен, но не применил политику."
            case .failed, .enabled:
                break
            }
        }
        if alternative {
            if alternativeClosed { return "Доступ к этой сети закрыт." }
            if alternativeActive { return "Эта сеть разрешена до смены подключения." }
            if approval != nil { return "Ожидаем подтверждения." }
            return "Открыть доступ к этой сети?"
        }
        if snapshot.state == .trusted && granted == nil && !OrbitRuntime.isDemo { return "Ожидаем применения правил" }
        if !snapshot.reason.isEmpty { return snapshot.reason }
        switch snapshot.state {
        case .trusted:
            return snapshot.finalAddress.map { "Конечный адрес: \($0)" }
                ?? "Маршрут подтверждён"
        case .verifying:
            return "До подтверждения конечного IP внешний трафик заблокирован."
        case .blocked:
            return "Внешний доступ закрыт. Доступны только явные исключения и служебные подключения."
        case .disabled:
            return "Сеть работает без дополнительной блокировки."
        }
    }

    var systemAgentTitle: String {
        if needsInstalledClient { return "Запуск вне папки «Программы»" }
        switch filterState {
        case .requiresInstallation: return "Системный агент не установлен"
        case .installing: return "Системный агент устанавливается"
        case .enabling: return "Системный агент применяет политику"
        case .disabled: return "Системный агент готов"
        case .enabled: return "Системный агент активен"
        case .failed: return "Системный агент не отвечает"
        }
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !needsInstalledClient else {
                filterState = .failed(EgressControlSystemController.locationMessage)
                return
            }
            guard !configuration.expectedFinalAddresses.isEmpty else {
                filterState = .failed(
                    "Сначала включите и подтвердите статический выход в привязанном Orbit"
                )
                return
            }
            AutostartManager.enableByDefaultIfNeeded(required: true)
            configuration.isEnabled = true
            persistConfiguration()
            guard systemController.isInstalled || OrbitRuntime.isDemo else {
                promptToInstallSystemAgent(initialEnable: true)
                return
            }
            enableSystemControl()
        } else {
            confirmDisablingSystemControl()
        }
    }

    func promptToInstallSystemAgent(initialEnable: Bool = false) {
        guard !OrbitRuntime.isDemo else { return }
        guard !needsInstalledClient else {
            filterState = .failed(EgressControlSystemController.locationMessage)
            return
        }
        guard !installationPromptVisible, filterState != .installing else { return }
        installationPromptVisible = true
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Установить системный контроль Orbit Connect?"
        alert.informativeText = "Агент Orbit Connect блокирует прямой выход в интернет. Connect сверяет адрес выхода привязанного Orbit с внешним IP на Mac. В другой сети потребуется подтверждение. Сторонние программы не устанавливаются. macOS запросит пароль администратора."
        alert.addButton(withTitle: "Установить")
        alert.addButton(withTitle: "Отмена")
        NSApplication.shared.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            installationPromptVisible = false
            if initialEnable {
                configuration.isEnabled = false
                persistConfiguration()
                snapshot = .disabled
            }
            filterState = .requiresInstallation
            return
        }

        filterState = .installing
        systemController.install { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.installationPromptVisible = false
                switch result {
                case .success:
                    self.enableSystemControl()
                case let .failure(error):
                    self.filterState = .failed(error.localizedDescription)
                }
            }
        }
    }

    func retrySystemAgent() {
        if systemController.isInstalled {
            if configuration.isEnabled { invalidate(reason: "Повторяем проверку выхода") }
            refreshFilterState()
        } else {
            promptToInstallSystemAgent()
        }
    }

    func disableForApplicationTermination(
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        disableSystemControl(completion: completion)
    }

    func addApplication(at url: URL) {
        guard let bundle = Bundle(url: url),
              let identifier = bundle.bundleIdentifier,
              !identifier.isEmpty
        else { return }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        addApplication(
            bundleIdentifier: identifier,
            displayName: name,
            applicationPath: url.path
        )
    }

    func addApplication(
        bundleIdentifier: String,
        displayName: String,
        applicationPath: String? = nil
    ) {
        guard !bundleIdentifier.isEmpty else { return }
        configuration.applications.append(
            ProtectedApplication(
                bundleIdentifier: bundleIdentifier,
                displayName: displayName,
                applicationPath: applicationPath
            )
        )
        persistConfiguration()
    }

    func setTrafficDiscoveryEnabled(_ enabled: Bool) {
        store.setTrafficDiscoveryEnabled(enabled)
        if !enabled { flowEvents = store.loadFlowEvents() }
    }

    func removeApplication(id: UUID) {
        configuration.applications.removeAll { $0.id == id }
        persistConfiguration()
    }

    func setRouteMode(_ routeMode: ApplicationRouteMode, applicationID: UUID) {
        guard let index = configuration.applications.firstIndex(where: {
            $0.id == applicationID
        }) else { return }
        configuration.applications[index].routeMode = routeMode
        persistConfiguration()
    }

    func addDestination(_ value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        configuration.destinations.append(ProtectedDestination(value: value))
        persistConfiguration()
    }

    func removeDestination(id: UUID) {
        configuration.destinations.removeAll { $0.id == id }
        persistConfiguration()
    }

    func update(status: ClientStatus?) {
        // Orbit supplies the reference address, never permission to bypass the filter.
        synchronizeTrustedFinalAddress(from: status)
    }

    func setPanel(_ endpoint: TunnelServer?) {
        guard isEnabled, !preparingRestart, !disabling, endpoint != panel else { return }
        let lostHome = homeRouter != nil
        clearHome()
        panel = endpoint
        confirmedExceptions = confirmedExceptions.filter { policyExceptions.contains($0) }
        if lostHome { invalidate(reason: "Изменился адрес привязанного Orbit") }
        else { reconcilePolicy() }
    }

    private func clearHome() {
        homeTimeout?.cancel()
        homeTimeout = nil
        homeRouter = nil
    }

    func updateHome(_ router: HomeRouter?) {
        guard isEnabled, !preparingRestart, !disabling else { return }
        let verified = router?.endpoint == panel ? router : nil
        let changed = verified != homeRouter
        clearHome()
        if let verified {
            homeRouter = verified
            homeTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                self?.updateHome(nil)
            }
        }
        if changed {
            confirmedExceptions = confirmedExceptions.filter { policyExceptions.contains($0) }
            if verified == nil {
                invalidate(reason: "Потеряна связь с привязанным Orbit")
            } else {
                invalidate(reason: "Проверяем внешний IP через Orbit")
            }
        }
    }

    func saveGroups(_ value: RoutingGroups) throws {
        let rules = try value.compile(including: imported)
        let data = try JSONEncoder().encode(value)
        routingDefaults.set(data, forKey: Self.routingKey)
        groups = value
        routing = rules
        routingError = nil
        routingConfirmed = false
        reconcilePolicy()
    }

    private func suspendDirectRules() {
        groups.suspendDirect()
        imported?.suspendDirect()
        routing.removeAll { $0.action == .direct }
        routingConfirmed = false
    }

    func addException(_ endpoint: TunnelServer) {
        guard isEnabled, canAddException, !policyExceptions.contains(endpoint), !preparingRestart, !disabling else { return }
        exceptions.append(endpoint)
        reconcilePolicy()
    }

    func removeException(_ endpoint: TunnelServer) {
        exceptions.removeAll { $0 == endpoint }
        confirmedExceptions.removeAll { $0 == endpoint }
        reconcilePolicy()
    }

    func closeAlternative() {
        guard alternative, let route = candidate else { return }
        let checkedAt = candidateAt
        closedNetwork = route
        invalidate(reason: "Доступ закрыт")
        candidate = route
        candidateAt = checkedAt
    }

    func approveAlternative() {
        guard alternative, let candidate, candidate == currentRoute(),
              let candidateAt, Date().timeIntervalSince(candidateAt) < 8 else {
            invalidate(reason: "Повторяем проверку маршрута")
            return
        }
        generation &+= 1
        closedNetwork = nil
        approval = candidate
        // Only a new successful measurement can activate this grant.
    }

    func update(observedFinalAddress: String, route: RouteIdentity, homeStatus: ClientStatus? = nil) {
        guard configuration.isEnabled else { return }
        let address = normalizedAddress(observedFinalAddress)
        guard address == configuration.expectedFinalAddresses.first else {
            invalidate(reason: "Текущий публичный IP не совпадает с доверенным")
            return
        }
        if closedNetwork != route { closedNetwork = nil }
        guard route == currentRoute(), route.identifiable else {
            invalidate(reason: "Не удалось подтвердить текущую сеть")
            return
        }
        if !route.tunnel, homeRouter != nil {
            guard let homeStatus, homeStatus.confirmsExit(address) else {
                invalidate(reason: "Orbit не подтвердил доверенный выход")
                return
            }
            candidate = nil
            approval = nil
            requested = route
            acceptTrust(finalAddress: address, reason: "Orbit и Mac подтвердили один и тот же внешний IP")
            return
        }
        let age = Date().timeIntervalSince(candidateAt ?? .distantPast)
        let lifetime = OrbitConnectAgentConstants.maximumLease
        if candidate != route || age < 0 || age >= lifetime {
            invalidate(reason: "Требуется подтверждение маршрута")
            candidate = route
        }
        candidateAt = Date()
        guard approval == route else {
            reconcilePolicy()
            return
        }
        requested = route
        acceptTrust(finalAddress: address, reason: "Конечный публичный IP совпадает с доверенным")
    }

    func resetNetwork(clearExceptions: Bool = true) {
        offerRules(nil)
        clearHome()
        if clearExceptions {
            suspendDirectRules()
            panel = nil
            exceptions = []
            confirmedExceptions = []
        }
        confirmedExceptions = confirmedExceptions.filter { policyExceptions.contains($0) }
        closedNetwork = nil
        invalidate(reason: "Сеть изменилась. Проверяем маршрут")
    }

    private func resetGrant() {
        generation &+= 1
        candidateAt = nil
        approval = nil
        candidate = nil
        requested = nil
        granted = nil
    }

    func invalidate(reason: String) {
        guard configuration.isEnabled else { return }
        resetGrant()
        trustExpirationTask?.cancel()
        snapshot = EgressTrustSnapshot(state: .blocked, reason: reason)
        try? store.saveSnapshot(snapshot)
        reconcilePolicy()
    }

    func refreshFilterState() {
        systemController.status { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.filterState = state
                if self.configuration.isEnabled,
                   state == .enabled || state == .disabled
                {
                    self.reconcilePolicy()
                }
            }
        }
        flowEvents = store.loadFlowEvents()
    }

    func loadDevelopmentDemo(force: Bool = false) {
        guard force || OrbitRuntime.isDemo else { return }
        configuration = EgressControlConfiguration(
            isEnabled: true,
            expectedFinalAddresses: ["203.0.113.42"]
        )
        snapshot = EgressTrustSnapshot(
            state: .trusted,
            finalAddress: "203.0.113.42",
            confirmedAt: Date(),
            reason: "Демонстрационный доверенный выход подтверждён"
        )
        filterState = .enabled
        flowEvents = []
    }

    #if DEBUG
    func previewAlternative(_ route: RouteIdentity, active: Bool) {
        guard OrbitRuntime.isDemo else { return }
        candidate = route
        if active {
            approval = route
            granted = route
        } else {
            snapshot = EgressTrustSnapshot(state: .blocked, reason: "")
        }
    }
    #endif

    private func acceptTrust(finalAddress: String, reason: String) {
        trustExpirationTask?.cancel()
        let confirmedAt = Date()
        snapshot = EgressTrustSnapshot(
            state: .trusted,
            finalAddress: normalizedAddress(finalAddress),
            confirmedAt: confirmedAt,
            reason: reason
        )
        try? store.saveSnapshot(snapshot)
        reconcilePolicy()
        let lifetime = OrbitConnectAgentConstants.maximumLease
        scheduleExpiration(from: confirmedAt, after: lifetime)
    }

    private func scheduleExpiration(from confirmedAt: Date, after delay: TimeInterval) {
        trustExpirationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.configuration.isEnabled,
                      self.snapshot.confirmedAt == confirmedAt
                else { return }
                self.invalidate(reason: "Подтверждение доверенного выхода устарело")
            }
        }
    }

    private func enableSystemControl() {
        guard configuration.isEnabled else {
            refreshFilterState()
            return
        }
        filterState = .enabling
        invalidate(reason: "Ожидаем проверку конечного публичного IP")
    }

    func retryInterruptedPolicy() {
        guard case .failed = filterState, !reconcileInProgress, isEnabled,
              !preparingRestart, !disabling, needsInstalledClient == false, systemController.isInstalled else { return }
        invalidate(reason: "Восстанавливаем связь с системным агентом")
    }

    private func reconcilePolicy() {
        guard configuration.isEnabled, !OrbitRuntime.isDemo, !disabling, !preparingRestart else { return }
        guard !needsInstalledClient else {
            filterState = .failed(EgressControlSystemController.locationMessage)
            return
        }
        guard systemController.isInstalled else {
            filterState = .requiresInstallation
            return
        }
        guard !reconcileInProgress else {
            reconcilePending = true
            return
        }
        reconcileInProgress = true
        let submitted = routingError == nil ? requested : nil
        let submittedRules = routing
        let submittedExceptions = policyExceptions
        let revision = generation
        systemController.reconcile(
            configuration: configuration,
            snapshot: snapshot,
            route: submitted,
            exceptions: submittedExceptions,
            routing: submittedRules
        ) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.reconcileInProgress = false
                if let disable = self.pendingDisable {
                    self.pendingDisable = nil
                    disable()
                    return
                }
                switch result {
                case .success:
                    if self.configuration.isEnabled, revision == self.generation {
                        if self.policyExceptions == submittedExceptions {
                            self.confirmedExceptions = submittedExceptions
                        }
                        self.routingConfirmed = self.routing == submittedRules && self.routingError == nil
                        self.granted = submitted
                        self.filterState = .enabled
                    }
                case let .failure(error):
                    self.confirmedExceptions = []
                    self.routingConfirmed = false
                    self.resetGrant()
                    self.snapshot = EgressTrustSnapshot(state: .blocked, reason: "Агент не подтвердил маршрут")
                    self.filterState = self.filterState(for: error)
                }
                if self.reconcilePending {
                    self.reconcilePending = false
                    self.reconcilePolicy()
                }
            }
        }
    }

    private func disableSystemControl(
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        trustExpirationTask?.cancel()
        disabling = true
        reconcilePending = false
        // An older apply must finish before the final disable, even on quit.
        if reconcileInProgress {
            pendingDisable = { [weak self] in self?.finishDisable(completion) }
            return
        }
        finishDisable(completion)
    }

    private func finishDisable(_ completion: ((Result<Void, Error>) -> Void)?) {
        systemController.disable { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.disabling = false
                if case .success = result {
                    self.resetGrant()
                    self.clearHome()
                    self.suspendDirectRules()
                    self.panel = nil
                    self.exceptions = []
                    self.confirmedExceptions = []
                    self.closedNetwork = nil
                    self.configuration.isEnabled = false
                    self.persistConfiguration()
                    self.snapshot = .disabled
                    try? self.store.saveSnapshot(self.snapshot)
                    self.filterState = .disabled
                } else if case let .failure(error) = result {
                    self.filterState = self.filterState(for: error)
                }
                completion?(result)
            }
        }
    }

    private func confirmDisablingSystemControl() {
        guard configuration.isEnabled else { return }
        if ProtectionPrompt.confirm(
            title: "Выключить строгий контроль?", action: "Выключить",
            detail: "Внешний трафик станет доступен без проверки конечного IP."
        ) {
            disableSystemControl()
        }
    }

    private func synchronizeTrustedFinalAddress(from status: ClientStatus?) {
        guard let status,
              status.usingOrbit,
              !status.macChanged,
              status.staticExitEnabled == true,
              status.staticExitBlocked != true,
              status.trafficBlocked != true,
              let finalAddress = status.finalIP
        else { return }
        let trustedAddress = normalizedAddress(finalAddress)
        guard configuration.learnReference(trustedAddress) else { return }
        persistConfiguration()
    }

    private func persistConfiguration() {
        configuration = configuration.normalized
        do { try store.saveConfiguration(configuration) }
        catch { filterState = .failed("Не удалось сохранить настройки контроля") }
    }

    private func normalizedAddress(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
    }

    private func filterState(for error: Error) -> FilterState {
        guard let error = error as? EgressControlSystemController.ControllerError else {
            return .failed(error.localizedDescription)
        }
        switch error {
        case .missing: return .requiresInstallation
        case .unavailable, .commandFailed: return .failed(error.localizedDescription)
        }
    }
}

@MainActor
enum ProtectionPrompt {
    static func confirm(title: String, action: String, detail: String) -> Bool {
        let code = String(format: "%04d", Int.random(in: 0 ... 9999))
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = "\(detail) Введите код \(code), чтобы подтвердить действие."
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Отменить")
        alert.buttons.first?.hasDestructiveAction = true

        let field = NSTextField(string: "")
        field.placeholderString = "Код из 4 цифр"
        field.alignment = .center
        field.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 30)
        alert.accessoryView = field

        NSApplication.shared.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        guard ConfirmationCode.matches(field.stringValue, expected: code) else {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "Код не совпал"
            failure.informativeText = "Orbit Connect продолжает работать."
            failure.addButton(withTitle: "Готово")
            failure.runModal()
            return false
        }
        return true
    }
}
