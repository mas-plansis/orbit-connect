import SwiftUI

private extension OrbitSymbol {
    static func routeSymbol(for role: String) -> OrbitSymbol {
        switch role {
        case "device": return .router
        case "primary": return .network
        case "static_exit": return .routeAltLeft
        case "blocked": return .handStop
        case "direct": return .arrowRight
        case "internet": return .world
        default: return .help
        }
    }
}

struct OrbitMenuRouteIcon: View {
    static let side: CGFloat = 36
    let role: String
    let confirmed: Bool
    let blocked: Bool
    @Environment(\.colorScheme) private var colorScheme

    private let navy = Color(red: 0.02, green: 0.04, blue: 0.10)
    private let emerald = Color(red: 0.43, green: 0.91, blue: 0.72)
    private var endpoint: Bool { role == "device" || role == "internet" }
    private var tint: Color {
        switch role {
        case "device", "internet":
            if blocked { return Color(red: 1, green: 0.64, blue: 0.69) }
            return confirmed ? emerald : Color(red: 0.65, green: 0.70, blue: 0.79)
        case "primary":
            return colorScheme == .dark
                ? Color(red: 21/255, green: 154/255, blue: 203/255)
                : Color(red: 50/255, green: 189/255, blue: 180/255)
        case "static_exit": return OrbitConnectTheme.lavender
        case "direct": return emerald
        case "blocked": return Color(red: 1, green: 0.64, blue: 0.69)
        default: return .white
        }
    }

    private var foreground: Color {
        if role == "static_exit" { return Color(red: 0.87, green: 0.84, blue: 1) }
        if endpoint && confirmed && !blocked { return OrbitConnectTheme.mint }
        return tint
    }

    var body: some View {
        let shape = endpoint ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 11))
        let primary = role == "primary"
        OrbitSymbol.routeSymbol(for: role).icon(20)
            .foregroundStyle(foreground)
            .frame(width: Self.side, height: Self.side)
            .background {
                // Recreate the dark route surface under the translucent Orbit tones.
                ZStack {
                    navy
                    if endpoint {
                        tint.opacity(0.10)
                        Circle().fill(tint.opacity(0.10))
                            .overlay(Circle().stroke(tint.opacity(0.15)))
                            .padding(4)
                        if role == "internet" && confirmed && !blocked {
                            Circle().stroke(tint.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                                .padding(2)
                        }
                    } else {
                        tint.opacity(primary ? 0.14 : 0.10)
                        LinearGradient(colors: [tint.opacity(primary ? 0.126 : 0.112), .clear],
                                       startPoint: .top, endPoint: .bottom)
                        tint.opacity(primary ? 0.20 : 0.15)
                    }
                }.clipShape(shape)
            }
            .overlay(shape.stroke(tint.opacity(endpoint ? 0.55 : (primary ? 0.30 : 0.25)))
                .padding(0.5))
            .overlay(alignment: .bottomTrailing) {
                if role == "device" || (primary && confirmed && !blocked) {
                    let badge = primary ? AnyShape(RoundedRectangle(cornerRadius: 5)) : AnyShape(Circle())
                    (primary ? OrbitSymbol.shieldCheck : .deviceDesktop).icon(11)
                        .foregroundStyle(navy)
                        .frame(width: 16, height: 16)
                        .background(primary ? Color(red: 0.20, green: 0.83, blue: 0.60) : tint, in: badge)
                        .overlay(badge.stroke(navy, lineWidth: 1.25))
                        .offset(x: 3, y: 3)
                }
            }
            .accessibilityHidden(true)
    }
}

struct OrbitRouteIcon: View {
    let role: String
    let tint: Color
    let size: CGFloat
    var confirmed = false

