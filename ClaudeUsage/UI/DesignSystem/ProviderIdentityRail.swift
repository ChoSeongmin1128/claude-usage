// Shared provider identity and provenance rail.
import SwiftUI

struct ProviderIdentityRail: View {
    let projection: ProviderIdentityRailProjection
    var compact = false

    var body: some View {
        let segments = projection.visibleSegments
        let firstStatusIndex = segments.count - projection.statusLabels.count
        HStack(spacing: AppDesign.Space.compact) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let isAccount = index == 0 && projection.showsAccountLabel
                let isStatus = index >= firstStatusIndex
                if index > 0 {
                    Text("·")
                        .font(font)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                Text(segment)
                    .font(font)
                    .foregroundStyle(isStatus ? projection.tone.color : .secondary)
                    .lineLimit(1)
                    .truncationMode(isAccount ? .middle : .tail)
                    .layoutPriority(isStatus ? 2 : (isAccount ? 0 : 1))
            }

            Spacer(minLength: 0)
        }
        .help(projection.tooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(projection.accessibilityLabel)
        .accessibilityValue(projection.accessibilityValue)
    }

    private var font: Font {
        AppDesign.Typography.metadata
    }
}

private extension ProviderIdentityRailTone {
    var color: Color {
        switch self {
        case .standard:
            .secondary
        case .attention:
            Color(nsColor: .systemOrange)
        case .critical:
            Color(nsColor: .systemRed)
        }
    }
}
