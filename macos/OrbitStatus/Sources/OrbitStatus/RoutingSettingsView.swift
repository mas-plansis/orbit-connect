import OrbitConnectAgentProtocol
import SwiftUI

private extension RoutingAction {
    var title: String { self == .direct ? "Напрямую" : "Заблокировано" }
    var color: Color { self == .direct ? .green : .red }
    var detail: String {
        switch self {
        case .direct: return "Разрешать подключения по системному маршруту даже при блокировке."
        case .blocked: return "Закрывать доступ к адресам и портам даже при доверенном выходе."
        }
    }
}

struct RoutingSettingsView: View {
    @ObservedObject var control: EgressControlCoordinator
    @State private var selected: RoutingAction?
    @State private var reviewing: OrbitRules?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            synchronization
            Divider()
            Text("Личные правила").font(OrbitConnectTheme.bodyFont.bold())
            VStack(spacing: 0) {
                row(.direct)
                Divider()
                row(.blocked)
            }
            .background(OrbitConnectTheme.canvas, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(OrbitConnectTheme.border))
            Text("Если правила совпадают, блокировка имеет приоритет. Панели Orbit и Keenetic остаются доступны.")
                .font(OrbitConnectTheme.compactFont)
                .foregroundStyle(.secondary)
            Divider()
            if let error = control.routingError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            } else if !control.isEnabled {
                Label("Правила действуют при включённом контроле выхода.", systemImage: "info.circle")
            } else if control.routingConfirmed && control.filterState == .enabled {
                Label("Агент подтвердил правила", systemImage: "checkmark.circle")
                    .foregroundStyle(OrbitConnectTheme.accent)
            } else {
                Label("Нет подтверждения от системного агента", systemImage: "clock")
            }
        }
        .font(OrbitConnectTheme.compactFont)
        .settingsCard()
        .sheet(item: $selected) { action in
            RoutingEditor(control: control, action: action)
        }
    }

    @ViewBuilder
    private var synchronization: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Правила Orbit", systemImage: "arrow.triangle.2.circlepath")
                .font(OrbitConnectTheme.bodyFont.bold())
            if let rules = control.offered {
                let different = control.accepted.map {
                    $0.direct != rules.direct || $0.blocked != rules.blocked
                } ?? (rules.count > 0)
                if different || control.directPaused {
                    Text(different ? "Правила Orbit и Connect отличаются" : "Прямые правила Orbit приостановлены")
                        .foregroundStyle(.orange)
                    if reviewing == rules {
                        ruleList(rules)
                        Text("Синхронизировать? Копия Orbit будет заменена. Личные правила сохранятся. Прямые адреса будут доступны даже при блокировке.")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Нет") { reviewing = nil }
                            Button("Да") {
                                control.acceptRules(rules)
                                reviewing = nil
                            }.buttonStyle(.borderedProminent).tint(OrbitConnectTheme.accent)
                        }
                    } else {
                        Button("Синхронизировать…") { reviewing = rules }
                    }
                } else {
                    Text("Совместимые правила совпадают").foregroundStyle(OrbitConnectTheme.accent)
                }
                if rules.skipped > 0 {
                    Text("Пропущено несовместимых записей: \(rules.skipped). Переносятся только IPv4 и поддерживаемые сети.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Нет свежих правил от Orbit").foregroundStyle(.secondary)
            }
            if let saved = control.accepted {
                DisclosureGroup("Сохранённая копия · \(saved.count)") { ruleList(saved) }
                if control.directPaused {
                    Text("Прямой доступ приостановлен до повторной синхронизации.")
                }
            }
            if let error = control.syncError { Text(error).foregroundStyle(.red) }
        }
        .onChange(of: control.offered) { _ in reviewing = nil }
    }

    private func ruleList(_ rules: OrbitRules) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if rules.count == 0 { Text("В Orbit нет совместимых правил.") }
            ForEach([RoutingAction.blocked, .direct]) { action in
                let groups = action == .blocked ? rules.blocked : rules.direct
                ForEach(groups.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(action.title) · \(groups[i].name)").bold()
                        Text(verbatim: groups[i].entries.joined(separator: ", "))
                            .font(OrbitConnectTheme.captionFont.monospaced())
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(OrbitConnectTheme.canvas, in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ action: RoutingAction) -> some View {
        let count = (try? control.groups.compile().filter { $0.action == action }.count) ?? 0
        return Button {
            selected = action
        } label: {
            HStack(spacing: 14) {
                Circle().fill(action.color).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 5) {
                    Text(action.title).font(OrbitConnectTheme.bodyFont)
                    Text(action.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Text(String(count)).monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RoutingEditor: View {
    @ObservedObject var control: EgressControlCoordinator
    let action: RoutingAction
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [RoutingGroup]
    @State private var expanded: UUID?
    @State private var deleting: UUID?
    @State private var error: String?
    @State private var confirming = false
    @State private var original: [RoutingGroup]

    init(control: EgressControlCoordinator, action: RoutingAction, expandFirstGroup: Bool = false) {
        self.control = control
        self.action = action
        let groups = control.groups[action]
        _original = State(initialValue: groups)
        _draft = State(initialValue: groups)
        _expanded = State(initialValue: expandFirstGroup ? groups.first?.id : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(action.title).font(.system(size: 21, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Отменить")
            }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(action.detail).foregroundStyle(.secondary)
                        HStack(alignment: .top, spacing: 16) {
                            Text("Пример").font(OrbitConnectTheme.captionFont.bold()).foregroundStyle(.secondary)
                            Text("tcp 192.0.2.10:443\nudp 198.51.100.8:51820\n203.0.113.0/24")
                                .font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(OrbitConnectTheme.canvas, in: RoundedRectangle(cornerRadius: 12))
                        ForEach($draft) { $group in
                            groupRow($group).id(group.id)
                        }
                        Text("По одному IPv4 или сети в строке. По умолчанию учитываются TCP и UDP на всех портах.")
                            .foregroundStyle(.secondary)
                        if action == .direct {
                            Text("Для прямого доступа допустимы сети /24–/32. При смене сети и перезапуске Connect группы выключаются, записи сохраняются.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(2)
                }
                .onChange(of: expanded) { id in
                    if let id { reader.scrollTo(id) }
                }
            }
            Button {
                let group = RoutingGroup(name: "")
                draft.append(group)
                expanded = group.id
            } label: {
                Label("Добавить группу", systemImage: "plus")
                    .frame(maxWidth: .infinity).padding(10)
                    .background(OrbitConnectTheme.canvas, in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain)
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Отменить") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") { save() }
                    .buttonStyle(.borderedProminent).tint(OrbitConnectTheme.accent)
            }
        }
        .font(OrbitConnectTheme.compactFont)
        .padding(22)
        .frame(width: 620, height: 580)
        .background(OrbitConnectTheme.card)
        .interactiveDismissDisabled()
        .alert("Удалить группу?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { id in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { draft.removeAll { $0.id == id } }
        }
        .alert("Разрешить прямой доступ?", isPresented: $confirming) {
            Button("Отмена", role: .cancel) {}
            Button("Разрешить") { save(confirmed: true) }
        } message: {
            Text("Все приложения на Mac смогут подключаться к указанным адресам без проверки внешнего IP. Сервер может увидеть ваш реальный IP.")
        }
    }

    private func groupRow(_ group: Binding<RoutingGroup>) -> some View {
        let id = group.wrappedValue.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { expanded = expanded == id ? nil : id } label: {
                    Text(group.wrappedValue.name.isEmpty ? "Новая группа" : group.wrappedValue.name)
                        .lineLimit(1).font(OrbitConnectTheme.bodyFont)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Toggle("Включить группу", isOn: group.enabled).labelsHidden()
                    .toggleStyle(.switch).tint(OrbitConnectTheme.accent)
                Button { expanded = expanded == id ? nil : id } label: {
                    Image(systemName: expanded == id ? "chevron.up" : "chevron.down")
                }.buttonStyle(.plain).accessibilityLabel("Редактировать группу")
            }
            if expanded == id {
                TextField("Название группы", text: group.name).textFieldStyle(.roundedBorder)
                TextField("Правила группы", text: group.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(4...)
                    .font(.system(size: 13, design: .monospaced))
                    .padding(8)
                    .background(OrbitConnectTheme.card, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(OrbitConnectTheme.border))
                    .accessibilityLabel("Правила группы")
                Button("Удалить группу", role: .destructive) { deleting = id }.buttonStyle(.borderless)
            }
        }
        .padding(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(OrbitConnectTheme.border))
    }

    private func save(confirmed: Bool = false) {
        var groups = control.groups
        guard groups[action] == original else {
            error = "Правила изменились. Откройте список заново."
            return
        }
        groups[action] = draft
        do {
            let rules = try groups.compile()
            if action == .direct && !confirmed && rules.contains(where: { $0.action == .direct }) {
                confirming = true
                return
            }
            try control.saveGroups(groups)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
