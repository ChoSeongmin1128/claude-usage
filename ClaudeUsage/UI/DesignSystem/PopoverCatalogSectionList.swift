import SwiftUI

/// The live popover and settings preview use the same row spacing and separators.
struct PopoverCatalogSectionList: View {
    let sections: [PopoverDisplaySection]
    let density: PopoverDensity
    var onSelectMenuBarAccount: ((String, PopoverService) -> Void)? = nil

    var body: some View {
        let showsDividers = !density.isCompact || sections.first?.kind == .accountGroup
        VStack(spacing: showsDividers ? 0 : PopoverLayoutMetrics.compactSectionSpacing) {
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                if index > 0 && showsDividers {
                    Divider()
                        .frame(height: PopoverLayoutMetrics.dividerHeight)
                        .padding(.vertical, AppDesign.Space.row)
                }
                PopoverDisplaySectionView(
                    section: section, density: density, onSelectMenuBarAccount: onSelectMenuBarAccount
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
