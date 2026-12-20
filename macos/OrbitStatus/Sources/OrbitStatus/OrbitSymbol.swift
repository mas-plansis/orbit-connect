import SwiftUI

// Tabler Icons, MIT. See Resources/Tabler-LICENSE.txt.
enum OrbitSymbol: CaseIterable {
    case router, deviceDesktop, network, routeAltLeft, world, shieldCheck
    case arrowDown, arrowRight, route, x, handStop, help

    private var paths: [String] {
        switch self {
        case .router:
            return [
                "M3 15a2 2 0 0 1 2 -2h14a2 2 0 0 1 2 2v4a2 2 0 0 1 -2 2h-14a2 2 0 0 1 -2 -2l0 -4",
                "M17 17l0 .01",
                "M13 17l0 .01",
                "M15 13l0 -2",
                "M11.75 8.75a4 4 0 0 1 6.5 0",
                "M8.5 6.5a8 8 0 0 1 13 0",
            ]
        case .deviceDesktop:
            return [
                "M3 5a1 1 0 0 1 1 -1h16a1 1 0 0 1 1 1v10a1 1 0 0 1 -1 1h-16a1 1 0 0 1 -1 -1v-10",
                "M7 20h10",
                "M9 16v4",
                "M15 16v4",
            ]
        case .network:
            return [
                "M6 9a6 6 0 1 0 12 0a6 6 0 0 0 -12 0",
                "M12 3c1.333 .333 2 2.333 2 6s-.667 5.667 -2 6",
                "M12 3c-1.333 .333 -2 2.333 -2 6s.667 5.667 2 6",
                "M6 9h12",
                "M3 20h7",
                "M14 20h7",
                "M10 20a2 2 0 1 0 4 0a2 2 0 0 0 -4 0",
                "M12 15v3",
            ]
        case .routeAltLeft:
            return [
                "M8 3h-5v5",
                "M16 3h5v5",
                "M3 3l7.536 7.536a5 5 0 0 1 1.464 3.534v6.93",
                "M18 6.01v-.01",
                "M16 8.02v-.01",
                "M14 10v.01",
            ]
        case .world:
            return [
                "M3 12a9 9 0 1 0 18 0a9 9 0 0 0 -18 0",
                "M3.6 9h16.8",
                "M3.6 15h16.8",
                "M11.5 3a17 17 0 0 0 0 18",
                "M12.5 3a17 17 0 0 1 0 18",
            ]
        case .shieldCheck:
            return [
                "M11.46 20.846a12 12 0 0 1 -7.96 -14.846a12 12 0 0 0 8.5 -3a12 12 0 0 0 8.5 3a12 12 0 0 1 -.09 7.06",
                "M15 19l2 2l4 -4",
            ]
        case .arrowDown:
            return [
                "M12 5l0 14",
                "M18 13l-6 6",
                "M6 13l6 6",
            ]
        case .arrowRight:
            return [
                "M5 12l14 0",
                "M13 18l6 -6",
                "M13 6l6 6",
            ]
        case .route:
            return [
                "M3 19a2 2 0 1 0 4 0a2 2 0 0 0 -4 0",
                "M19 7a2 2 0 1 0 0 -4a2 2 0 0 0 0 4",
                "M11 19h5.5a3.5 3.5 0 0 0 0 -7h-8a3.5 3.5 0 0 1 0 -7h4.5",
            ]
        case .x:
            return [
                "M18 6l-12 12",
                "M6 6l12 12",
            ]
        case .handStop:
            return [
                "M8 13v-7.5a1.5 1.5 0 0 1 3 0v6.5",
                "M11 5.5v-2a1.5 1.5 0 1 1 3 0v8.5",
                "M14 5.5a1.5 1.5 0 0 1 3 0v6.5",
                "M17 7.5a1.5 1.5 0 0 1 3 0v8.5a6 6 0 0 1 -6 6h-2h.208a6 6 0 0 1 -5.012 -2.7a69.74 69.74 0 0 1 -.196 -.3c-.312 -.479 -1.407 -2.388 -3.286 -5.728a1.5 1.5 0 0 1 .536 -2.022a1.867 1.867 0 0 1 2.28 .28l1.47 1.47",
            ]
        case .help:
            return [
                "M3 12a9 9 0 1 0 18 0a9 9 0 1 0 -18 0",
                "M12 17l0 .01",
                "M12 13.5a1.5 1.5 0 0 1 1 -1.5a2.6 2.6 0 1 0 -3 -4",
            ]
        }
    }

    @MainActor
    private static let images: [OrbitSymbol: NSImage] = {
        var result: [OrbitSymbol: NSImage] = [:]
        for icon in allCases {
            let paths = icon.paths.map { #"<path d="\#($0)"/>"# }.joined()
            let stroke: Double
            switch icon {
            case .shieldCheck: stroke = 2.2
            case .deviceDesktop: stroke = 2
            case .router, .world: stroke = 1.7
            default: stroke = 1.8
            }
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="72" height="72" viewBox="0 0 24 24"
                 fill="none" stroke="black" stroke-width="\(stroke)" stroke-linecap="round" stroke-linejoin="round">
            \(paths)
            </svg>
            """
            result[icon] = NSImage(data: Data(svg.utf8))
        }
        return result
    }()

    @MainActor var image: NSImage? { Self.images[self] }

    @MainActor func icon(_ size: CGFloat) -> some View {
        Image(nsImage: image ?? NSImage())
            .renderingMode(.template)
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
