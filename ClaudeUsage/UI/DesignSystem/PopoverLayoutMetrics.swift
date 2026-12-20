// Shared popover geometry and scroll policy.
import AppKit
import SwiftUI

enum PopoverLayoutMetrics {
    static let standardPopoverWidth: CGFloat = 340
    static let compactPopoverWidth: CGFloat = 296
    static let standardEdgeInset: CGFloat = 14
    static let compactEdgeInset: CGFloat = 12
    static let standardStatusRailHeight: CGFloat = 12
    static let standardFooterContainerHeight: CGFloat = 40
    static let standardMainSectionBottomSpacing: CGFloat = 2
    static let compactHeaderHeight: CGFloat = compactEdgeInset + 20 + 6
    static let designIntroductionHeight: CGFloat = 62
    static let dividerHeight: CGFloat = 1
    static let standardProviderSelectorSize: CGFloat = 26
    static let compactProviderSelectorSize: CGFloat = 20
    static let standardProviderIconSize: CGFloat = 16
    static let compactProviderIconSize: CGFloat = 14
    static let standardProviderWarningDotSize: CGFloat = 6
    static let compactProviderWarningDotSize: CGFloat = 4
    static let standardProviderWarningDotInset: CGFloat = 1.5
    static let compactProviderWarningDotInset: CGFloat = 1
    static let compactBodyInsets = EdgeInsets(
        top: 6, leading: compactEdgeInset, bottom: 3, trailing: compactEdgeInset)
    static let standardBodyInsets = EdgeInsets(
        top: 10, leading: standardEdgeInset, bottom: 10, trailing: standardEdgeInset)
    static let compactSectionSpacing: CGFloat = 3
    static let standardSectionSpacing: CGFloat = 12
    static let standardRowMeterWidth: CGFloat = 148
    static let compactRowLabelWidth: CGFloat = 112
    static let compactRowMeterWidth: CGFloat = 150
    static let metricValueWidth: CGFloat = 64
    static var metricCaptionWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: AppDesign.FontSize.metadata)
        return ceil(
            [UsageValueBasis.used.label, UsageValueBasis.remaining.label].map {
                ($0 as NSString).size(withAttributes: [.font: font]).width
            }.max() ?? 0)
    }

    static func metricValueFont(compact: Bool) -> NSFont {
        AppDesign.Typography.metricFont(compact: compact)
    }
    static let compactRowSpacing: CGFloat = 6
    static let compactUsageRowHeight: CGFloat = 18
    static let compactCreditsRowHeight: CGFloat = 18
    static let compactStatusRowHeight: CGFloat = 18
    static let compactOverageRowHeight: CGFloat = compactUsageRowHeight
    static let compactProgressBarHeight: CGFloat = 4
    static let compactProgressBarCornerRadius: CGFloat = 1
    static let compactStatusHeadingHeight: CGFloat = 16
    static let compactStatusMessageHeight: CGFloat = 28
    static let compactStatusPanelHeight =
        compactStatusHeadingHeight + AppDesign.Space.control + compactStatusMessageHeight
    static let compactInteractiveStatusPanelHeight =
        AppDesign.Control.compactHitSize + AppDesign.Space.control + compactStatusMessageHeight
    static let compactMaximumVisibleRows = 5
    static let compactMinimumPopoverHeight: CGFloat = 96
    static let compactContentBottomSpacing: CGFloat = compactEdgeInset - compactBodyInsets.bottom
    static let standardUsageRowHeight: CGFloat = 53
    static let standardUsageRowBarHeight: CGFloat = 6
    static let standardUsageRowSpacing: CGFloat = 5
    static let standardSecondaryUsageRowHeight: CGFloat = 38
    static let standardCreditsRowHeight: CGFloat = 42
    static let standardAccountRowHeight: CGFloat = 58
    static let standardStatusRowHeight: CGFloat = 54
    static let standardGroupHeaderHeight: CGFloat = 18
    static let standardGroupHeaderSpacing: CGFloat = 5
    static let standardLaneSpacing: CGFloat = 4
    /// Standard 콘텐츠 사이에는 divider 1pt와 위아래 여백 8pt가 들어간다.
    static let standardContentDividerHeight = dividerHeight + 2 * AppDesign.Space.row
    static let standardMaximumBodyHeight: CGFloat = standardUsageRowHeight * 5 + standardContentDividerHeight * 4
    static let standardStatusPanelHeight: CGFloat = 72
    static let standardInteractiveStatusPanelHeight: CGFloat = 88
    /// Claude 미인증 패널(standard)은 아이콘+제목+2줄 안내+버튼 2개짜리
    /// rich 패널이라 일반 status panel(88pt)에 들어가지 않는다. 88pt를 그대로
    /// 쓰면 본문이 뷰포트를 넘쳐 푸터와 겹쳐 그려진다(실측 재현).
    static let standardRichAuthPanelHeight: CGFloat = 192

    static func compactListSpacing(for sections: [PopoverDisplaySection]) -> CGFloat {
        sections.first?.kind == .accountGroup ? standardContentDividerHeight : compactSectionSpacing
    }

    static func accountGroupSpacing(density: PopoverDensity) -> CGFloat {
        density.isCompact ? compactSectionSpacing : standardLaneSpacing
    }

    static func accountUnavailableRowHeight(density: PopoverDensity) -> CGFloat {
        density.isCompact ? compactStatusRowHeight : standardSecondaryUsageRowHeight
    }

    private static func accountGroupHeight(_ group: PopoverAccountGroup, density: PopoverDensity) -> CGFloat {
        let spacing = accountGroupSpacing(density: density)
        let sectionsHeight = group.sections.reduce(CGFloat.zero) { height, section in
            let sectionHeight: CGFloat
            if section.kind == .status {
                sectionHeight = accountUnavailableRowHeight(density: density)
            } else if density.isCompact {
                sectionHeight = compactContentHeight(rowCount: section.displayRowCount)
            } else {
                sectionHeight = standardSectionContentHeight(section)
            }
            return height + spacing + sectionHeight
        }
        return standardGroupHeaderHeight + sectionsHeight
    }

    static func preferredPopoverWidth(compact: Bool) -> CGFloat {
        compact ? compactPopoverWidth : standardPopoverWidth
    }

    static func providerSelectorSize(compact: Bool) -> CGFloat {
        compact ? compactProviderSelectorSize : standardProviderSelectorSize
    }

    static func providerIconSize(compact: Bool) -> CGFloat {
        compact ? compactProviderIconSize : standardProviderIconSize
    }

    static func providerWarningDotSize(compact: Bool) -> CGFloat {
        compact ? compactProviderWarningDotSize : standardProviderWarningDotSize
    }

    static func providerWarningDotInset(compact: Bool) -> CGFloat {
        compact ? compactProviderWarningDotInset : standardProviderWarningDotInset
    }

    static func layoutSpec(
        density: PopoverDensity,
        phase: PopoverContentPhase,
        sections: [PopoverDisplaySection],
        rowCount: Int,
        preferredStandardBodyHeight: CGFloat? = nil,
        richAuthPanel: Bool = false,
        showsCompactIdentity: Bool = false
    ) -> PopoverLayoutSpec {
        let bodyInsets = density.isCompact ? compactBodyInsets : standardBodyInsets
        let sectionSpacing = density.isCompact ? compactListSpacing(for: sections) : standardSectionSpacing
        let contentBottomSpacing = density.isCompact ? compactContentBottomSpacing : 0
        let hasAccountGroups = sections.contains { $0.kind == .accountGroup }

        if density.isCompact {
            let identityHeight: CGFloat = showsCompactIdentity ? compactStatusRowHeight : 0
            let bodyContentHeight: CGFloat
            let bodyViewportHeight: CGFloat
            if phase == .content, hasAccountGroups {
                bodyContentHeight =
                    sections.reduce(0) { height, section in
                        if case .accountGroup(let group) = section.payload {
                            return height + accountGroupHeight(group, density: .compact)
                        }
                        return height + compactContentHeight(rowCount: section.displayRowCount)
                    } + CGFloat(max(0, sections.count - 1)) * sectionSpacing
                bodyViewportHeight = min(bodyContentHeight, 220)
            } else {
                bodyContentHeight = compactBodyContentHeight(phase: phase, rowCount: rowCount)
                bodyViewportHeight = compactBodyViewportHeight(phase: phase, rowCount: rowCount)
            }
            let totalHeight = max(
                compactMinimumPopoverHeight,
                compactHeaderHeight + identityHeight
                    + bodyInsets.top
                    + bodyViewportHeight
                    + bodyInsets.bottom
                    + contentBottomSpacing
            )
            return PopoverLayoutSpec(
                density: density,
                phase: phase,
                size: CGSize(width: compactPopoverWidth, height: totalHeight),
                bodyContentHeight: bodyContentHeight,
                bodyViewportHeight: bodyViewportHeight,
                scrollsBody: phase == .content && bodyContentHeight > bodyViewportHeight,
                bodyInsets: bodyInsets,
                contentBottomSpacing: contentBottomSpacing,
                sectionSpacing: sectionSpacing, compactIdentityHeight: identityHeight,
                hasAccountGroups: hasAccountGroups
            )
        }

        let bodyContentHeight = standardBodyContentHeight(
            phase: phase, sections: sections, rowCount: rowCount,
            preferredContentHeight: preferredStandardBodyHeight, richAuthPanel: richAuthPanel)
        let bodyViewportHeight = min(bodyContentHeight, standardMaximumBodyHeight)
        return PopoverLayoutSpec(
            density: density,
            phase: phase,
            size: CGSize(
                width: standardPopoverWidth,
                height: standardPopoverHeight(forBodyHeight: bodyViewportHeight, hasAccountGroups: hasAccountGroups)
            ),
            bodyContentHeight: bodyContentHeight,
            bodyViewportHeight: bodyViewportHeight,
            scrollsBody: phase == .content && bodyContentHeight > bodyViewportHeight,
            bodyInsets: bodyInsets,
            contentBottomSpacing: contentBottomSpacing,
            sectionSpacing: sectionSpacing,
            hasAccountGroups: hasAccountGroups
        )
    }

    static func preferredPopoverHeight(
        compact: Bool,
        phase: PopoverContentPhase,
        rowCount: Int,
        richAuthPanel: Bool = false
    ) -> CGFloat {
        if compact {
            let bodyHeight = compactBodyViewportHeight(phase: phase, rowCount: rowCount)
            return max(
                compactMinimumPopoverHeight,
                compactHeaderHeight
                    + compactBodyInsets.top
                    + bodyHeight
                    + compactBodyInsets.bottom
                    + compactContentBottomSpacing
            )
        }

        switch phase {
        case .authRequired, .error:
            return standardPopoverHeight(
                forBodyHeight: richAuthPanel
                    ? standardRichAuthPanelHeight
                    : standardInteractiveStatusPanelHeight
            )
        case .loading, .empty:
            return standardPopoverHeight(forBodyHeight: standardStatusPanelHeight)
        case .content:
            return standardPopoverHeight(
                forBodyHeight: standardBodyViewportHeight(phase: .content, rowCount: rowCount)
            )
        }
    }

    static func standardBodyViewportHeight(
        phase: PopoverContentPhase,
        sections: [PopoverDisplaySection] = [],
        rowCount: Int = 1,
        preferredContentHeight: CGFloat? = nil,
        richAuthPanel: Bool = false
    ) -> CGFloat {
        min(
            standardBodyContentHeight(
                phase: phase, sections: sections, rowCount: rowCount,
                preferredContentHeight: preferredContentHeight, richAuthPanel: richAuthPanel),
            standardMaximumBodyHeight)
    }

    private static func standardBodyContentHeight(
        phase: PopoverContentPhase,
        sections: [PopoverDisplaySection],
        rowCount: Int,
        preferredContentHeight: CGFloat?,
        richAuthPanel: Bool
    ) -> CGFloat {
        switch phase {
        case .authRequired, .error:
            return richAuthPanel ? standardRichAuthPanelHeight : standardInteractiveStatusPanelHeight
        case .loading, .empty:
            return standardStatusPanelHeight
        case .content:
            return preferredContentHeight
                ?? standardCatalogContentHeight(sections: sections, fallbackRowCount: rowCount)
        }
    }

    /// Full content height. Only the viewport calculation applies a height limit.
    static func standardCatalogContentHeight(
        sections: [PopoverDisplaySection],
        fallbackRowCount: Int
    ) -> CGFloat {
        let heights: [CGFloat]
        if sections.isEmpty {
            heights = Array(
                repeating: standardUsageRowHeight,
                count: max(fallbackRowCount, 1)
            )
        } else {
            heights = sections.map(standardSectionContentHeight)
        }
        let dividerCount = max(heights.count - 1, 0)
        return heights.reduce(0, +) + CGFloat(dividerCount) * standardContentDividerHeight
    }

    private static func standardSectionContentHeight(_ section: PopoverDisplaySection) -> CGFloat {
        if case .accountGroup(let group) = section.payload {
            return accountGroupHeight(group, density: .standard)
        }
        if case .status(let status) = section.payload, status.usesMetricRowHeight {
            return standardSecondaryUsageRowHeight
        }
        let count = section.displayRowCount
        return CGFloat(count) * standardSectionHeight(for: section.kind)
            + CGFloat(max(count - 1, 0)) * standardLaneSpacing
    }

    static func standardAntigravityContentHeight(
        laneCounts: [Int]
    ) -> CGFloat {
        guard !laneCounts.isEmpty else {
            return standardStatusPanelHeight
        }
        let groupHeights = laneCounts.map { laneCount in
            standardGroupHeaderHeight
                + standardGroupHeaderSpacing
                + CGFloat(max(laneCount, 1))
                * standardUsageRowHeight
                + CGFloat(max(laneCount - 1, 0))
                * standardLaneSpacing
        }
        return groupHeights.reduce(0, +)
            + CGFloat(max(groupHeights.count - 1, 0)) * standardContentDividerHeight
    }

    private static func compactBodyContentHeight(phase: PopoverContentPhase, rowCount: Int) -> CGFloat {
        switch phase {
        case .content:
            return compactContentHeight(rowCount: rowCount)
        case .authRequired, .error:
            return compactInteractiveStatusPanelHeight
        case .loading, .empty:
            return compactStatusPanelHeight
        }
    }

    static func compactBodyViewportHeight(phase: PopoverContentPhase, rowCount: Int = compactMaximumVisibleRows)
        -> CGFloat
    {
        compactBodyContentHeight(
            phase: phase, rowCount: min(rowCount, compactMaximumVisibleRows))
    }

    static func compactContentBodyHeight(rowCount: Int) -> CGFloat {
        compactContentHeight(rowCount: min(rowCount, compactMaximumVisibleRows))
    }

    private static func compactContentHeight(rowCount: Int) -> CGFloat {
        guard rowCount > 0 else { return compactInteractiveStatusPanelHeight }
        return compactUsageRowHeight * CGFloat(rowCount) + compactSectionSpacing * CGFloat(max(0, rowCount - 1))
    }

    static func standardHeaderHeight(hasAccountGroups: Bool) -> CGFloat {
        standardEdgeInset + standardProviderSelectorSize + 4 + (hasAccountGroups ? 0 : standardStatusRailHeight)
    }

    static func standardPopoverHeight(forBodyHeight bodyHeight: CGFloat, hasAccountGroups: Bool = false) -> CGFloat {
        standardHeaderHeight(hasAccountGroups: hasAccountGroups)
            + standardBodyInsets.top
            + bodyHeight
            + standardBodyInsets.bottom
            + standardMainSectionBottomSpacing
            + dividerHeight
            + standardFooterContainerHeight
    }

    static func standardSectionHeight(
        for kind: PopoverDisplaySectionKind
    ) -> CGFloat {
        switch kind {
        case .usage:
            return standardUsageRowHeight
        case .resetCredits, .overage:
            return standardSecondaryUsageRowHeight
        case .credits:
            return standardCreditsRowHeight
        case .account:
            return standardAccountRowHeight
        case .status:
            return standardStatusRowHeight
        case .accountGroup:
            return standardGroupHeaderHeight
        }
    }

}

