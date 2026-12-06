//
//  MenuBarStatusComposer.swift
//  ClaudeUsage
//
//  메뉴바 표시 계산과 합성 렌더링을 AppDelegate 밖으로 분리
//

import AppKit
import Foundation

struct MenuBarContentMetadata {
    let tooltip: String
    var accessibilityLabel: String? = nil
    var accessibilityValue: String? = nil

    func applyAccessibility(to button: NSStatusBarButton) {
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilityValue(accessibilityValue)
    }
}

struct MenuBarRenderedContent {
    let image: NSImage
    let metadata: MenuBarContentMetadata
    var claudeWidth: CGFloat? = nil
    var tooltip: String { metadata.tooltip }
    var accessibilityLabel: String? { metadata.accessibilityLabel }
    var accessibilityValue: String? { metadata.accessibilityValue }

    init(
        image: NSImage,
        tooltip: String,
        accessibilityLabel: String? = nil,
        accessibilityValue: String? = nil
    ) {
        self.init(
            image: image,
            metadata: .init(
                tooltip: tooltip, accessibilityLabel: accessibilityLabel, accessibilityValue: accessibilityValue))
    }

    init(image: NSImage, metadata: MenuBarContentMetadata) {
        self.image = image
        self.metadata = metadata
    }

    func applyAccessibility(to button: NSStatusBarButton) {
        metadata.applyAccessibility(to: button)
    }
}

private struct MenuBarElement {
    let image: NSImage?
    let text: NSAttributedString?
    /// 세로 가운데를 맞출 때 기준으로 삼는 글꼴. 숫자 높이(cap height)의 가운데를 메뉴바 가운데에 둔다.
    let alignmentFont: NSFont?

    static func image(_ image: NSImage) -> MenuBarElement {
        MenuBarElement(image: image, text: nil, alignmentFont: nil)
    }

    static func text(_ text: String, attributes: [NSAttributedString.Key: Any]) -> MenuBarElement {
        MenuBarElement(
            image: nil, text: NSAttributedString(string: text, attributes: attributes),
            alignmentFont: attributes[.font] as? NSFont)
    }

    static func text(_ text: NSAttributedString, alignedTo font: NSFont) -> MenuBarElement {
        MenuBarElement(image: nil, text: text, alignmentFont: font)
    }
}

struct MenuBarProviderSnapshot {
    let kind: AppProviderKind
    let regularText: String?
    let condensedText: String?
    let color: NSColor
    let tooltip: String
    let icon: NSImage?
    let styleIcon: NSImage?
    let resetText: String?
    let systemStatus: ProviderSystemStatus?
    let accessibilityLabel: String?
    private let baseAccessibilityValue: String?
    var accessibilityValue: String? {
        guard let baseAccessibilityValue else { return nil }
        guard let badge = resetCreditBadge else { return baseAccessibilityValue }
        let state = badge.tone == .new ? "신규 " : badge.tone == .expiring ? "곧 만료 " : ""
        return "\(baseAccessibilityValue), \(state)초기화권 \(badge.count)개"
    }
    let isStale: Bool
    private(set) var renderKey: MenuBarProviderRenderKey
    private(set) var resetCreditBadge: MenuBarResetCreditBadge?
    private(set) var quotaUnits: [MenuBarQuotaRenderedUnit]? = nil
    private(set) var exhaustedPercentageRanges: [Range<Int>] = []

    func withResetCreditBadge(_ badge: MenuBarResetCreditBadge?) -> Self {
        var copy = self
        let visibleBadge: MenuBarResetCreditBadge?
        if renderKey.accountSwitchReservedWidth != nil, case .plain = renderKey.visual {
            visibleBadge = nil
        } else {
            visibleBadge = badge
        }
        copy.resetCreditBadge = visibleBadge
        copy.renderKey.resetCreditBadge = visibleBadge?.key
        return copy
    }

    func withQuotaUnits(_ units: [MenuBarQuotaRenderedUnit]?) -> Self {
        var copy = self
        copy.quotaUnits = units
        return copy
    }

    func withExhaustedPercentageRanges(_ ranges: [Range<Int>]) -> Self {
        var copy = self
        copy.exhaustedPercentageRanges = ranges
        return copy
    }

    var text: String {
        regularText ?? ""
    }

    init(
        kind: AppProviderKind,
        text: String,
        color: NSColor,
        tooltip: String,
        icon: NSImage?,
        styleIcon: NSImage?,
        resetText: String?,
        systemStatus: ProviderSystemStatus?,
        accessibilityLabel: String? = nil,
        accessibilityValue: String? = nil,
        isStale: Bool = false,
        renderKey: MenuBarProviderRenderKey? = nil
    ) {
        self.init(
            kind: kind,
            regularText: text,
            condensedText: text,
            color: color,
            tooltip: tooltip,
            icon: icon,
            styleIcon: styleIcon,
            resetText: resetText,
            systemStatus: systemStatus,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            isStale: isStale,
            renderKey: renderKey
        )
    }

    init(
        kind: AppProviderKind,
        regularText: String?,
        condensedText: String?,
        color: NSColor,
        tooltip: String,
        icon: NSImage?,
        styleIcon: NSImage?,
        resetText: String?,
        systemStatus: ProviderSystemStatus?,
        accessibilityLabel: String?,
        accessibilityValue: String?,
        isStale: Bool = false,
        renderKey: MenuBarProviderRenderKey? = nil
    ) {
        self.kind = kind
        self.regularText = regularText
        self.condensedText = condensedText
        self.color = color
        self.tooltip = tooltip
        self.icon = icon
        self.styleIcon = styleIcon
        self.resetText = resetText
        self.systemStatus = systemStatus
        self.accessibilityLabel = accessibilityLabel
        self.baseAccessibilityValue = accessibilityValue
        self.isStale = isStale
        self.renderKey = renderKey ?? MenuBarProviderRenderKey(
            kind: kind,
            regularText: regularText,
            condensedText: condensedText,
            tooltip: tooltip,
            resetText: resetText,
            showsProviderIcon: icon != nil,
                visual: .plain(hasStyleIcon: styleIcon != nil),
            statusIndicator:
                systemStatus?.effectiveIndicator,
            systemStatusSummary:
                systemStatus?.hasIssue == true
                ? systemStatus?.menuBarSummary
                : nil,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            isStale: isStale
        )
    }
}

enum MenuBarStatusComposer {
    private static func withAppearance(_ appearance: NSAppearance?, render: () -> NSImage?) -> NSImage? {
        var result: NSImage?
        (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            result = render()
        }
        return result
    }