    var body: some View {
        let endpoint = role == "device" || role == "internet"
        let primary = role == "primary"
        let shape = endpoint ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: size * 0.3))
        let navy = Color(red: 0.008, green: 0.024, blue: 0.09)
        OrbitSymbol.routeSymbol(for: role).icon(size * (endpoint ? 0.41 : 0.5))
            .foregroundStyle(role == "static_exit" && tint == OrbitConnectTheme.lavender
                ? Color(red: 0.87, green: 0.84, blue: 1) : tint)
            .frame(width: size, height: size)
            .background(tint.opacity(endpoint ? 0.10 : (primary ? 0.20 : 0.15)), in: shape)
            .overlay(shape.stroke(tint.opacity(endpoint ? 0.55 : (primary ? 0.30 : 0.25)), lineWidth: endpoint ? 2 : 1))
            .background {
                if endpoint {
                    Circle().fill(tint.opacity(0.10))
                        .overlay(Circle().stroke(tint.opacity(0.15)))
                        .padding(size * 0.10)
                    if role == "internet" && confirmed {
                        Circle().stroke(tint.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .padding(size * 0.05)
                    }
                }
            }
            .shadow(color: tint.opacity(endpoint ? 0.18 : 0), radius: 14)
            .overlay(alignment: .bottomTrailing) {
                if role == "device" {
                    OrbitSymbol.deviceDesktop.icon(size * 0.21)
                        .foregroundStyle(navy)
                        .frame(width: size * 0.35, height: size * 0.35)
                        .background(tint, in: Circle())
                        .overlay(Circle().stroke(navy, lineWidth: 1.5))
                } else if primary && confirmed {
                    let green = Color(red: 0.20, green: 0.83, blue: 0.60)
                    OrbitSymbol.shieldCheck.icon(size * 0.4)
                        .foregroundStyle(navy)
                        .frame(width: size * 0.6, height: size * 0.6)
                        .background(green, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(OrbitConnectTheme.mint.opacity(0.5)))
                        .shadow(color: green.opacity(0.45), radius: 8)
                        .offset(x: size * 0.2, y: size * 0.2)
                }
            }
            .accessibilityHidden(true)
    }
}

struct OrbitRouteSchemeNode: Identifiable {
    let id: String
    let title: String
    let details: [String]
    let role: String
    let tint: Color
    var protocolName = ""
    var number: Int?
}

extension OrbitStatusModel {
    var displayedRouteSteps: [ClientRouteStep] {
        if let steps = status?.routeSteps, !steps.isEmpty {
            return steps
        }
        return (status?.chain ?? []).enumerated().map { index, label in
            let role: String
            if index == 0 {
                role = "device"
            } else if label == "Интернет" {
                role = "internet"
            } else if label == "Напрямую" {
                role = "direct"
            } else {
                role = "primary"
            }
            return ClientRouteStep(
                role: role,
                label: label,
                server: nil,
                protocol: nil,
                ip: nil,
                countryCode: nil
            )
        }
    }

    var controlRouteNodes: [OrbitRouteSchemeNode] {
        let routeSteps = displayedRouteSteps.filter {
            $0.role != "device" && $0.role != "internet"
        }

        if !routeSteps.isEmpty {
            return routeSteps.enumerated().map { index, step in
                let server = step.server?.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ) ?? ""
                let routeProtocol = step.protocol?.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ) ?? ""
                let ip = step.ip?.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ) ?? ""
                var details: [String] = []
                if !routeProtocol.isEmpty {
                    details.append("Протокол  \(routeProtocol)")
                }
                if !ip.isEmpty {
                    details.append(
                        step.role == "static_exit"
                            ? "Финальный IP  \(ip)"
                            : "IP выхода шага  \(ip)"
                    )
                }
                if details.isEmpty {
                    details.append(step.label)
                }

