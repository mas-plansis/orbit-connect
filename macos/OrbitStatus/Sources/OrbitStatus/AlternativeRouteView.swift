import SwiftUI

struct AlternativeRouteView: View {
    @ObservedObject var control: EgressControlCoordinator

    private var tint: Color { control.alternativeClosed ? .red : .orange }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(control.statusTitle, systemImage: control.alternativeClosed ? "lock.fill" : "network")
                .font(OrbitConnectTheme.bodyFont)
                .foregroundStyle(tint)
            if control.approval == nil && !control.alternativeClosed {
                Text(control.statusDetail)
                    .font(OrbitConnectTheme.compactFont)
            }
            HStack(spacing: 10) {
                if control.approval == nil {
                    Button("Открыть") { control.approveAlternative() }
                        .buttonStyle(.borderedProminent)
                        .tint(OrbitConnectTheme.accent)
                } else if !control.alternativeActive {
                    ProgressView().controlSize(.small)
                }
                if !control.alternativeClosed {
                    Button("Закрыть") { control.closeAlternative() }
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(tint.opacity(0.3)))
    }
}