    private static let menuBarHeight: CGFloat = 22
    private static let elementSpacing: CGFloat = 4

    static func placeholder(secondaryColor: NSColor) -> MenuBarRenderedContent {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: secondaryColor,
        ]
        let text = "⋯"
        let size = (text as NSString).size(withAttributes: attributes)
        let image = NSImage(size: NSSize(width: max(14, size.width), height: menuBarHeight), flipped: false) { _ in
            drawCentered(
                NSAttributedString(string: text, attributes: attributes), alignedTo: attributes[.font] as? NSFont, x: 0)
            return true
        }
        image.isTemplate = false
        // tooltip을 두지 않으므로 VoiceOver가 읽을 이름을 따로 준다.
        return MenuBarRenderedContent(
            image: image, tooltip: "\(AppDistribution.current.appName) 설정",
            accessibilityLabel: AppDistribution.current.appName)
    }

    private static func statusDot(color: NSColor) -> MenuBarElement {
        .text("•", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: color,
        ])
    }

    static func claudeSnapshot(
        config: ProviderMenuBarDisplayConfig,
        isStale: Bool = false,
        usage: ClaudeUsageResponse?,
        error: APIError?,
        hasAuthError: Bool,
        hasCredential: Bool,
        secondaryColor: NSColor,
        icon: NSImage?,
        systemStatus: ProviderSystemStatus? = nil,
        renderImages: Bool = true,
        appearance: NSAppearance? = nil,
        availability: QuotaAvailability? = nil,
        accountSwitchReservedWidth: CGFloat? = nil,
        isIdleWithoutUsage: Bool = false
    ) -> MenuBarProviderSnapshot {
        if let accountSwitchReservedWidth, usage == nil {
            let text = isIdleWithoutUsage ? "미확인" : "갱신 중"
            let description = isIdleWithoutUsage ? "선택한 계정의 사용량을 확인하지 못했습니다" : "선택한 계정의 사용량 갱신 중"
            let label = "\(config.kind.displayName) 사용량"
            var renderKey = providerRenderKey(
                kind: .claude, regularText: text, condensedText: text, tooltip: description, resetText: nil,
                showsProviderIcon: config.showIcon, visual: .plain(hasStyleIcon: false), systemStatus: systemStatus,
                accessibilityLabel: label, accessibilityValue: description, isStale: false)
            renderKey.accountSwitchReservedWidth = accountSwitchReservedWidth
            return MenuBarProviderSnapshot(
                kind: .claude, text: text, color: secondaryColor, tooltip: description,
                icon: renderImages && config.showIcon ? icon : nil, styleIcon: nil, resetText: nil,
                systemStatus: systemStatus, accessibilityLabel: label, accessibilityValue: description,
                renderKey: renderKey)
        }
        let limits = usage.map(UsageLimitCatalog.claude) ?? []
        let quota =
            availability
            ?? QuotaAvailability(
                limits: limits, isCurrent: !isStale && !hasAuthError && hasCredential)
        let resolvedProjection = MenuBarQuotaProjection(
            config: config, limits: limits, availability: quota)
        let projection: MenuBarQuotaProjection? =
            config.quotaSelection != nil || config.gaugeSelection != nil || resolvedProjection.hasSelectedIndicators
            ? resolvedProjection : nil
        let status = MenuBarProviderStatusPolicy.claude(
            config: config,
            projection: resolvedProjection,
            usage: usage,
            error: error,
            hasAuthError: hasAuthError,
            hasCredential: hasCredential,
            isStale: isStale,
            secondaryColor: secondaryColor
        )
        let tooltip = staleAnnotatedTooltip(
            [
                status.tooltip, usage == nil ? projection?.tooltip : nil,
                usage != nil && accountSwitchReservedWidth != nil ? "사용량 갱신 중" : nil,
            ]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
            isStale: isStale)
        let reset = usage == nil ? nil : resolvedProjection.resetText
        var renderKey = providerRenderKey(
            kind: .claude,
            regularText: status.text,
            condensedText: status.text,
            tooltip: tooltip,
            resetText: reset,
            showsProviderIcon: config.showIcon,
            visual: .usage(
                config,
                values: (usage.map {
                    [
                        $0.gaugePercentage ?? 0,
                        $0.weeklyPercentage ?? 0,
                        $0.hasSessionWindow ? 1 : 0,
                    ]
                } ?? []) + resolvedProjection.visualValues),
            systemStatus: systemStatus,
            accessibilityLabel: "\(config.kind.displayName) 사용량",
            accessibilityValue: [tooltip, reset].compactMap { $0 }.joined(separator: ", "),
            isStale: isStale
        )
        renderKey.accountSwitchReservedWidth = accountSwitchReservedWidth
        renderKey.quotaIndicators = resolvedProjection.visualIndicators
        return MenuBarProviderSnapshot(
            kind: .claude,
            text: status.text,
            color: status.color,
            tooltip: tooltip,
            icon:
                renderImages && config.showIcon
                ? icon
                : nil,
            styleIcon:
                renderImages
                ? withAppearance(appearance) {
                    if let projection { return styleIcon(projection: projection, config: config) }
                    return styleIcon(usage: usage, config: config)
                }
                : nil,
            resetText: reset,
            systemStatus: systemStatus,
            accessibilityLabel: renderKey.accessibilityLabel,
            accessibilityValue: renderKey.accessibilityValue,
            isStale: isStale,
            renderKey: renderKey
        ).withQuotaUnits(
            storedQuotaUnits(
                projection: resolvedProjection, config: config, enabled: renderImages && usage != nil,
                secondaryColor: secondaryColor,
                appearance: appearance ?? NSAppearance.currentDrawing())
        ).withExhaustedPercentageRanges(resolvedProjection.exhaustedPercentageRanges(colorMode: config.colorMode))
    }

    static func codexSnapshot(
        config: ProviderMenuBarDisplayConfig,
        isStale: Bool = false,
        usage: CodexUsageResponse?,
        error: APIError?,
        hasAuthError: Bool,
        isAuthenticated: Bool,
        secondaryColor: NSColor,
        icon: NSImage?,
        systemStatus: ProviderSystemStatus? = nil,
        renderImages: Bool = true,
        appearance: NSAppearance? = nil,
        availability: QuotaAvailability? = nil
    ) -> MenuBarProviderSnapshot {
        let limits = usage.map(UsageLimitCatalog.codex) ?? []
        let quota =
            availability
            ?? QuotaAvailability(
                limits: limits, isCurrent: !isStale && !hasAuthError && isAuthenticated,
                accountRestriction: usage?.workspaceLimitNotice)
        let resolvedProjection = MenuBarQuotaProjection(
            config: config, limits: limits, codexUsage: usage, availability: quota)
        let projection: MenuBarQuotaProjection? =
            config.quotaSelection != nil || config.gaugeSelection != nil || resolvedProjection.hasSelectedIndicators
            ? resolvedProjection : nil
        let status = MenuBarProviderStatusPolicy.codex(
            config: config,
            projection: resolvedProjection,
            usage: usage,
            error: error,
            hasAuthError: hasAuthError,
            isAuthenticated: isAuthenticated,
            isStale: isStale,
            secondaryColor: secondaryColor
        )
        let tooltip = staleAnnotatedTooltip(
            [status.tooltip, usage == nil ? projection?.tooltip : nil]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
            isStale: isStale)
        let reset = usage == nil ? nil : resolvedProjection.resetText
        var renderKey = providerRenderKey(
            kind: .codex,
            regularText: status.text,
            condensedText: status.text,
            tooltip: tooltip,
            resetText: reset,
            showsProviderIcon: config.showIcon,
            visual: .usage(
                config,
                values: (usage.map {
                    [
                        $0.gaugePercentage ?? 0,
                        $0.weeklyPercentage,
                        $0.hasSessionWindow ? 1 : 0,
                    ]
                } ?? []) + resolvedProjection.visualValues),
            systemStatus: systemStatus,
            accessibilityLabel: "\(config.kind.displayName) 사용량",
            accessibilityValue: [tooltip, reset].compactMap { $0 }.joined(separator: ", "),
            isStale: isStale
        )
        renderKey.quotaIndicators = resolvedProjection.visualIndicators
        return MenuBarProviderSnapshot(
            kind: .codex,
            text: status.text,
            color: status.color,
            tooltip: tooltip,
            icon:
                renderImages && config.showIcon
                ? icon
                : nil,
            styleIcon:
                renderImages
                ? withAppearance(appearance) {
                    if let projection { return styleIcon(projection: projection, config: config) }
                    return styleIcon(usage: usage, config: config)
                }
                : nil,
            resetText: reset,
            systemStatus: systemStatus,
            accessibilityLabel: renderKey.accessibilityLabel,
            accessibilityValue: renderKey.accessibilityValue,
            isStale: isStale,
            renderKey: renderKey
        ).withQuotaUnits(
            storedQuotaUnits(
                projection: resolvedProjection, config: config,
                enabled: renderImages && usage != nil && isAuthenticated, secondaryColor: secondaryColor,
                appearance: appearance ?? NSAppearance.currentDrawing())
        ).withExhaustedPercentageRanges(resolvedProjection.exhaustedPercentageRanges(colorMode: config.colorMode))
    }

    /// Antigravity v2 메뉴바 경로.
    ///
    /// 선택 lane, 수치, reset 문구, 색상 의미와 접근성 문구는 mapper가 만든
    /// presentation에 이미 확정되어 있다. 이 경로는 legacy usage/config 또는
    /// process environment를 다시 해석하지 않고, 그 값을 AppKit 표현으로만 바꾼다.
    static func antigravitySnapshot(
        presentation: AntigravityMenuBarQuotaPresentation,
        context: AntigravityQuotaPresentationContext = .init(),
        icon: NSImage?,
        renderImages: Bool = true,
        appearance: NSAppearance? = nil, design: MenuBarDesign = .modern, colorMode: MenuBarColorMode = .always,
        quotaUnits: [MenuBarQuotaRenderedUnit]? = nil, arrangement: MenuBarQuotaArrangement? = nil
    ) -> MenuBarProviderSnapshot? {
        guard presentation.isVisible else {
            return nil
        }

        let isStale: Bool
        switch context.phase {
        case .stale:
            isStale = true
        case .current, .refreshing:
            isStale = false
        }
        let statusColor = antigravityColor(for: presentation.tone)
        let usesMonochromeGauge =
            colorMode == .monochrome || colorMode == .statusNumber
            || (colorMode == .warningOnly
                && presentation.tone != .warning && presentation.tone != .critical)
        let usesCutoutText =
            colorMode == .monochrome
            || (colorMode == .warningOnly
                && presentation.tone != .warning && presentation.tone != .critical)
        let color: NSColor = usesMonochromeGauge ? .labelColor : statusColor
        let batteryTextColor: NSColor? = colorMode == .statusNumber ? statusColor : nil
        let tooltip = staleAnnotatedTooltip(
            presentation.tooltip,
            isStale: isStale
        )
        let accessibilityValue =
            staleAnnotatedAccessibilityValue(
                presentation.accessibilityValue,
                isStale: isStale
            )
        let renderKey = providerRenderKey(
            kind: .antigravity,
            regularText: presentation.regularText,
            condensedText: presentation.condensedText,
            tooltip: tooltip,
            resetText: nil,
            showsProviderIcon:
                presentation.showsProviderIcon,
            visual: .antigravity(presentation, design: design, colorMode: colorMode, arrangement: arrangement),
            systemStatus: nil,
            accessibilityLabel:
                presentation.accessibilityLabel,
            accessibilityValue: accessibilityValue,
            isStale: isStale
        )
        return MenuBarProviderSnapshot(
            kind: .antigravity,
            regularText: presentation.regularText,
            condensedText: presentation.condensedText,
            color: color,
            tooltip: tooltip,
            icon:
                renderImages
                    && presentation.showsProviderIcon
                ? icon
                : nil,
            styleIcon:
                renderImages
                ? withAppearance(appearance) {
                    if let selected = presentation.gauges {
                        let gauges = selected.map { entry in
                            let warning = entry.tone == .warning || entry.tone == .critical
                            let mono =
                                colorMode == .monochrome || colorMode == .statusNumber
                                || (colorMode == .warningOnly && !warning)
                            let status = antigravityColor(for: entry.tone)
                            return MenuBarIconRenderer.Gauge(
                                value: entry.value, color: mono ? .labelColor : status,
                                monochrome: colorMode == .monochrome || (colorMode == .warningOnly && !warning),
                                textColor: colorMode == .statusNumber ? status : nil, colorMode: colorMode)
                        }
                        return MenuBarIconRenderer.gaugeListIcon(
                            gauges,
                            shape: presentation.style == .none
                                ? .none
                                : presentation.style == .circular ? .circular : .batteryBar,
                            layout: .horizontal, showPercent: presentation.showsGaugePercentage, design: design,
                            showLabels: presentation.showsGaugeLabels)
                    }
                    return antigravityStyleIcon(
                        presentation: presentation, color: color, design: design,
                        cutoutText: usesCutoutText, textColor: batteryTextColor, colorMode: colorMode)
                }
                : nil,
            resetText: nil,
            systemStatus: nil,
            accessibilityLabel: presentation.accessibilityLabel,
            accessibilityValue: accessibilityValue,
            isStale: isStale,
            renderKey: renderKey
        ).withQuotaUnits(quotaUnits)
    }

    static func singleProviderContent(
        snapshot: MenuBarProviderSnapshot,
        secondaryColor: NSColor,
        appearance: NSAppearance
    ) -> MenuBarRenderedContent {
        let valueFont = AppDesign.MenuBar.valueFont(compact: false)
        let resetFont = AppDesign.MenuBar.resetFont(compact: false)
        let elements = renderProviderElements(
            snapshot, text: snapshot.regularText, valueFont: valueFont, resetFont: resetFont,
            secondaryColor: secondaryColor, fallbackColor: secondaryColor, appearance: appearance)
        let image = composeElements(elements, minimumWidth: snapshot.renderKey.accountSwitchReservedWidth ?? 0)
        var content = MenuBarRenderedContent(image: image, metadata: singleProviderMetadata(snapshot))
        if snapshot.kind == .claude, snapshot.renderKey.accountSwitchReservedWidth == nil {
            content.claudeWidth = image.size.width
        }
        return content
    }

    static func singleProviderMetadata(_ snapshot: MenuBarProviderSnapshot) -> MenuBarContentMetadata {
        MenuBarContentMetadata(
            tooltip: providerTooltip(for: snapshot),
            accessibilityLabel: snapshot.accessibilityLabel,
            accessibilityValue: snapshot.accessibilityValue
        )
    }

    static func multipleProviderContent(
        snapshots: [MenuBarProviderSnapshot],
        secondaryColor: NSColor,
        appearance: NSAppearance
    ) -> MenuBarRenderedContent {
        let separatorFont = NSFont.systemFont(ofSize: 11, weight: .regular)
        let valueFont = AppDesign.MenuBar.valueFont(compact: true)
        let resetFont = AppDesign.MenuBar.resetFont(compact: true)
        let resolvedSnapshots = snapshots.filter { $0.kind.isRuntimeProvider }
        var claudeWidth: CGFloat?
        let elements = resolvedSnapshots.enumerated().flatMap { index, snapshot -> [MenuBarElement] in
            var rendered = renderProviderElements(
                snapshot, text: snapshot.condensedText, valueFont: valueFont, resetFont: resetFont,
                secondaryColor: secondaryColor, fallbackColor: snapshot.color, appearance: appearance)
            if let reservedWidth = snapshot.renderKey.accountSwitchReservedWidth {
                rendered = [.image(composeElements(rendered, minimumWidth: reservedWidth))]
            } else if snapshot.kind == .claude {
                claudeWidth = elementsWidth(rendered)
            }
            if index < resolvedSnapshots.count - 1 {
                rendered.append(.text("·", attributes: [.font: separatorFont, .foregroundColor: secondaryColor]))
            }
            return rendered
        }
        var content = MenuBarRenderedContent(
            image: composeElements(elements.isEmpty ? [statusDot(color: secondaryColor)] : elements),
            metadata: multipleProviderMetadata(resolvedSnapshots)
        )
        content.claudeWidth = claudeWidth
        return content
    }

    private static func renderProviderElements(
        _ snapshot: MenuBarProviderSnapshot, text: String?, valueFont: NSFont, resetFont: NSFont,
        secondaryColor: NSColor, fallbackColor: NSColor, appearance: NSAppearance
    ) -> [MenuBarElement] {
        let elements = renderElements(
            for: snapshot, text: text, valueFont: valueFont, resetFont: resetFont,
            secondaryColor: secondaryColor, appearance: appearance)
        return elements.isEmpty ? [statusDot(color: fallbackColor)] : elements
    }

    static func multipleProviderMetadata(_ snapshots: [MenuBarProviderSnapshot]) -> MenuBarContentMetadata {
        let tooltip =
            snapshots
            .map(providerTooltip(for:))
            .joined(separator: "\n")
        let accessibilityLabel = joinedAccessibilityText(
            snapshots.compactMap(\.accessibilityLabel)
        )
        let accessibilityValue = joinedAccessibilityText(
            snapshots.compactMap(\.accessibilityValue)
        )
        return MenuBarContentMetadata(
            tooltip: tooltip,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue
        )
    }

    private static func renderElements(
        for snapshot: MenuBarProviderSnapshot,
        text: String?,
        valueFont: NSFont,
        resetFont: NSFont,
        secondaryColor: NSColor,
        appearance: NSAppearance,
        includeResetText: Bool = true
    ) -> [MenuBarElement] {
        var elements: [MenuBarElement] = []
        if let icon = snapshot.icon {
            let renderedIcon = statusBadgedIcon(icon, for: snapshot, appearance: appearance)
            elements.append(.image(renderedIcon))
        }
        if let units = snapshot.quotaUnits {
            elements += units.map { .image(valueFont.pointSize == 12 ? ($0.condensedImage ?? $0.image) : $0.image) }
        } else {
            if let text, !text.isEmpty {
                let value = NSMutableAttributedString(
                    string: text, attributes: [.font: valueFont, .foregroundColor: snapshot.color])
                for range in snapshot.exhaustedPercentageRanges where range.upperBound <= value.length {
                    value.addAttribute(
                        .foregroundColor, value: ColorProvider.menuBarLimitColor(text: true),
                        range: NSRange(location: range.lowerBound, length: range.count))
                }
                elements.append(.text(value, alignedTo: valueFont))
            }
            if let styleIcon = snapshot.styleIcon {
                elements.append(.image(styleIcon))
            }
        }
        return elements
            + suffixElements(
                for: snapshot, resetFont: resetFont, secondaryColor: secondaryColor,
                includeResetText: includeResetText && snapshot.quotaUnits == nil)
    }

    private static func suffixElements(
        for snapshot: MenuBarProviderSnapshot, resetFont: NSFont, secondaryColor: NSColor, includeResetText: Bool
    ) -> [MenuBarElement] {
        var elements: [MenuBarElement] = []
        if snapshot.isStale {
            elements.append(staleDataIndicator())
        }
        if includeResetText, let resetText = snapshot.resetText {
            elements.append(.text(resetText, attributes: [.font: resetFont, .foregroundColor: secondaryColor]))
        }
        if let badge = snapshot.resetCreditBadge {
            let color: NSColor =
                switch badge.tone {
                case .normal: secondaryColor
                case .new: .systemBlue
                case .expiring: .systemRed
                }
            elements.append(.text(resetCreditBadgeText(badge, font: resetFont, color: color), alignedTo: resetFont))
        }
        if snapshot.icon == nil, let status = snapshot.systemStatus, status.hasIssue {
            elements.append(statusDot(color: statusBadgeColor(for: status.effectiveIndicator)))
        }
        return elements
    }

    static func quotaPreviewLayout(
        snapshot: MenuBarProviderSnapshot, units: [MenuBarQuotaRenderedUnit],
        secondaryColor: NSColor, appearance: NSAppearance
    ) -> MenuBarQuotaPreviewLayout {
        let leading = snapshot.icon.map { statusBadgedIcon($0, for: snapshot, appearance: appearance) }
        let suffix = suffixElements(
            for: snapshot, resetFont: .systemFont(ofSize: 11), secondaryColor: secondaryColor,
            includeResetText: false)
        return MenuBarQuotaPreviewLayout(
            leadingImage: leading, units: units,
            trailingImage: suffix.isEmpty ? nil : composeElements(suffix))
    }

    private static func storedQuotaUnits(
        projection: MenuBarQuotaProjection, config: ProviderMenuBarDisplayConfig, enabled: Bool,
        secondaryColor: NSColor, appearance: NSAppearance
    ) -> [MenuBarQuotaRenderedUnit]? {
        guard enabled, let arrangement = projection.selection.arrangement else { return nil }
        return quotaUnits(
            projection: projection, arrangement: arrangement, config: config, appearance: appearance,
            secondaryColor: secondaryColor)
    }

    static func quotaUnits(
        projection: MenuBarQuotaProjection, arrangement: MenuBarQuotaArrangement,
        config: ProviderMenuBarDisplayConfig, highlightedID: String? = nil, appearance: NSAppearance,
        secondaryColor: NSColor = .secondaryLabelColor
    ) -> [MenuBarQuotaRenderedUnit] {
        let items = arrangement.resolved(selection: projection.selection).orderedIDs.map { id in
            let value = projection.gaugeValue(for: id)
            return MenuBarQuotaRenderItem(
                id: id, title: projection.limit(id)?.title ?? projection.selection.titles[id] ?? "한도",
                gauge: MenuBarIconRenderer.Gauge(
                    value: value,
                    color: MenuBarProviderStatusPolicy.gaugeColor(for: value.usedPercentage, config: config),
                    monochrome: usesCutoutBatteryText(used: value.usedPercentage, mode: config.colorMode),
                    textColor: batteryNumberColor(used: value.usedPercentage, mode: config.colorMode),
                    colorMode: config.colorMode),
                percentageText: projection.displayedPercentage(for: id), resetText: projection.resetText(for: id))
        }
        return quotaUnits(
            items: items, selection: projection.selection, arrangement: arrangement, shape: config.style,
            showGaugePercent: config.showBatteryPercent, showsLabels: config.gaugeSelection?.showsLabels == true,
            design: config.design, highlightedID: highlightedID, appearance: appearance, secondaryColor: secondaryColor)
    }

    static func quotaUnits(
        items: [MenuBarQuotaRenderItem], selection: MenuBarQuotaSelection, arrangement: MenuBarQuotaArrangement,
        shape: MenuBarStyle, showGaugePercent: Bool, showsLabels: Bool, design: MenuBarDesign,
        highlightedID: String? = nil, appearance: NSAppearance, secondaryColor: NSColor = .secondaryLabelColor
    ) -> [MenuBarQuotaRenderedUnit] {
        func item(_ id: String) -> MenuBarQuotaRenderItem {
            items.first { $0.id == id }
                ?? MenuBarQuotaRenderItem(
                    id: id, title: selection.titles[id] ?? "한도",
                    gauge: MenuBarIconRenderer.Gauge(
                        value: MenuBarGaugeValue(
                            id: id, title: selection.titles[id] ?? "한도", usedPercentage: nil, basis: .used),
                        color: .secondaryLabelColor),
                    percentageText: "\(selection.titles[id] ?? "한도") 데이터 없음", resetText: nil)
        }
        let units = arrangement.resolved(selection: selection).units(selection: selection)
        return units.compactMap { unit in
            if shape.gaugeShape == .none,
                !unit.quotaIDs.contains(where: {
                    selection.percentageIDs.contains($0) || selection.resetIDs.contains($0)
                })
            {
                return nil
            }
            let gauges = unit.gaugeIDs.map { id in
                var gauge = item(id).gauge
                if id == highlightedID {
                    gauge = MenuBarIconRenderer.Gauge(
                        value: gauge.value, color: .controlAccentColor,
                        monochrome: gauge.monochrome, textColor: gauge.textColor, colorMode: gauge.colorMode)
                }
                return gauge
            }
            var gauge: NSImage?
            appearance.performAsCurrentDrawingAppearance {
                gauge = MenuBarIconRenderer.gaugeListIcon(
                    gauges, shape: shape.gaugeShape, layout: arrangement.gaugeLayout,
                    showPercent: showGaugePercent, design: design)
            }
            if let original = gauge, let highlightedID, let index = unit.gaugeIDs.firstIndex(of: highlightedID) {
                gauge = NSImage(size: original.size, flipped: false) { bounds in
                    original.draw(in: bounds)
                    NSColor.controlAccentColor.setStroke()
                    let path: NSBezierPath
                    if shape.gaugeShape == .circular {
                        let radius: CGFloat
                        if unit.gaugeIDs.count == 2 && arrangement.gaugeLayout == .concentric {
                            radius =
                                design == .modern
                                ? (index == 0 ? RingGeometry.outerRadius : RingGeometry.innerRadius)
                                : (index == 0 ? 7.75 : 4.5)
                        } else {
                            radius = design == .modern ? RingGeometry.outerRadius : 6.75
                        }
                        path = NSBezierPath(
                            ovalIn: CGRect(
                                x: bounds.midX - radius, y: bounds.midY - radius, width: radius * 2, height: radius * 2)
                        )
                    } else {
                        let layout: BatteryGeometry.Layout =
                            unit.gaugeIDs.count == 2 && arrangement.gaugeLayout == .stacked ? .stacked : .single
                        let body = layout.body(at: layout == .stacked ? 1 - index : 0, design: design)
                        path = NSBezierPath(roundedRect: body.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
                    }
                    path.lineWidth = 1
                    path.setLineDash([1, 2], count: 2, phase: 0)
                    path.stroke()
                    return true
                }
            }
            @MainActor func render(valueSize: CGFloat, resetSize: CGFloat, condensed: Bool) -> (
                NSImage, [MenuBarQuotaHitTarget]
            ) {
                var elements: [MenuBarElement] = []
                var targets: [MenuBarQuotaHitTarget] = []
                var x: CGFloat = 0
                @MainActor func appendText(_ text: String, id: String, size: CGFloat, color: NSColor) {
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: size == valueSize
                            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
                            : NSFont.systemFont(ofSize: size, weight: size == 9 ? .medium : .regular),
                        .foregroundColor: id == highlightedID ? NSColor.controlAccentColor : color,
                    ]
                    if !elements.isEmpty { x += elementSpacing }
                    let width = (text as NSString).size(withAttributes: attrs).width
                    targets.append(
                        .init(id: id, region: .rectangle(CGRect(x: x, y: 0, width: width, height: menuBarHeight))))
                    x += width
                    elements.append(.text(text, attributes: attrs))
                }
                if showsLabels, selection.gaugeIDs.count >= 3 {
                    for value in gauges {
                        appendText(value.value.title, id: value.value.id, size: 9, color: .labelColor)
                    }
                }
                if let gauge {
                    if !elements.isEmpty { x += elementSpacing }
                    let bounds = CGRect(
                        x: x, y: (menuBarHeight - gauge.size.height) / 2,
                        width: gauge.size.width, height: gauge.size.height)
                    if unit.gaugeIDs.count == 2, arrangement.gaugeLayout == .concentric,
                        shape.gaugeShape == .circular
                    {
                        let outer = design == .modern ? CGFloat(7) : CGFloat(7.75)
                        let inner = design == .modern ? CGFloat(3.5) : CGFloat(4.5)
                        let split = (outer + inner) / 2
                        let center = CGPoint(x: bounds.midX, y: bounds.midY)
                        targets += [
                            .init(
                                id: unit.gaugeIDs[1], region: .ring(center: center, innerRadius: 0, outerRadius: split)),
                            .init(
                                id: unit.gaugeIDs[0],
                                region: .ring(center: center, innerRadius: split, outerRadius: outer + 3)),
                        ]
                    } else if unit.gaugeIDs.count == 2, arrangement.gaugeLayout == .stacked {
                        targets += unit.gaugeIDs.enumerated().map { index, id in
                            .init(
                                id: id,
                                region: .rectangle(
                                    CGRect(
                                        x: bounds.minX,
                                        y: bounds.minY + CGFloat(index) * bounds.height / 2,
                                        width: bounds.width, height: bounds.height / 2)))
                        }
                    } else if let id = unit.gaugeIDs.first {
                        targets.append(.init(id: id, region: .rectangle(bounds)))
                    }
                    x = bounds.maxX
                    elements.append(.image(gauge))
                }
                for id in unit.quotaIDs {
                    let value = item(id)
                    if selection.percentageIDs.contains(id),
                        let text = condensed
                            ? value.condensedPercentageText ?? value.percentageText : value.percentageText,
                        !text.isEmpty
                    {
                        let colorMode = value.gauge.colorMode
                        let drawsGauge = shape.gaugeShape != .none && unit.gaugeIDs.contains(id)
                        let emphasizesNumber =
                            value.gauge.value.indicator == .exhausted && colorMode != .monochrome
                            && (colorMode == .statusNumber || !drawsGauge)
                        let color = emphasizesNumber ? ColorProvider.menuBarLimitColor(text: true) : value.gauge.color
                        appendText(text, id: id, size: valueSize, color: color)
                    }
                    if selection.resetIDs.contains(id),
                        let text = condensed ? value.condensedResetText ?? value.resetText : value.resetText,
                        !text.isEmpty
                    {
                        appendText(text, id: id, size: resetSize, color: secondaryColor)
                    }
                }
                if elements.isEmpty, let id = unit.quotaIDs.first {
                    appendText("초기화 미확인", id: id, size: resetSize, color: secondaryColor)
                }
                return (composeElements(elements), targets)
            }
            let regular = render(valueSize: 13, resetSize: 11, condensed: false)
            let condensed = render(valueSize: 12, resetSize: 10, condensed: true)
            let title = unit.quotaIDs.map { item($0).title }
                .joined(separator: " / ")
            return MenuBarQuotaRenderedUnit(
                ids: unit.quotaIDs, image: regular.0, condensedImage: condensed.0, title: title, hitTargets: regular.1)
        }
    }

    private static func staleDataIndicator() -> MenuBarElement {
        .text(
            "◷",
            attributes: [
                .font: NSFont.systemFont(
                    ofSize: 10,
                    weight: .semibold
                ),
                .foregroundColor: NSColor.systemOrange,
            ]
        )
    }

    nonisolated private static func staleAnnotatedTooltip(
        _ tooltip: String,
        isStale: Bool
    ) -> String {
        guard isStale,
            !tooltip.contains(UsageStatusLabel.previousValue)
        else {
            return tooltip
        }
        return "\(tooltip)\n상태: \(UsageStatusLabel.previousValue)"
    }

    nonisolated private static func staleAnnotatedAccessibilityValue(
        _ value: String,
        isStale: Bool
    ) -> String {
        guard isStale,
            !value.contains(UsageStatusLabel.previousValue)
        else {
            return value
        }
        return value.isEmpty
            ? UsageStatusLabel.previousValue
            : "\(value), \(UsageStatusLabel.previousValue)"
    }

    nonisolated private static func joinedAccessibilityText(
        _ values: [String]
    ) -> String? {
        guard !values.isEmpty else {
            return nil
        }
        return values.joined(separator: ", ")
    }

    nonisolated private static func providerTooltip(for snapshot: MenuBarProviderSnapshot) -> String {
        var base = tooltipBlock(name: snapshot.kind.displayName, tooltip: snapshot.tooltip)
        if let badge = snapshot.resetCreditBadge {
            base += "\n초기화권 \(badge.count)개"
        }
        return base
    }

    private static func statusBadgedIcon(
        _ icon: NSImage,
        for snapshot: MenuBarProviderSnapshot,
        appearance: NSAppearance
    ) -> NSImage {
        guard let status = snapshot.systemStatus, status.hasIssue else {
            return icon
        }
        return MenuBarIconFactory.badgedIcon(
            icon,
            indicator: status.effectiveIndicator,
            appearance: appearance
        )
    }

    private static func statusBadgeColor(for indicator: StatusIndicator) -> NSColor {
        switch indicator {
        case .none:
            return .clear
        case .minor:
            return .systemOrange
        case .major, .critical:
            return .systemRed
        }
    }

    /// 마지막 성공 데이터를 표시 중인데 최근 갱신이 실패한 경우 tooltip에 붙는 안내.
    /// 멀티 프로바이더 tooltip 블록: 첫 줄은 "이름: 수치 요약", 경고 줄들은 들여쓰기로 소속을 표시.
    /// 예)
    ///   Claude: 현재 85% · 주간 52%
    ///      ⚠ 갱신 지연(일시 오류) — 마지막 성공 데이터 표시 중
    ///   Codex: 주간 12%
    nonisolated private static func tooltipBlock(name: String, tooltip: String) -> String {
        let lines = tooltip.components(separatedBy: "\n")
        guard let first = lines.first, !first.isEmpty else { return name }
        var block = "\(name): \(first)"
        for line in lines.dropFirst() where !line.isEmpty {
            block += "\n   \(line)"
        }
        return block
    }

    private static func providerRenderKey(
        kind: AppProviderKind,
        regularText: String?,
        condensedText: String?,
        tooltip: String,
        resetText: String?,
        showsProviderIcon: Bool,
        visual: MenuBarProviderRenderKey.Visual,
        systemStatus: ProviderSystemStatus?,
        accessibilityLabel: String?,
        accessibilityValue: String?,
        isStale: Bool
    ) -> MenuBarProviderRenderKey {
        MenuBarProviderRenderKey(
            kind: kind,
            regularText: regularText,
            condensedText: condensedText,
            tooltip: tooltip,
            resetText: resetText,
            showsProviderIcon: showsProviderIcon,
            visual: visual,
            statusIndicator:
                systemStatus?.effectiveIndicator,
            systemStatusSummary:
                systemStatus?.hasIssue == true
                ? systemStatus?.menuBarSummary
                : nil,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            isStale: isStale
        )
    }

    private static func styleIcon(projection: MenuBarQuotaProjection, config: ProviderMenuBarDisplayConfig) -> NSImage?
    {
        guard !projection.selection.gaugeIDs.isEmpty else { return nil }
        let primary = projection.primary?.usedPercentage
        if config.gaugeSelection != nil || projection.hasSelectedIndicators {
            let layout = config.gaugeSelection?.layout ?? MenuBarGaugeLayout.legacy(config.style)
            let gauges = projection.gauges.map { value in
                MenuBarIconRenderer.Gauge(
                    value: value,
                    color: MenuBarProviderStatusPolicy.gaugeColor(for: value.usedPercentage, config: config),
                    monochrome: usesCutoutBatteryText(used: value.usedPercentage, mode: config.colorMode),
                    textColor: batteryNumberColor(used: value.usedPercentage, mode: config.colorMode),
                    colorMode: config.colorMode)
            }
            return MenuBarIconRenderer.gaugeListIcon(
                gauges, shape: config.style, layout: layout,
                showPercent: config.showBatteryPercent, design: config.design,
                showLabels: config.gaugeSelection?.showsLabels == true)
        }
        if projection.selection.gaugeIDs.count == 1,
            config.style == .dualBattery || config.style == .sideBySideBattery || config.style == .concentricRings
        {
            return weeklyOnlyStyleIcon(weekly: primary, config: config)
        }
        return styleIcon(
            primary: primary, secondary: projection.secondary?.usedPercentage, config: config,
            metric: (primary, MenuBarProviderStatusPolicy.gaugeColor(for: primary, config: config)))
    }

    private static func styleIcon(usage: ClaudeUsageResponse?, config: ProviderMenuBarDisplayConfig) -> NSImage? {
        guard let usage else { return nil }
        let primary = usage.gaugePercentage
        let secondary = usage.weeklyPercentage
        if !usage.hasSessionWindow {
            return weeklyOnlyStyleIcon(weekly: secondary, config: config)
        }
        return styleIcon(
            primary: primary,
            secondary: secondary,
            config: config,
            metric: resolvedMetric(primary: primary, secondary: secondary, config: config)
        )
    }

    private static func styleIcon(usage: CodexUsageResponse?, config: ProviderMenuBarDisplayConfig) -> NSImage? {
        guard let usage else { return nil }
        // 세션 창이 없으면 주간 게이지를 primary 자리에 사용 (0% 오인 방지)
        let primary = usage.gaugePercentage
        let secondary = usage.weeklyWindow?.utilization
        if !usage.hasSessionWindow {
            return weeklyOnlyStyleIcon(weekly: secondary, config: config)
        }
        return styleIcon(
            primary: primary,
            secondary: secondary,
            config: config,
            metric: resolvedMetric(primary: primary, secondary: secondary, config: config)
        )
    }

    // 5시간 창이 없는 응답은 주간 게이지 하나로 그린다(0% 오인 방지).
    private static func weeklyOnlyStyleIcon(weekly: Double?, config: ProviderMenuBarDisplayConfig) -> NSImage? {
        let value = config.usageValueBasis.percentage(fromUsed: weekly)
        let color = MenuBarProviderStatusPolicy.gaugeColor(for: weekly, config: config)
        switch config.style {
        case .none:
            return nil
        case .batteryBar, .dualBattery, .sideBySideBattery:
            return MenuBarIconRenderer.batteryIcon(
                percentage: value,
                color: color,
                showPercent: config.showBatteryPercent, design: config.design,
                monochrome: usesCutoutBatteryText(used: weekly, mode: config.colorMode),
                textColor: batteryNumberColor(used: weekly, mode: config.colorMode)
            )
        case .circular, .concentricRings:
            return MenuBarIconRenderer.circularRingIcon(percentage: value, color: color, design: config.design)
        }
    }

    private static func antigravityStyleIcon(
        presentation: AntigravityMenuBarQuotaPresentation,
        color: NSColor, design: MenuBarDesign, cutoutText: Bool, textColor: NSColor?, colorMode: MenuBarColorMode
    ) -> NSImage? {
        guard let percentage = presentation.gaugePercentage else {
            return nil
        }

        let gauge = MenuBarIconRenderer.Gauge(
            value: MenuBarGaugeValue(
                id: presentation.selectedLaneID?.rawValue ?? "", title: "", usedPercentage: percentage,
                basis: .used, indicator: presentation.selectedIndicator),
            color: color, monochrome: cutoutText, textColor: textColor, colorMode: colorMode)
        return MenuBarIconRenderer.gaugeListIcon(
            [gauge],
            shape: presentation.style == .none
                ? .none
                : presentation.style == .circular ? .circular : .batteryBar,
            layout: .horizontal, showPercent: presentation.showsGaugePercentage, design: design)
    }

    private static func antigravityColor(
        for tone: AntigravityQuotaRiskTone
    ) -> NSColor {
        switch tone {
        case .neutral:
            return .secondaryLabelColor
        case .healthy:
            return .systemGreen
        case .attention:
            return .systemYellow
        case .warning:
            return .systemOrange
        case .critical:
            return .systemRed
        }
    }

    private static func usesCutoutBatteryText(used: Double?, mode: MenuBarColorMode) -> Bool {
        mode == .monochrome || (mode == .warningOnly && (used ?? 0) < MenuBarColorMode.warningThreshold)
    }

    private static func batteryNumberColor(used: Double?, mode: MenuBarColorMode) -> NSColor? {
        guard mode == .statusNumber, let used, used.isFinite else { return nil }
        return ColorProvider.nsStatusColor(for: used)
    }

    private static func styleIcon(
        primary: Double?,
        secondary: Double?,
        config: ProviderMenuBarDisplayConfig,
        metric: (percentage: Double?, color: NSColor)
    ) -> NSImage? {
        let primaryColor = MenuBarProviderStatusPolicy.gaugeColor(for: primary, config: config)
        let secondaryColor = MenuBarProviderStatusPolicy.gaugeColor(for: secondary, config: config)
        let circularValue = config.usageValueBasis.percentage(fromUsed: metric.percentage)
        let outer = config.usageValueBasis.percentage(fromUsed: primary)
        let inner = config.usageValueBasis.percentage(fromUsed: secondary)

        switch config.style {
        case .none:
            return nil
        case .batteryBar:
            return MenuBarIconRenderer.batteryIcon(
                percentage: circularValue,
                color: metric.color,
                showPercent: config.showBatteryPercent, design: config.design,
                monochrome: usesCutoutBatteryText(used: metric.percentage, mode: config.colorMode),
                textColor: batteryNumberColor(used: metric.percentage, mode: config.colorMode)
            )
        case .circular:
            return MenuBarIconRenderer.circularRingIcon(
                percentage: circularValue, color: metric.color, design: config.design)
        case .concentricRings:
            return MenuBarIconRenderer.concentricRingsIcon(
                outerPercent: outer,
                innerPercent: inner,
                outerColor: primaryColor,
                innerColor: secondaryColor, design: config.design
            )
        case .dualBattery:
            return MenuBarIconRenderer.dualBatteryIcon(
                topPercent: outer,
                bottomPercent: inner,
                topColor: primaryColor,
                bottomColor: secondaryColor, design: config.design
            )
        case .sideBySideBattery:
            return MenuBarIconRenderer.sideBySideBatteryIcon(
                leftPercent: outer,
                rightPercent: inner,
                leftColor: primaryColor,
                rightColor: secondaryColor,
                showPercent: config.showBatteryPercent, design: config.design,
                monochrome: usesCutoutBatteryText(used: primary, mode: config.colorMode),
                rightMonochrome: usesCutoutBatteryText(used: secondary, mode: config.colorMode),
                leftTextColor: batteryNumberColor(used: primary, mode: config.colorMode),
                rightTextColor: batteryNumberColor(used: secondary, mode: config.colorMode)
            )
        }
    }

    private static func resolvedMetric(
        primary: Double?,
        secondary: Double?,
        config: ProviderMenuBarDisplayConfig
    ) -> (percentage: Double?, color: NSColor) {
        switch config.iconMetric {
        case .fiveHour:
            return (primary, MenuBarProviderStatusPolicy.gaugeColor(for: primary, config: config))
        case .weekly:
            return (secondary, MenuBarProviderStatusPolicy.gaugeColor(for: secondary, config: config))
        }
    }

    private static func elementsWidth(_ elements: [MenuBarElement]) -> CGFloat {
        var totalWidth: CGFloat = 0
        for (index, element) in elements.enumerated() {
            if index > 0 { totalWidth += elementSpacing }
            if let image = element.image {
                totalWidth += image.size.width
            } else if let text = element.text {
                totalWidth += text.size().width
            }
        }

        return totalWidth
    }

    private static func composeElements(_ elements: [MenuBarElement], minimumWidth: CGFloat = 0) -> NSImage {
        let width = max(elementsWidth(elements), minimumWidth)
        let image = NSImage(size: NSSize(width: width, height: menuBarHeight), flipped: false) { _ in
            var x: CGFloat = 0
            for (index, element) in elements.enumerated() {
                if index > 0 { x += elementSpacing }
                if let elementImage = element.image {
                    let y = (menuBarHeight - elementImage.size.height) / 2
                    elementImage.draw(in: NSRect(x: x, y: y, width: elementImage.size.width, height: elementImage.size.height))
                    x += elementImage.size.width
                } else if let text = element.text {
                    x += drawCentered(text, alignedTo: element.alignmentFont, x: x)
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// 숫자 높이(cap height)의 가운데를 메뉴바 가운데에 맞춰 그리고 너비를 돌려준다. 줄 높이로 가운데를 잡으면
    /// 아래쪽 여백(descender) 때문에 글자가 로고보다 0.7pt쯤 내려가고, 글자 크기마다 기준선이 달라진다.
    @discardableResult
    private static func drawCentered(_ text: NSAttributedString, alignedTo font: NSFont?, x: CGFloat) -> CGFloat {
        let font = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let size = text.size()
        let baseline = (menuBarHeight - font.capHeight) / 2
        // usesLineFragmentOrigin 없이 그리면 사각형의 원점이 기준선이다.
        text.draw(with: NSRect(x: x, y: baseline, width: size.width, height: size.height), options: [])
        return size.width
    }

    private static func resetCreditBadgeText(
        _ badge: MenuBarResetCreditBadge, font: NSFont, color: NSColor
    ) -> NSAttributedString {
        let fit = ResetCreditSymbol.fit(to: font)
        let text = NSMutableAttributedString(
            string: MenuBarResetCreditBadge.symbol,
            attributes: [
                .font: font.withSize(fit.pointSize), .foregroundColor: color, .baselineOffset: fit.baselineOffset,
            ])
        text.append(NSAttributedString(string: "\(badge.count)", attributes: [.font: font, .foregroundColor: color]))
        return text
    }
}