                return OrbitRouteSchemeNode(
                    id: "\(step.role)-\(index)",
                    title: server.isEmpty ? step.label : server,
                    details: details,
                    role: step.role,
                    tint: routeTint(for: step.role),
                    protocolName: routeProtocol.uppercased(), number: index + 2
                )
            }
        }

        let finalAddress = egressControl.configuration.expectedFinalAddresses.first
        return [
            OrbitRouteSchemeNode(
                id: "static-exit",
                title: finalAddress ?? "Статический выход",
                details: [
                    "Доверенный адрес из настроек",
                    egressControl.granted == nil ? "Текущий выход не подтверждён" : "Выход подтверждён",
                ],
                role: "static_exit",
                tint: egressControl.snapshot.state == .blocked
                    ? .red
                    : OrbitConnectTheme.lavender
            ),
        ]
    }

    private func routeTint(for role: String) -> Color {
        switch role {
        case "static_exit": return OrbitConnectTheme.lavender
        case "direct": return .green
        case "blocked": return .red
        default: return OrbitConnectTheme.accent
        }
    }
}

struct OrbitRouteSchemeView: View {
    let nodes: [OrbitRouteSchemeNode]
    let isBlocked: Bool
    var confirmed = false

    private let panel = Color(red: 0.018, green: 0.035, blue: 0.094)
    private let panelInk = Color(red: 0.91, green: 0.94, blue: 0.98)
    private let panelMuted = Color(red: 0.55, green: 0.60, blue: 0.70)
    private let panelBorder = Color.white.opacity(0.14)

    private var routeTint: Color {
        if isBlocked { return .red }
        return confirmed ? OrbitConnectTheme.mint : panelMuted
    }

    struct TileLayout: Layout {
        static let minimum: CGFloat = 190

        static func preferredHeight(width: CGFloat) -> CGFloat {
            min(width * 9 / 16, 200)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let proposed = proposal.width ?? Self.minimum
            let width = proposed.isFinite ? max(Self.minimum, proposed) : 10000
            let content = subviews[0].sizeThatFits(.init(width: width, height: nil))
            return CGSize(width: width, height: max(content.height, Self.preferredHeight(width: width)))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            horizontalRouteContent
                .frame(minWidth: horizontalMinimumWidth, idealWidth: horizontalMinimumWidth, maxWidth: .infinity)
            verticalRouteContent(dense: true)
        }
    }

    private let endpointDiameter: CGFloat = 56
    private let connectorWidth: CGFloat = 28
    private let horizontalInset: CGFloat = 12

    private var horizontalMinimumWidth: CGFloat {
        let count = CGFloat(max(nodes.count, 1))
        return 2 * (horizontalInset + endpointDiameter) + (count + 1) * connectorWidth
            + count * TileLayout.minimum
    }

