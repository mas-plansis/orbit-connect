import AppKit
import OrbitConnectAgentProtocol
import SwiftUI
import XCTest

@testable import OrbitStatus

@MainActor
final class EgressControlScreenshotTests: XCTestCase {
    func testReducedRouteTileProportions() {
        typealias Tile = OrbitRouteSchemeView.TileLayout
        for width in stride(from: Tile.minimum, through: 600, by: 1) {
            let height = Tile.preferredHeight(width: width)
            XCTAssertLessThan(height, width)
            if width <= 344 {
                XCTAssertEqual(height * 16, width * 9, accuracy: 0.001)
            }
        }
    }

    func testOriginalSymbolsAndCountryFlags() {
        for symbol in OrbitSymbol.allCases {
            XCTAssertNotNil(symbol.image, "Missing Tabler icon: \(symbol)")
        }
        XCTAssertEqual(OrbitStatusModel.flag(for: " de "), "🇩🇪")
        XCTAssertEqual(OrbitStatusModel.flag(for: "JP"), "🇯🇵")
        for code in [nil, "", "XX", "DEU", "00", "ДЕ"] {
            XCTAssertNil(OrbitStatusModel.flag(for: code))
        }
    }

    func testThemeChangesReachExistingWindowsAndReturnToSystem() {
        let app = NSApplication.shared
        let previous = app.appearance
        defer { app.appearance = previous }
        let window = NSWindow(contentViewController: NSHostingController(rootView: Text("Connect")))
        for mode in [OrbitAppearanceMode.dark, .light, .dark, .system] {
            mode.apply(to: app)
            let expected = mode == .dark ? NSAppearance.Name.darkAqua : .aqua
            if mode == .system {
                XCTAssertNil(app.appearance)
                XCTAssertEqual(window.effectiveAppearance.name, app.effectiveAppearance.name)
            } else {
                XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), expected)
            }
        }
    }

    private struct ScreenProfile {
        let name: String
        let size: CGSize
    }

    private let profiles = [
        ScreenProfile(name: "wide", size: CGSize(width: 1_180, height: 760)),
        ScreenProfile(name: "medium", size: CGSize(width: 920, height: 720)),
        ScreenProfile(name: "narrow", size: CGSize(width: 760, height: 720)),
        ScreenProfile(name: "minimum", size: CGSize(width: 760, height: 620)),
        ScreenProfile(name: "short", size: CGSize(width: 1_180, height: 620)),
        ScreenProfile(name: "tall", size: CGSize(width: 760, height: 1_024)),
    ]

    func testSettingsScreens() throws {
        guard let outputPath = ProcessInfo.processInfo.environment[
            "ORBIT_CONNECT_SCREENSHOT_DIR"
        ], !outputPath.isEmpty else {
            throw XCTSkip(
                "Set ORBIT_CONNECT_SCREENSHOT_DIR to capture UI screenshots"
            )
        }

        let outputURL = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputURL,
            withIntermediateDirectories: true
        )

        let model = OrbitStatusModel(isDemo: true)
        let panel = try XCTUnwrap(TunnelServer(address: "10.0.4.2", port: 3123, transport: .tcp))
        model.egressControl.setPanel(panel)
        model.egressControl.updateHome(HomeRouter(endpoint: panel, fingerprint: "demo"))
        model.egressControl.loadDevelopmentDemo(force: true)
        for profile in profiles {
            try capture(model: model, section: .control, initiallyExpandedApplicationIDs: [],
                profile: ScreenProfile(name: "trusted-" + profile.name, size: profile.size),
                colorScheme: .light, appearance: .aqua, outputURL: outputURL)
            try capture(model: model, section: .control, initiallyExpandedApplicationIDs: [],
                profile: ScreenProfile(name: "trusted-" + profile.name, size: profile.size),
                colorScheme: .dark, appearance: .darkAqua, outputURL: outputURL)
        }
        model.egressControl.invalidate(reason: "Проверяем внешний IP через Orbit")
        XCTAssertNotNil(model.homeExitSummary)
        model.egressControl.offerRules(OrbitRules(
            direct: [.init(name: "Example", entries: ["192.0.2.1"])],
            blocked: [.init(name: "Blocked", entries: ["203.0.113.1"])], skipped: 2))
        let sections: [SettingsSection] = [
            .control,
            .routing,
            .application,
        ]
        let applicationWithEvents = model.egressControl.configuration.applications
            .first { application in
                model.egressControl.flowEvents.contains { event in
                    event.applicationIdentifier == application.bundleIdentifier
                        || event.applicationIdentifier.hasPrefix(
                            application.bundleIdentifier + "."
                        )
                }
            }

        for profile in profiles {
            for section in sections {
                try capture(
                    model: model,
                    section: section,
                    initiallyExpandedApplicationIDs: Set(
                        [applicationWithEvents?.id].compactMap { $0 }
                    ),
                    profile: profile,
                    colorScheme: .light,
                    appearance: .aqua,
                    outputURL: outputURL
                )
                try capture(
                    model: model,
                    section: section,
                    initiallyExpandedApplicationIDs: Set(
                        [applicationWithEvents?.id].compactMap { $0 }
                    ),
                    profile: profile,
                    colorScheme: .dark,
                    appearance: .darkAqua,
                    outputURL: outputURL
                )
            }
        }
    }

    func testRoutingEditors() throws {
        guard OrbitRuntime.isDemo, let path = ProcessInfo.processInfo.environment["ORBIT_CONNECT_SCREENSHOT_DIR"]
        else { throw XCTSkip("Requires isolated screenshot profile") }
        let model = OrbitStatusModel(isDemo: true)
        for action in [RoutingAction.direct, .blocked] {
            for theme in [ColorScheme.light, .dark] {
                let view = NSHostingView(rootView: RoutingEditor(control: model.egressControl, action: action, expandFirstGroup: true)
                    .environment(\.colorScheme, theme))
                view.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
                view.frame = CGRect(x: 0, y: 0, width: 620, height: 580)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("routing-\(action.rawValue)-\(theme).png"))
            }
        }
    }

    func testApplicationPickerScreen() throws {
        guard let outputPath = ProcessInfo.processInfo.environment[
            "ORBIT_CONNECT_SCREENSHOT_DIR"
        ], !outputPath.isEmpty else {
            throw XCTSkip(
                "Set ORBIT_CONNECT_SCREENSHOT_DIR to capture UI screenshots"
            )
        }

        let outputURL = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputURL,
            withIntermediateDirectories: true
        )

        let model = OrbitStatusModel(isDemo: true)
        let applications = ApplicationCatalog.load(
            configuredApplications: model.egressControl.configuration.applications,
            observedApplicationIdentifiers: model.egressControl.flowEvents.map(
                \.applicationIdentifier
            )
        )
        let applicationWithEvents = applications.first { application in
            model.egressControl.flowEvents.contains { event in
                event.applicationIdentifier == application.bundleIdentifier
                    || event.applicationIdentifier.hasPrefix(
                        application.bundleIdentifier + "."
                    )
            }
        }
        let applicationWithoutEvents = applications.first { application in
            !model.egressControl.flowEvents.contains { event in
                event.applicationIdentifier == application.bundleIdentifier
                    || event.applicationIdentifier.hasPrefix(
                        application.bundleIdentifier + "."
                    )
            }
        }

        for profile in [
            ScreenProfile(name: "wide", size: CGSize(width: 680, height: 640)),
            ScreenProfile(name: "narrow", size: CGSize(width: 620, height: 640)),
        ] {
            try captureApplicationPicker(
                model: model,
                applications: applications,
                expandedIdentifier: applicationWithEvents?.bundleIdentifier
                    ?? applications.first?.bundleIdentifier,
                search: applicationWithEvents?.displayName ?? "",
                profile: profile,
                colorScheme: .light,
                appearance: .aqua,
                outputURL: outputURL
            )
            try captureApplicationPicker(
                model: model,
                applications: applications,
                expandedIdentifier: applicationWithEvents?.bundleIdentifier
                    ?? applications.first?.bundleIdentifier,
                search: applicationWithEvents?.displayName ?? "",
                profile: profile,
                colorScheme: .dark,
                appearance: .darkAqua,
                outputURL: outputURL
            )
        }

        if let applicationWithoutEvents {
            for profile in [
                ScreenProfile(
                    name: "empty-wide",
                    size: CGSize(width: 680, height: 640)
                ),
                ScreenProfile(
                    name: "empty-narrow",
                    size: CGSize(width: 620, height: 640)
                ),
            ] {
                try captureApplicationPicker(
                    model: model,
                    applications: applications,
                    expandedIdentifier: applicationWithoutEvents.bundleIdentifier,
                    search: applicationWithoutEvents.displayName,
                    profile: profile,
                    colorScheme: .light,
                    appearance: .aqua,
                    outputURL: outputURL
                )
            }
        }
    }

    func testConnectMainScreen() throws {
        guard let outputPath = ProcessInfo.processInfo.environment[
            "ORBIT_CONNECT_SCREENSHOT_DIR"
        ], !outputPath.isEmpty else {
            throw XCTSkip(
                "Set ORBIT_CONNECT_SCREENSHOT_DIR to capture UI screenshots"
            )
        }

        let outputURL = URL(fileURLWithPath: outputPath, isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputURL,
            withIntermediateDirectories: true
        )

        let model = OrbitStatusModel(isDemo: true)
        let panel = try XCTUnwrap(TunnelServer(address: "10.0.4.2", port: 3123, transport: .tcp))
        model.egressControl.setPanel(panel)
        model.egressControl.updateHome(HomeRouter(endpoint: panel, fingerprint: "demo"))
        model.egressControl.loadDevelopmentDemo(force: true)
        XCTAssertNotNil(model.homeExitSummary)
        try captureConnectMainScreen(
            model: model,
            colorScheme: .light,
            appearance: .aqua,
            outputURL: outputURL
        )
        try captureConnectMainScreen(
            model: model,
            colorScheme: .dark,
            appearance: .darkAqua,
            outputURL: outputURL
        )
    }

    #if DEBUG
    func testAlternativeRouteScreens() throws {
        guard OrbitRuntime.isDemo, let path = ProcessInfo.processInfo.environment["ORBIT_CONNECT_SCREENSHOT_DIR"],
              !path.isEmpty else { throw XCTSkip("Requires isolated screenshot profile") }
        let vpn = try XCTUnwrap(RouteIdentity(name: "utun4", index: 8, source: "192.0.2.1"))
        for active in [false, true] {
            let model = OrbitStatusModel(isDemo: true)
            model.egressControl.previewAlternative(vpn, active: active)
            XCTAssertEqual(model.state.color, .systemOrange)
            XCTAssertEqual(model.egressControl.alternativeActive, active)
            XCTAssertEqual(StatusIconRenderer.image(state: model.state).size.width, 22)
            let folder = URL(fileURLWithPath: path).appendingPathComponent(active ? "active" : "pending")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for scheme in [ColorScheme.light, .dark] {
                try captureConnectMainScreen(model: model, colorScheme: scheme,
                    appearance: scheme == .light ? .aqua : .darkAqua, outputURL: folder)
            }
        }
    }
    #endif

    private func capture(
        model: OrbitStatusModel,
        section: SettingsSection,
        initiallyExpandedApplicationIDs: Set<UUID>,
        profile: ScreenProfile,
        colorScheme: ColorScheme,
        appearance: NSAppearance.Name,
        outputURL: URL
    ) throws {
        let rootView = EgressControlSettingsView(
            model: model,
            initialSection: section,
            initiallyExpandedApplicationIDs: initiallyExpandedApplicationIDs
        )
        .environment(\.colorScheme, colorScheme)
        .frame(width: profile.size.width, height: profile.size.height)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.frame = CGRect(origin: .zero, size: profile.size)
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        guard let representation = hostingView.bitmapImageRepForCachingDisplay(
            in: hostingView.bounds
        ) else {
            XCTFail("Unable to create screenshot buffer")
            return
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: representation)

        guard let data = representation.representation(
            using: .png,
            properties: [:]
        ) else {
            XCTFail("Unable to encode screenshot")
            return
        }

        let theme = colorScheme == .dark ? "dark" : "light"
        let fileURL = outputURL.appendingPathComponent(
            "settings-\(section.rawValue)-\(profile.name)-\(theme).png"
        )
        try data.write(to: fileURL, options: .atomic)
    }

    private func captureApplicationPicker(
        model: OrbitStatusModel,
        applications: [InstalledApplication],
        expandedIdentifier: String?,
        search: String,
        profile: ScreenProfile,
        colorScheme: ColorScheme,
        appearance: NSAppearance.Name,
        outputURL: URL
    ) throws {
        let size = profile.size
        let rootView = ApplicationPickerView(
            control: model.egressControl,
            initialApplications: applications,
            initialExpandedIdentifiers: Set([expandedIdentifier].compactMap { $0 }),
            initialSearch: search,
            close: {}
        )
        .environment(\.colorScheme, colorScheme)
        .frame(width: size.width, height: size.height)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        guard let representation = hostingView.bitmapImageRepForCachingDisplay(
            in: hostingView.bounds
        ) else {
            XCTFail("Unable to create application picker screenshot buffer")
            return
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: representation)

        guard let data = representation.representation(
            using: .png,
            properties: [:]
        ) else {
            XCTFail("Unable to encode application picker screenshot")
            return
        }

        let theme = colorScheme == .dark ? "dark" : "light"
        let fileURL = outputURL.appendingPathComponent(
            "application-picker-\(profile.name)-\(theme).png"
        )
        try data.write(to: fileURL, options: .atomic)
    }

    private func captureConnectMainScreen(
        model: OrbitStatusModel,
        colorScheme: ColorScheme,
        appearance: NSAppearance.Name,
        outputURL: URL
    ) throws {
        if let appIcon = NSImage(contentsOf: appIconURL) {
            NSApplication.shared.applicationIconImage = appIcon
        }
        let rootView = ContentView(model: model)
            .environment(\.colorScheme, colorScheme)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.frame = CGRect(
            origin: .zero,
            size: CGSize(width: 400, height: 1)
        )
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        hostingView.frame = CGRect(
            origin: .zero,
            size: CGSize(width: 400, height: fittingSize.height)
        )
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        guard let representation = hostingView.bitmapImageRepForCachingDisplay(
            in: hostingView.bounds
        ) else {
            XCTFail("Unable to create main screen screenshot buffer")
            return
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: representation)

        guard let data = representation.representation(
            using: .png,
            properties: [:]
        ) else {
            XCTFail("Unable to encode main screen screenshot")
            return
        }

        let theme = colorScheme == .dark ? "dark" : "light"
        let fileURL = outputURL.appendingPathComponent(
            "connect-main-\(theme).png"
        )
        try data.write(to: fileURL, options: .atomic)
    }

    private var appIconURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/AppIcon.icns")
    }
}