extension PopoverLayoutSpec {
    var showsStandardStatusRail: Bool {
        !isCompact && !hasAccountGroups
    }

    var headerHeight: CGFloat {
        isCompact
            ? PopoverLayoutMetrics.compactHeaderHeight + compactIdentityHeight
            : PopoverLayoutMetrics.standardHeaderHeight(hasAccountGroups: hasAccountGroups)
    }

    var bodyRegionHeight: CGFloat {
        let footer =
            isCompact ? 0 : PopoverLayoutMetrics.standardFooterContainerHeight + PopoverLayoutMetrics.dividerHeight
        let fixed = headerHeight + footer
        return max(0, size.height - fixed - designIntroductionHeight)
    }

    /// Draw within the animated frame. A retained account viewport determines overflow at its final size.
    func fittingViewport(_ viewport: CGSize, scrollingWithin presentationSize: CGSize? = nil) -> PopoverLayoutSpec {
        let chromeHeight = size.height - bodyViewportHeight
        let fixedChrome = size.height - bodyRegionHeight - designIntroductionHeight
        let visibleIntroduction = min(designIntroductionHeight, max(0, viewport.height - fixedChrome))
        let presentedBodyHeight = presentationSize.map { max(0, $0.height - chromeHeight) }
        return PopoverLayoutSpec(
            density: density, phase: phase, size: viewport,
            bodyContentHeight: bodyContentHeight,
            bodyViewportHeight: max(0, viewport.height - chromeHeight + designIntroductionHeight - visibleIntroduction),
            scrollsBody: presentedBodyHeight.map { phase == .content && bodyContentHeight > $0 } ?? scrollsBody,
            bodyInsets: bodyInsets, contentBottomSpacing: contentBottomSpacing, sectionSpacing: sectionSpacing,
            compactIdentityHeight: compactIdentityHeight, designIntroductionHeight: visibleIntroduction,
            hasAccountGroups: hasAccountGroups)
    }

    func includingDesignIntroduction() -> PopoverLayoutSpec {
        let extra = PopoverLayoutMetrics.designIntroductionHeight
        return PopoverLayoutSpec(
            density: density, phase: phase, size: CGSize(width: size.width, height: size.height + extra),
            bodyContentHeight: bodyContentHeight, bodyViewportHeight: bodyViewportHeight,
            scrollsBody: scrollsBody, bodyInsets: bodyInsets,
            contentBottomSpacing: contentBottomSpacing, sectionSpacing: sectionSpacing,
            compactIdentityHeight: compactIdentityHeight, designIntroductionHeight: extra,
            hasAccountGroups: hasAccountGroups)
    }
}
