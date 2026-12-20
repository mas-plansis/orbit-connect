import SwiftUI

struct ContentView: View {
    @ObservedObject var model: OrbitStatusModel
    @State private var confirmingStaticExitDisable = false

    private let accent = OrbitConnectTheme.accent
    private let canvas = OrbitConnectTheme.canvas
    private let border = OrbitConnectTheme.border
    private let ink = OrbitConnectTheme.ink

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.egressControl.alternative {
                AlternativeRouteView(control: model.egressControl)
            } else if model.isPaired {
                status
            } else {
                pairing
            }
            if model.panelPaused && !model.egressControl.alternative {
                Text("Ожидаем доступ к локальной панели Orbit")
                    .font(OrbitConnectTheme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !model.errorMessage.isEmpty && !model.egressControl.alternative {
                Label(model.errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(OrbitConnectTheme.captionFont)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(16)
        .background(canvas)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: appIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 42, height: 42)
                Circle()
                    .fill(Color(nsColor: model.state.color))
                    .frame(width: 11, height: 11)
                    .overlay(Circle().stroke(.white, lineWidth: 2))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text("Orbit Connect")
                        .font(OrbitConnectTheme.titleFont)
                        .foregroundStyle(ink)
                    Text(OrbitRuntime.isDemo ? "Демо" : "v\(model.currentVersion)")
                        .font(OrbitConnectTheme.captionFont)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(canvas, in: Capsule())
                }
                Text(model.isPaired ? (model.status?.device ?? model.pairedDevice) : "Устройство не связано")
                    .font(OrbitConnectTheme.compactFont)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
        .background(OrbitConnectTheme.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(border))
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Связать с Orbit", systemImage: "link")
                .font(OrbitConnectTheme.bodyFont)
                .foregroundStyle(ink)
            Text("В разделе «Устройства» выберите компьютер, откройте «Связь с приложением» и нажмите «Создать ключ».")
                .font(OrbitConnectTheme.compactFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PairingKeyField(text: $model.pairingKey) {
                guard !model.loading,
                      !model.pairingKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return }
                model.pair()
            }
            Button {
                model.pair()
            } label: {
                Text("Подключить")
                    .font(OrbitConnectTheme.bodyFont)
            }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(model.loading || model.pairingKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .orbitCard(border: border)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.egressControl.isEnabled && model.state == .blocked {
                VStack(alignment: .leading, spacing: 6) {
                    Label(model.egressControl.statusTitle, systemImage: "lock.shield")
                        .foregroundStyle(.red)
                    Text(model.egressControl.statusDetail)
                        .font(OrbitConnectTheme.compactFont)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .orbitCard(border: border)
            }
            if model.status?.trafficBlocked == true {
                staticExitProtection
            }

            compactSummary

            let routeSteps = model.displayedRouteSteps
            if !routeSteps.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        OrbitSymbol.route.icon(18).foregroundStyle(accent)
                        Text("Маршрут")
                            .font(OrbitConnectTheme.bodyFont)
                            .foregroundStyle(ink)

                        Spacer()

                        HStack(spacing: 5) {
                            Circle()
                                .fill(model.routeBlocked ? Color.red : accent)
                                .frame(width: 7, height: 7)
                            Text(model.routeBlocked ? "Остановлен" : "\(routeSteps.count) узла")
                                .font(OrbitConnectTheme.captionFont)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(routeSteps.enumerated()), id: \.offset) { index, step in
                            compactRouteRow(step)
                            if index < routeSteps.count - 1 {
                                (model.routeBlocked ? OrbitSymbol.x : .arrowDown).icon(16)
                                    .foregroundStyle(model.routeBlocked ? Color.red : accent)
                                    .frame(width: OrbitMenuRouteIcon.side, height: 16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .orbitCard(border: border)
            }

            if model.status?.macChanged == true {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Wi-Fi адрес устройства изменился", systemImage: "wifi.exclamationmark")
                        .font(OrbitConnectTheme.bodyFont)
                    Text("Orbit автоматически переносит постоянный адрес и правило со старой записи на текущую.")
                        .font(OrbitConnectTheme.compactFont)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.24)))
            }

        }
    }

    private var staticExitProtection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Трафик приостановлен", systemImage: "exclamationmark.shield.fill")
                .font(OrbitConnectTheme.bodyFont)
                .foregroundStyle(.red)
            Text(model.status?.staticExitError ?? model.status?.statusDetail ?? "Статический выход не прошёл проверку")
                .font(OrbitConnectTheme.compactFont)
                .foregroundStyle(ink)
                .fixedSize(horizontal: false, vertical: true)
            Text("Прямые и локальные правила Orbit продолжают работать. Остальной трафик возобновится только после восстановления статического выхода.")
                .font(OrbitConnectTheme.captionFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Проверить снова") {
                    model.retryStaticExit()
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(model.loading)

                Button("Открыть Orbit") {
                    model.openOrbit(path: "/servers")
                }
                .buttonStyle(.bordered)
            }
            Button("Отключить статический выход") {
                confirmingStaticExitDisable = true
            }
            .buttonStyle(.plain)
            .font(OrbitConnectTheme.captionFont)
            .foregroundStyle(.red)
            .disabled(model.loading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.red.opacity(0.22)))
        .confirmationDialog(
            "Отключить статический выход?",
            isPresented: $confirmingStaticExitDisable,
            titleVisibility: .visible
        ) {
            Button("Отключить статический выход", role: .destructive) {
                model.disableStaticExit()
            }
            Button("Отменить", role: .cancel) {}
        } message: {
            Text("Orbit вернётся к обычному маршруту через основной выход. Прямые и Geo-правила сохранятся.")
        }
    }

    private func compactRouteRow(_ step: ClientRouteStep) -> some View {
        let server = step.server?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let routeProtocol = step.protocol?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ip = step.ip?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = [
            server.isEmpty ? nil : server,
            routeProtocol.isEmpty ? nil : routeProtocol,
            ip.isEmpty ? nil : ip,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")

        return HStack(spacing: 11) {
            OrbitMenuRouteIcon(role: step.role, confirmed: model.routeConfirmed, blocked: model.routeBlocked)

            VStack(alignment: .leading, spacing: 2) {
                Text(step.label)
                    .font(OrbitConnectTheme.compactFont.weight(.semibold))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(detail)
                        .font(OrbitConnectTheme.captionFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(detail)
                }
            }

            Spacer(minLength: 6)

            if step.role == "static_exit" && model.routeBlocked {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compactSummary: some View {
        VStack(spacing: 0) {
            if let summary = model.homeExitSummary {
                HomeOrbitSummary(summary: summary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                Divider().overlay(border).padding(.leading, 14)
            }
            compactSummaryRow(
                title: "Конечный адрес",
                text: model.status?.finalIP ?? "Не определён",
                icon: .world,
                tint: accent
            )

            Divider()
                .overlay(border)
                .padding(.leading, 14)

            compactSummaryRow(
                title: "Регион",
                text: model.regionName,
                icon: .help,
                flag: model.regionFlag,
                tint: Color(red: 0.44, green: 0.40, blue: 0.72)
            )
        }
        .background(OrbitConnectTheme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(border))
    }

    private func compactSummaryRow(
        title: String,
        text: String,
        icon: OrbitSymbol,
        flag: String? = nil,
        tint: Color
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(OrbitConnectTheme.captionFont)
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(OrbitConnectTheme.bodyFont)
                    .foregroundStyle(ink)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 12)

            Group {
                if let flag {
                    Text(flag).font(.system(size: 22)).accessibilityHidden(true)
                } else {
                    icon.icon(21).foregroundStyle(tint)
                }
            }
            .frame(width: 36, height: 36)
            .background(tint.opacity(0.10), in: Circle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appIcon: NSImage {
        if let image = NSImage(named: "AppIcon") {
            return image
        }
        return NSApplication.shared.applicationIconImage
    }
}

private extension View {
    func orbitCard(border: Color) -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OrbitConnectTheme.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(border))
    }
}

struct HomeOrbitSummary: View {
    let summary: ClientStatus.HomeExitSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "link").foregroundStyle(OrbitConnectTheme.accent)
                Text("Orbit на связи")
            }
            if let notice = summary.notice {
                Text(notice)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(OrbitConnectTheme.captionFont)
    }
}
