import Foundation
import ServiceManagement

enum AutostartManager {
    private static let configuredKey = "orbitConnect.autostartConfigured"

    static func protectsRestart(controlEnabled: Bool, status: SMAppService.Status) -> Bool {
        controlEnabled && status == .enabled
    }

    static var isEnabled: Bool {
        !OrbitRuntime.isDevelopment && SMAppService.mainApp.status == .enabled
    }

    static func protectsRestart(controlEnabled: Bool) -> Bool {
        !OrbitRuntime.isDevelopment && protectsRestart(controlEnabled: controlEnabled, status: SMAppService.mainApp.status)
    }

    static var needsApproval: Bool {
        !OrbitRuntime.isDevelopment && SMAppService.mainApp.status == .requiresApproval
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func enableByDefaultIfNeeded(required: Bool) {
        guard !OrbitRuntime.isDevelopment, !needsApproval, !isEnabled else { return }
        guard required || !OrbitRuntime.defaults.bool(forKey: configuredKey) else { return }
        try? setEnabled(true)
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard !OrbitRuntime.isDevelopment else { return }
        if enabled {
            if !isEnabled && !needsApproval { try SMAppService.mainApp.register() }
        } else if SMAppService.mainApp.status != .notRegistered {
            try SMAppService.mainApp.unregister()
        }
        OrbitRuntime.defaults.set(true, forKey: configuredKey)
    }
}