    private var horizontalRouteContent: some View {
        VStack(alignment: .leading, spacing: 24) {
            routeHeader(dense: false)

            HStack(spacing: 0) {
                endpoint(role: "device", title: "Устройство", dense: false)
                horizontalConnector

                if nodes.isEmpty {
                    emptyRouteTile(
                        dense: false,
                        fillsWidth: false,
                        horizontal: true
                    )
                    horizontalConnector
                } else {
                    ForEach(nodes) { node in
                        routeTile(node)
                        horizontalConnector
                    }
                }

                endpoint(role: "internet", title: "Интернет", dense: false)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 20)
        .routePanel(
            panel: panel,
            border: panelBorder,
            cornerRadius: 22
        )
    }

    private func verticalRouteContent(dense: Bool) -> some View {
        VStack(alignment: .leading, spacing: dense ? 16 : 22) {
            routeHeader(dense: dense)

            VStack(spacing: 0) {
                endpoint(role: "device", title: "Устройство", dense: dense)
                verticalConnector(dense: dense)

                if nodes.isEmpty {
                    emptyRouteTile(
                        dense: dense,
                        fillsWidth: true,
                        horizontal: false
                    )
                    verticalConnector(dense: dense)
                } else {
                    ForEach(nodes) { node in
                        routeTile(node)
                            .frame(maxWidth: 420)
                        verticalConnector(dense: dense)
                    }
                }

                endpoint(role: "internet", title: "Интернет", dense: dense)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(dense ? 14 : 22)
        .routePanel(
            panel: panel,
            border: panelBorder,
            cornerRadius: dense ? 16 : 20
        )
    }

    private func routeHeader(dense: Bool) -> some View {
        Group {
            if dense {
                VStack(alignment: .leading, spacing: 10) {
                    routeHeading(dense: true)
                    statusCapsule(dense: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        routeHeading(dense: false)
                        Spacer(minLength: 16)
                        statusCapsule(dense: false)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        routeHeading(dense: false)
                        statusCapsule(dense: false)
                    }
                }
            }
        }
    }

    private func routeHeading(dense: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("СХЕМА МАРШРУТА")
                .font(.system(size: dense ? 11 : 12, weight: .bold))
                .foregroundStyle(panelMuted)
                .tracking(1.5)
            Text(
                confirmed && !isBlocked ? "Трафик последовательно проходит все узлы" : "Последние данные о маршруте"
            )
            .font(.system(size: dense ? 13 : 15, weight: .medium))
            .foregroundStyle(panelInk.opacity(0.76))
            .lineLimit(2)
        }
    }

    private var routeStatus: String {
        if isBlocked { return "Маршрут остановлен" }
        guard confirmed else { return "Выход не подтверждён" }
        let count = nodes.count + 2
        let unit = (2...4).contains(count) ? "узла" : "узлов"
        return "Активный маршрут · \(count) \(unit)"
    }

    private func statusCapsule(dense: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(routeTint)
                .frame(width: 8, height: 8)
                .shadow(color: routeTint.opacity(0.8), radius: 5)
            Text(routeStatus)
            .font(.system(size: dense ? 11 : 12, weight: .semibold))
            .foregroundStyle(panelInk.opacity(0.8))
        }
        .padding(.horizontal, dense ? 11 : 13)
        .padding(.vertical, dense ? 7 : 8)
        .background(Color.black.opacity(0.2), in: Capsule())
        .overlay(Capsule().stroke(panelBorder))
        .fixedSize(horizontal: true, vertical: false)
    }

    private func routeTile(_ node: OrbitRouteSchemeNode) -> some View {
        TileLayout {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    nodeIcon(node)
                    Spacer(minLength: 0)
                    nodeStateBadge(node)
                }
                nodeHeading(node)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(node.details.prefix(3), id: \.self) { detail in
                        Text(detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(detail.contains("IP ") && confirmed && !isBlocked
                                ? OrbitConnectTheme.mint : panelInk.opacity(0.74))
                            .lineLimit(2)
                            .help(detail)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(panelBorder))
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(minWidth: TileLayout.minimum, maxWidth: .infinity)
        .routeSurface(node)
    }

    private func nodeIcon(_ node: OrbitRouteSchemeNode) -> some View {
        OrbitRouteIcon(role: node.role, tint: node.tint, size: 40, confirmed: confirmed && !isBlocked)
    }

    private func nodeHeading(_ node: OrbitRouteSchemeNode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(node.title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(panelInk)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(node.title)
            Text(nodeSubtitle(node))
                .font(.system(size: 11))
                .foregroundStyle(panelMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func nodeStateBadge(_ node: OrbitRouteSchemeNode) -> some View {
        HStack(spacing: 5) {
            if !node.protocolName.isEmpty {
                Text(node.protocolName).lineLimit(1)
                    .foregroundStyle(Color(red: 0.67, green: 0.89, blue: 0.96))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(Color.cyan.opacity(0.12), in: Capsule())
                    .overlay(Capsule().stroke(Color.cyan.opacity(0.3)))
            }
            if let number = node.number {
                Text(String(number)).foregroundStyle(panelInk.opacity(0.72))
                    .frame(width: 21, height: 21).background(.black.opacity(0.22), in: Circle())
                    .overlay(Circle().stroke(panelBorder))
            }
        }
        .font(.system(size: 9, weight: .bold))
    }

    private func nodeSubtitle(_ node: OrbitRouteSchemeNode) -> String {
        if node.role == "blocked" { return "Заблокировано" }
        if node.role == "static_exit" {
            return "Статический выход"
        }
        if node.role == "direct" {
            return "Прямое подключение"
        }
        return "Основной выход"
    }

    private func emptyRouteTile(
        dense: Bool,
        fillsWidth: Bool,
        horizontal: Bool
    ) -> some View {
        Text("Маршрут не определён")
            .font(.system(size: dense ? 13 : 14, weight: .medium))
            .foregroundStyle(panelMuted)
            .frame(
                minWidth: horizontal ? 174 : nil,
                maxWidth: horizontal ? .infinity : (fillsWidth ? 620 : 330),
                minHeight: dense ? 128 : 154
            )
            .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(panelBorder))
    }

    private func endpoint(role: String, title: String, dense: Bool) -> some View {
        let titleView = Text(title)
            .font(.system(size: dense ? 10 : 11, weight: .medium))
            .foregroundStyle(panelMuted)
            .fixedSize()
        return Group {
            if dense {
                VStack(spacing: 6) {
                    OrbitRouteIcon(role: role, tint: routeTint, size: 60, confirmed: confirmed)
                    titleView
                }
            } else {
                OrbitRouteIcon(role: role, tint: routeTint, size: endpointDiameter, confirmed: confirmed)
                    .overlay(alignment: .top) {
                        titleView.offset(y: endpointDiameter + 9)
                    }
            }
        }
    }

    private var connectorTint: Color {
        confirmed && !isBlocked ? OrbitConnectTheme.accent : routeTint
    }

    private var horizontalConnector: some View {
        ZStack {
            HStack(spacing: 24) {
                Rectangle()
                Rectangle()
            }
            .foregroundStyle(connectorTint.opacity(0.5))
            .frame(height: 1)
            connectorIcon(isBlocked ? .x : .arrowRight)
        }
        .frame(width: connectorWidth)
    }

    private func verticalConnector(dense: Bool) -> some View {
        ZStack {
            Rectangle()
                .fill(connectorTint.opacity(0.5))
                .frame(width: 1)
            connectorIcon(isBlocked ? .x : .arrowDown)
        }
        .frame(width: 28, height: dense ? 36 : 44)
    }

    private func connectorIcon(_ symbol: OrbitSymbol) -> some View {
        symbol.icon(14)
            .foregroundStyle(connectorTint)
            .frame(width: 24, height: 24)
            .background(connectorTint.opacity(0.12), in: Circle())
            .overlay(Circle().stroke(connectorTint.opacity(0.4)))
    }
}

private extension View {
    func routeSurface(_ node: OrbitRouteSchemeNode) -> some View {
        let primary = node.role == "primary"
        let shape = RoundedRectangle(cornerRadius: 16)
        return background {
            ZStack(alignment: .top) {
                node.tint.opacity(primary ? 0.14 : 0.10)
                LinearGradient(colors: [node.tint.opacity(primary ? 0.126 : 0.112), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 64)
            }.clipShape(shape)
        }
        .overlay(shape.stroke(node.tint.opacity(primary ? 0.55 : 0.40)))
    }

    func routePanel(
        panel: Color,
        border: Color,
        cornerRadius: CGFloat
    ) -> some View {
        background {
            ZStack {
                panel
                RadialGradient(
                    colors: [OrbitConnectTheme.accent.opacity(0.095), .clear],
                    center: .top,
                    startRadius: 10,
                    endRadius: 280
                )
                OrbitRouteGrid()
                    .stroke(Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.031), lineWidth: 1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(border, lineWidth: 1)
        }
    }
}

private struct OrbitRouteGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let step: CGFloat = 28

        for x in stride(from: CGFloat.zero, through: rect.width, by: step) {
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: rect.height))
        }
        for y in stride(from: CGFloat.zero, through: rect.height, by: step) {
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: rect.width, y: y))
        }
        return path
    }
}
