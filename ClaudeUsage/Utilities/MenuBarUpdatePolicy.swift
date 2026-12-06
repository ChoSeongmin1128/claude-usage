import AppKit

enum MenuBarAppearanceKey:
    String,
    Hashable,
    Sendable
{
    case light
    case dark
    case highContrastLight
    case highContrastDark

    init(
        _ appearance: NSAppearance,
        highContrast: Bool = NSWorkspace.shared
            .accessibilityDisplayShouldIncreaseContrast
    ) {
        let match = appearance.bestMatch(
            from: [
                .darkAqua,
                .vibrantDark,
                .aqua,
                .vibrantLight,
            ]
        )
        let isDark =
            match == .darkAqua
            || match == .vibrantDark
        if highContrast {
            self = isDark
                ? .highContrastDark
                : .highContrastLight
            return
        }
        switch match {
        case .darkAqua, .vibrantDark:
            self = .dark
        default:
            self = .light
        }
    }
}

struct MenuBarAppearanceChangeState: Equatable {
    private(set) var lastKey: MenuBarAppearanceKey?

    init(initialKey: MenuBarAppearanceKey? = nil) {
        lastKey = initialKey
    }

    mutating func shouldRequestUpdate(
        for key: MenuBarAppearanceKey
    ) -> Bool {
        guard key != lastKey else {
            return false
        }
        lastKey = key
        return true
    }
}

struct MenuBarUpdateRequestState: Equatable {
    private(set) var isScheduled = false
    private(set) var hasForcedRequest = false

    mutating func request(force: Bool) -> Bool {
        hasForcedRequest = hasForcedRequest || force
        guard !isScheduled else {
            return false
        }
        isScheduled = true
        return true
    }

    mutating func consume() -> Bool? {
        guard isScheduled else {
            return nil
        }
        let force = hasForcedRequest
        isScheduled = false
        hasForcedRequest = false
        return force
    }

    mutating func reset() {
        isScheduled = false
        hasForcedRequest = false
    }
}

struct MenuBarProviderRenderKey: Equatable, Sendable {
    /// 문구 밖에서 그림을 바꾸는 입력. 표시 설정과 presentation을 통째로 담아 입력이 늘어도 비교에서 빠지지 않게 한다.
    enum Visual: Equatable, Sendable {
        case plain(hasStyleIcon: Bool)
        /// Claude/Codex: 표시 설정 전체와 그 설정이 그리는 사용량 값
        case usage(ProviderMenuBarDisplayConfig, values: [Double])
        /// AGY: mapper가 확정한 표시 값 전체
        case antigravity(
            AntigravityMenuBarQuotaPresentation, design: MenuBarDesign, colorMode: MenuBarColorMode,
            arrangement: MenuBarQuotaArrangement?)
    }

    let kind: AppProviderKind
    let regularText: String?
    let condensedText: String?
    let tooltip: String
    let resetText: String?
    let showsProviderIcon: Bool
    let visual: Visual
    let statusIndicator: StatusIndicator?
    let systemStatusSummary: String?
    let accessibilityLabel: String?
    let accessibilityValue: String?
    let isStale: Bool
    var resetCreditBadge: String? = nil
    var accountSwitchReservedWidth: CGFloat? = nil
    var quotaIndicators: [QuotaIndicator?] = []

    func hasSameImage(as other: Self) -> Bool {
        kind == other.kind
            && regularText == other.regularText
            && condensedText == other.condensedText
            && resetText == other.resetText
            && showsProviderIcon == other.showsProviderIcon
            && visual.hasSameImage(as: other.visual)
            && statusIndicator == other.statusIndicator
            && isStale == other.isStale
            && resetCreditBadge == other.resetCreditBadge
            && accountSwitchReservedWidth == other.accountSwitchReservedWidth
            && quotaIndicators == other.quotaIndicators
    }
}

extension MenuBarProviderRenderKey.Visual {
    fileprivate func hasSameImage(as other: Self) -> Bool {
        guard case let .antigravity(lhs, lhsDesign, lhsColor, lhsArrangement) = self,
            case let .antigravity(rhs, rhsDesign, rhsColor, rhsArrangement) = other
        else { return self == other }
        return lhsDesign == rhsDesign && lhsColor == rhsColor && lhsArrangement == rhsArrangement
            && lhs.isVisible == rhs.isVisible
            && lhs.showsProviderIcon == rhs.showsProviderIcon
            && lhs.style == rhs.style
            && lhs.selectedLaneID == rhs.selectedLaneID
            && lhs.gaugePercentage == rhs.gaugePercentage
            && lhs.gauges == rhs.gauges
            && lhs.showsGaugeLabels == rhs.showsGaugeLabels
            && lhs.showsGaugePercentage == rhs.showsGaugePercentage
            && lhs.tone == rhs.tone
            && lhs.selectedIndicator == rhs.selectedIndicator
            && lhs.selectedVisualValues == rhs.selectedVisualValues
            && lhs.selectedVisualConfiguration == rhs.selectedVisualConfiguration
    }
}

struct MenuBarRenderKey: Equatable, Sendable {
    enum Layout: Equatable, Sendable {
        case placeholder
        case single(MenuBarProviderRenderKey)
        case multiple([MenuBarProviderRenderKey])
    }

    let appearance: MenuBarAppearanceKey
    let usesHighContrastText: Bool
    let layout: Layout

    func hasSameImage(as other: Self) -> Bool {
        guard appearance == other.appearance, usesHighContrastText == other.usesHighContrastText else { return false }
        switch (layout, other.layout) {
        case (.placeholder, .placeholder): return true
        case let (.single(lhs), .single(rhs)): return lhs.hasSameImage(as: rhs)
        case let (.multiple(lhs), .multiple(rhs)): return lhs.elementsEqual(rhs) { $0.hasSameImage(as: $1) }
        default: return false
        }
    }
}

struct MenuBarContentApplicationState: Equatable {
    enum Update: Equatable {
        case unchanged, metadata, image
    }

    private(set) var lastKey: MenuBarRenderKey?
    var singleClaudeWidth: CGFloat?
    var compactClaudeWidth: CGFloat?

    mutating func update(
        _ key: MenuBarRenderKey,
        force: Bool
    ) -> Update {
        guard force || key != lastKey else {
            return .unchanged
        }
        let update: Update = !force && lastKey?.hasSameImage(as: key) == true ? .metadata : .image
        lastKey = key
        return update
    }

    mutating func reset() {
        lastKey = nil
        singleClaudeWidth = nil
        compactClaudeWidth = nil
    }
}
