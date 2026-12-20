import AppKit
import SwiftUI

enum OrbitAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "orbit-connect-appearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Как в системе"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }


    static var saved: Self {
        Self(rawValue: OrbitRuntime.defaults.string(forKey: storageKey) ?? "") ?? .system
    }

    @MainActor
    func apply(to application: NSApplication) {
        switch self {
        case .system: application.appearance = nil
        case .light: application.appearance = NSAppearance(named: .aqua)
        case .dark: application.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

enum OrbitConnectTheme {
    static let accent = Color(red: 0.16, green: 0.73, blue: 0.70)
    static let mint = Color(red: 0.61, green: 0.96, blue: 0.82)
    static let lavender = Color(red: 0.71, green: 0.66, blue: 0.98)
    static let connectionBackground = LinearGradient(
        colors: [Color(red: 0.12, green: 0.16, blue: 0.23), Color(red: 0.01, green: 0.025, blue: 0.09)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let canvas = dynamicColor(
        light: NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1),
        dark: NSColor(srgbRed: 0.025, green: 0.045, blue: 0.10, alpha: 1)
    )
    static let sidebar = dynamicColor(
        light: NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1),
        dark: NSColor(srgbRed: 0.06, green: 0.09, blue: 0.16, alpha: 1)
    )
    static let border = dynamicColor(
        light: NSColor(srgbRed: 0.87, green: 0.90, blue: 0.94, alpha: 1),
        dark: NSColor(srgbRed: 0.18, green: 0.23, blue: 0.30, alpha: 1)
    )
    static let ink = Color(nsColor: .labelColor)
    static let card = dynamicColor(
        light: .white,
        dark: NSColor(srgbRed: 0.09, green: 0.12, blue: 0.20, alpha: 1)
    )

    static let titleFont = Font.system(size: 16, weight: .regular)
    static let bodyFont = Font.system(size: 14, weight: .regular)
    static let compactFont = Font.system(size: 13, weight: .regular)
    static let captionFont = Font.system(size: 12, weight: .regular)
    static let sectionFont = Font.system(size: 11, weight: .medium)

    private static func dynamicColor(light: NSColor, dark: NSColor) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            }
        )
    }
}
