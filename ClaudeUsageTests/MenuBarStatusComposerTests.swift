import AppKit
import XCTest
@testable import ClaudeUsage

@MainActor
final class MenuBarStatusComposerTests: XCTestCase {
    func testClaudeAccountSwitchReservesWidthInSingleAndMultipleProviderLayouts() throws {
        let appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let color = NSColor.secondaryLabelColor
        let config = ProviderMenuBarDisplayConfig(
            kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
            showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
            circularDisplayMode: .usage, iconMetric: .fiveHour)
        let previous = MenuBarProviderSnapshot(
            kind: .claude, regularText: "5시간 42% 주간 71%", condensedText: "42% 71%", color: color,
            tooltip: "이전 계정", icon: nil, styleIcon: nil, resetText: "18:39", systemStatus: nil,
            accessibilityLabel: nil, accessibilityValue: "42% 71%")
        let codex = MenuBarProviderSnapshot(
            kind: .codex, text: "35%", color: color, tooltip: "Codex 35%", icon: nil, styleIcon: nil,
            resetText: nil, systemStatus: nil, accessibilityValue: "Codex 35%")

        func render(_ claude: MenuBarProviderSnapshot, compact: Bool) -> MenuBarRenderedContent {
            compact
                ? MenuBarStatusComposer.multipleProviderContent(
                    snapshots: [claude, codex], secondaryColor: color, appearance: appearance)
                : MenuBarStatusComposer.singleProviderContent(
                    snapshot: claude, secondaryColor: color, appearance: appearance)
        }

        for compact in [false, true] {
            let oldContent = render(previous, compact: compact)
            let pending = MenuBarStatusComposer.claudeSnapshot(
                config: config, isStale: true, usage: nil, error: nil, hasAuthError: false, hasCredential: false,
                secondaryColor: color, icon: nil, appearance: appearance,
                accountSwitchReservedWidth: try XCTUnwrap(oldContent.claudeWidth)
            )
            .withResetCreditBadge(.init(count: 3, tone: .new))
            let content = render(pending, compact: compact)
            XCTAssertEqual(content.image.size.width, oldContent.image.size.width, accuracy: 0.01)
            XCTAssertNil(content.claudeWidth)
            XCTAssertEqual(pending.text, "갱신 중")
            XCTAssertTrue(content.accessibilityValue?.contains("선택한 계정의 사용량 갱신 중") == true)
            XCTAssertFalse(content.tooltip.contains("이전 계정"))
            XCTAssertFalse(content.tooltip.contains("초기화권"))
            XCTAssertEqual(content.accessibilityValue?.contains("Codex 35%"), compact)

            let unavailable = MenuBarStatusComposer.claudeSnapshot(
                config: config, usage: nil, error: nil, hasAuthError: false, hasCredential: true,
                secondaryColor: color, icon: nil, appearance: appearance,
                accountSwitchReservedWidth: try XCTUnwrap(oldContent.claudeWidth), isIdleWithoutUsage: true)
            XCTAssertEqual(unavailable.text, "미확인")
            XCTAssertFalse(unavailable.tooltip.contains("갱신 중"))
            XCTAssertEqual(
                render(unavailable, compact: compact).image.size.width, oldContent.image.size.width, accuracy: 0.01)
        }
    }

    func testClaudeAccountSwitchCanShowAvailableUsage() {
        let config = ProviderMenuBarDisplayConfig(
            kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
            showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
            circularDisplayMode: .usage, iconMetric: .fiveHour)
        let snapshot = MenuBarStatusComposer.claudeSnapshot(
            config: config, usage: ClaudeUsageResponse(fiveHour: .init(utilization: 42, resetsAt: nil), sevenDay: nil),
            error: nil, hasAuthError: false, hasCredential: true, secondaryColor: .secondaryLabelColor,
            icon: nil, renderImages: false, accountSwitchReservedWidth: 90)
        XCTAssertEqual(snapshot.text, "42%")
        XCTAssertEqual(snapshot.renderKey.accountSwitchReservedWidth, 90)
        XCTAssertTrue(snapshot.tooltip.contains("사용량 갱신 중"))
    }

    func testMissingClaudeExecutablePreservesMenuBarNumberAndExplainsTheFailure() {
        let snapshot = MenuBarStatusComposer.claudeSnapshot(
            config: ProviderMenuBarDisplayConfig(
                kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
                showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
                circularDisplayMode: .usage, iconMetric: .fiveHour),
            usage: ClaudeUsageResponse(fiveHour: .init(utilization: 42, resetsAt: nil), sevenDay: nil),
            error: .claudeCodeExecutableNotFound, hasAuthError: false, hasCredential: false,
            secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false)

        XCTAssertEqual(snapshot.text, "42%")
        XCTAssertTrue(snapshot.tooltip.contains(ClaudeCodeCredentialIssue.executableNotFoundMessage))
        XCTAssertTrue(snapshot.tooltip.contains(ClaudeCodeCredentialIssue.executableNotFoundGuidance))
        XCTAssertTrue(snapshot.tooltip.contains("마지막 성공 데이터 표시 중"))
        XCTAssertFalse(snapshot.tooltip.contains("로그인 만료"))
    }

    func testMissingClaudeExecutableWithoutHistoryExplainsTheFailure() {
        let snapshot = claudeCredentialSnapshot(usage: nil, error: .claudeCodeExecutableNotFound)

        XCTAssertEqual(snapshot.text, "오류")
        XCTAssertTrue(snapshot.tooltip.contains(ClaudeCodeCredentialIssue.executableNotFoundMessage))
        XCTAssertTrue(snapshot.tooltip.contains(ClaudeCodeCredentialIssue.executableNotFoundGuidance))
        XCTAssertFalse(snapshot.tooltip.contains("로그인 필요"))
        XCTAssertFalse(snapshot.tooltip.contains("마지막 성공 데이터 표시 중"))
    }

    func testClaudeAndCodexMarkPreviousValueOnlyWhenStale() throws {
        let usage = ClaudeUsageResponse(fiveHour: .init(utilization: 42, resetsAt: nil), sevenDay: nil)
        func claude(isStale: Bool) -> MenuBarProviderSnapshot {
            MenuBarStatusComposer.claudeSnapshot(
                config: ProviderMenuBarDisplayConfig(
                    kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
                    showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
                    circularDisplayMode: .usage, iconMetric: .fiveHour),
                isStale: isStale, usage: usage, error: .networkError("fixture"), hasAuthError: false,
                hasCredential: true, secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false)
        }
        XCTAssertFalse(claude(isStale: false).isStale)
        XCTAssertFalse(claude(isStale: false).tooltip.contains("갱신 지연"))
        XCTAssertTrue(claude(isStale: true).isStale)
        XCTAssertTrue(claude(isStale: true).tooltip.contains("갱신 지연"))

        let codexUsage = try JSONDecoder().decode(
            CodexUsageResponse.self,
            from: Data(#"{"rate_limit":{"primary_window":{"used_percent":42,"limit_window_seconds":18000}}}"#.utf8))
        let codex = MenuBarStatusComposer.codexSnapshot(
            config: ProviderMenuBarDisplayConfig(
                kind: .codex, showIcon: false, style: .none, percentageDisplay: .fiveHour,
                showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
                circularDisplayMode: .usage, iconMetric: .fiveHour),
            isStale: true, usage: codexUsage, error: .networkError("fixture"), hasAuthError: false,
            isAuthenticated: true, secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false)
        XCTAssertTrue(codex.isStale)
    }

    func testMissingClaudeCredentialWithoutFailureStillRequestsLogin() {
        let snapshot = claudeCredentialSnapshot(usage: nil, error: nil)

        XCTAssertEqual(snapshot.text, "로그인")
        XCTAssertEqual(snapshot.tooltip, "로그인 필요")
    }

    private func claudeCredentialSnapshot(
        usage: ClaudeUsageResponse?, error: APIError?
    ) -> MenuBarProviderSnapshot {
        MenuBarStatusComposer.claudeSnapshot(
            config: ProviderMenuBarDisplayConfig(
                kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
                showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
                circularDisplayMode: .usage, iconMetric: .fiveHour),
            usage: usage, error: error, hasAuthError: false, hasCredential: false,
            secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false)
    }

    func testClaudeFiveHourResetDoesNotSubstituteWeeklyWhenResetIsMissing() {
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 100, resetsAt: nil),
            sevenDay: .init(utilization: 82, resetsAt: "2030-01-04T18:39:00Z"))
        let fiveHour = claudeResetSnapshot(usage: usage, resetDisplay: .fiveHour)
        let weekly = claudeResetSnapshot(usage: usage, resetDisplay: .weekly)

        XCTAssertEqual(fiveHour.text, "100%")
        XCTAssertNil(fiveHour.resetText)
        XCTAssertNil(fiveHour.renderKey.resetText)
        XCTAssertNotNil(weekly.resetText)
        XCTAssertNotEqual(fiveHour.renderKey, weekly.renderKey)
        XCTAssertTrue(fiveHour.tooltip.contains("5시간: 100%"))
        XCTAssertTrue(fiveHour.tooltip.contains("주간: 82%"))
    }

    func testClaudeFiveHourResetStaysAbsentWithWeeklyOnlyUsageWithoutChangingNumberFallback() {
        let usage = ClaudeUsageResponse(
            fiveHour: nil, sevenDay: .init(utilization: 82, resetsAt: "2030-01-04T18:39:00Z"))
        let fiveHour = claudeResetSnapshot(usage: usage, resetDisplay: .fiveHour)
        let weekly = claudeResetSnapshot(usage: usage, resetDisplay: .weekly)
        let both = claudeResetSnapshot(usage: usage, resetDisplay: .dual)

        XCTAssertEqual(fiveHour.text, "82%", "숫자의 기존 주간 대체 표시는 유지한다")
        XCTAssertNil(fiveHour.resetText)
        XCTAssertFalse(fiveHour.tooltip.contains("5시간"))
        XCTAssertTrue(fiveHour.tooltip.contains("주간 82%"))
        XCTAssertNotNil(weekly.resetText)
        XCTAssertEqual(both.resetText, weekly.resetText)
        let empty = claudeResetSnapshot(
            usage: ClaudeUsageResponse(fiveHour: nil, sevenDay: nil), resetDisplay: .fiveHour)
        XCTAssertEqual(empty.text, "—")
        XCTAssertNil(empty.resetText)
        XCTAssertEqual(empty.tooltip, "데이터 없음")
    }

    func testClaudeResetSelectionIsIndependentOfGaugeAndPercentageMetrics() throws {
        let fiveReset = "2030-01-02T14:22:00Z"
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 42, resetsAt: fiveReset),
            sevenDay: .init(utilization: 82, resetsAt: "2030-01-04T18:39:00Z"))
        let fiveHour = claudeResetSnapshot(
            usage: usage, resetDisplay: .fiveHour, percentageDisplay: .weekly, iconMetric: .weekly)
        let weekly = claudeResetSnapshot(
            usage: usage, resetDisplay: .weekly, percentageDisplay: .fiveHour, iconMetric: .fiveHour)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        let expected = formatter.string(from: try XCTUnwrap(ISO8601DateFormatter().date(from: fiveReset)))

        XCTAssertEqual(fiveHour.text, "82%")
        XCTAssertEqual(fiveHour.resetText, expected)
        XCTAssertEqual(fiveHour.renderKey.resetText, expected)
        XCTAssertEqual(weekly.text, "42%")
        XCTAssertNotEqual(fiveHour.resetText, weekly.resetText)
        XCTAssertNotEqual(fiveHour.renderKey, weekly.renderKey)
        let invalid = claudeResetSnapshot(
            usage: ClaudeUsageResponse(
                fiveHour: .init(utilization: 42, resetsAt: "invalid-fixture-reset"), sevenDay: usage.sevenDay),
            resetDisplay: .fiveHour)
        XCTAssertNil(invalid.resetText)
    }

    private func claudeResetSnapshot(
        usage: ClaudeUsageResponse, resetDisplay: ResetTimeDisplay,
        percentageDisplay: PercentageDisplay = .fiveHour, iconMetric: IconMetric = .fiveHour
    ) -> MenuBarProviderSnapshot {
        MenuBarStatusComposer.claudeSnapshot(
            config: ProviderMenuBarDisplayConfig(
                kind: .claude, showIcon: false, style: .none, percentageDisplay: percentageDisplay,
                showBatteryPercent: false, resetTimeDisplay: resetDisplay, timeFormat: .h24,
                circularDisplayMode: .usage, iconMetric: iconMetric, basisOverride: .used),
            usage: usage, error: nil, hasAuthError: false, hasCredential: true,
            secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false)
    }

    func testStatusBadgeOutlineStaysInsideMenuBarIconCanvas() {
        let size = NSSize(width: 18, height: 18)

        for indicator in [StatusIndicator.minor, .critical] {
            let badge = MenuBarIconFactory.statusBadgeRect(
                for: size,
                indicator: indicator
            )
            let outline = badge.insetBy(dx: -1, dy: -1)

            XCTAssertGreaterThanOrEqual(outline.minX, 0)
            XCTAssertGreaterThanOrEqual(outline.minY, 0)
            XCTAssertLessThanOrEqual(outline.maxX, size.width)
            XCTAssertLessThanOrEqual(outline.maxY, size.height)
        }
    }

    func testCodexMenuBarAssetUsesSuppliedAquaAndDarkAquaAppearances() throws {
        let source = try XCTUnwrap(codexAssetImage())
        let aqua = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkAqua = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let size = NSSize(width: 18, height: 18)

        let lightIcon = MenuBarIconFactory.rasterizedIcon(
            source,
            size: size,
            appearance: aqua
        )
        let darkIcon = MenuBarIconFactory.rasterizedIcon(
            source,
            size: size,
            appearance: darkAqua
        )

        XCTAssertLessThan(try averageOpaqueLuminance(of: lightIcon), 0.25)
        XCTAssertGreaterThan(try averageOpaqueLuminance(of: darkIcon), 0.75)
    }

    func testResetCreditBadgeChangesRenderKeyAndTooltip() {
        let snapshot = MenuBarStatusComposer.claudeSnapshot(
            config: ProviderMenuBarDisplayConfig(
                kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
                showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
                circularDisplayMode: .usage, iconMetric: .fiveHour, colorMode: .always),
            usage: ClaudeUsageResponse(fiveHour: UsageWindow(utilization: 40, resetsAt: nil), sevenDay: nil),
            error: nil, hasAuthError: false, hasCredential: true, secondaryColor: .secondaryLabelColor, icon: nil)
        let normal = snapshot.withResetCreditBadge(MenuBarResetCreditBadge(count: 1, tone: .normal))
        let expiring = snapshot.withResetCreditBadge(MenuBarResetCreditBadge(count: 1, tone: .expiring))

        XCTAssertNotEqual(snapshot.renderKey, normal.renderKey)
        XCTAssertNotEqual(normal.renderKey, expiring.renderKey)
        let content = MenuBarStatusComposer.singleProviderContent(
            snapshot: normal, secondaryColor: .secondaryLabelColor, appearance: NSAppearance(named: .aqua)!)
        XCTAssertTrue(content.tooltip.contains("초기화권 1개"))
        XCTAssertGreaterThan(
            content.image.size.width,
            MenuBarStatusComposer.singleProviderContent(
                snapshot: snapshot, secondaryColor: .secondaryLabelColor, appearance: NSAppearance(named: .aqua)!
            ).image.size.width)
    }

    func testSelectedResetCreditBadgeStaysVisibleWhenRefreshingReservesWidth() throws {
        let config = ProviderMenuBarDisplayConfig(
            kind: .claude, showIcon: false, style: .none, percentageDisplay: .fiveHour,
            showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
            circularDisplayMode: .usage, iconMetric: .fiveHour, colorMode: .always)
        let refreshing = MenuBarStatusComposer.claudeSnapshot(
            config: config, usage: .init(fiveHour: .init(utilization: 40, resetsAt: nil), sevenDay: nil),
            error: nil, hasAuthError: false, hasCredential: true, secondaryColor: .secondaryLabelColor,
            icon: nil, accountSwitchReservedWidth: 80)
        let appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let badge = MenuBarResetCreditBadge(count: 3, tone: .normal)
        let content = MenuBarStatusComposer.singleProviderContent(
            snapshot: refreshing.withResetCreditBadge(badge), secondaryColor: .secondaryLabelColor,
            appearance: appearance)
        XCTAssertGreaterThanOrEqual(content.image.size.width, 80)
        XCTAssertTrue(content.tooltip.contains("초기화권 3개"))
        XCTAssertTrue(content.accessibilityValue?.contains("초기화권 3개") == true)
        XCTAssertFalse(
            MenuBarStatusComposer.singleProviderMetadata(
                refreshing.withResetCreditBadge(nil)
            ).tooltip.contains("초기화권"))
    }

    func testMenuBarColorModeControlsGaugeColor() {
        func claudeColor(percentage: Double, mode: MenuBarColorMode) -> NSColor {
            let usage = ClaudeUsageResponse(
                fiveHour: UsageWindow(utilization: percentage, resetsAt: nil),
                sevenDay: nil
            )
            return MenuBarStatusComposer.claudeSnapshot(
                config: ProviderMenuBarDisplayConfig(
                    kind: .claude,
                    showIcon: false,
                    style: .none,
                    percentageDisplay: .fiveHour,
                    showBatteryPercent: false,
                    resetTimeDisplay: .none,
                    timeFormat: .h24,
                    circularDisplayMode: .usage,
                    iconMetric: .fiveHour,
                    colorMode: mode
                ),
                usage: usage,
                error: nil,
                hasAuthError: false,
                hasCredential: true,
                secondaryColor: .secondaryLabelColor,
                icon: nil
            ).color
        }

        // always: 임계값 색상 그대로
        XCTAssertTrue(claudeColor(percentage: 55, mode: .always).isEqual(NSColor.systemYellow))
        // warningOnly: 75 미만은 모노크롬, 이상은 색상
        XCTAssertTrue(claudeColor(percentage: 55, mode: .warningOnly).isEqual(NSColor.labelColor))
        XCTAssertTrue(claudeColor(percentage: 92, mode: .warningOnly).isEqual(NSColor.systemRed))
        // monochrome: 항상 모노크롬
        XCTAssertTrue(claudeColor(percentage: 92, mode: .monochrome).isEqual(NSColor.labelColor))
    }

    func testStatusNumberModeColorsOnlyBatteryNumber() throws {
        let usage = ClaudeUsageResponse(
            fiveHour: UsageWindow(utilization: 92, resetsAt: nil),
            sevenDay: nil
        )

        func snapshot(style: MenuBarStyle, mode: MenuBarColorMode) -> MenuBarProviderSnapshot {
            MenuBarStatusComposer.claudeSnapshot(
                config: ProviderMenuBarDisplayConfig(
                    kind: .claude,
                    showIcon: false,
                    style: style,
                    percentageDisplay: .fiveHour,
                    showBatteryPercent: true,
                    resetTimeDisplay: .none,
                    timeFormat: .h24,
                    circularDisplayMode: .usage,
                    iconMetric: .fiveHour,
                    colorMode: mode
                ),
                usage: usage,
                error: nil,
                hasAuthError: false,
                hasCredential: true,
                secondaryColor: .secondaryLabelColor,
                icon: nil
            )
        }

        let statusNumberBattery = snapshot(style: .batteryBar, mode: .statusNumber)
        let monochromeBattery = snapshot(style: .batteryBar, mode: .monochrome)
        XCTAssertTrue(statusNumberBattery.color.isEqual(NSColor.labelColor))
        XCTAssertNotEqual(
            try XCTUnwrap(statusNumberBattery.styleIcon?.tiffRepresentation),
            try XCTUnwrap(monochromeBattery.styleIcon?.tiffRepresentation),
            "status-number mode should change the battery number without coloring the separate percentage"
        )

        let statusNumberRing = snapshot(style: .circular, mode: .statusNumber)
        let monochromeRing = snapshot(style: .circular, mode: .monochrome)
        XCTAssertEqual(
            try XCTUnwrap(statusNumberRing.styleIcon?.tiffRepresentation),
            try XCTUnwrap(monochromeRing.styleIcon?.tiffRepresentation),
            "gauges without an internal number should remain monochrome"
        )
    }

    func testAntigravityV2HiddenPresentationProducesNoSnapshot() {
        let presentation = makeAntigravityMenuBarPresentation(
            isVisible: false
        )

        XCTAssertNil(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: presentation,
                icon: NSImage(size: NSSize(width: 18, height: 18))
            )
        )
    }

    func testAntigravityV2SnapshotPreservesPresentationTextAndAccessibility() throws {
        let presentation = makeAntigravityMenuBarPresentation(
            showsProviderIcon: false,
            style: .none,
            regularText: "Claude·GPT · 주간 68% 월요일 09:00",
            condensedText: "68%",
            gaugePercentage: 91,
            showsGaugePercentage: true,
            tooltip: "typed tooltip",
            tone: .warning,
            accessibilityLabel: "typed accessibility label",
            accessibilityValue: "typed accessibility value"
        )
        let snapshot = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: presentation,
                icon: NSImage(size: NSSize(width: 18, height: 18))
            )
        )

        XCTAssertEqual(
            snapshot.regularText,
            "Claude·GPT · 주간 68% 월요일 09:00"
        )
        XCTAssertEqual(snapshot.condensedText, "68%")
        XCTAssertEqual(
            snapshot.text,
            "Claude·GPT · 주간 68% 월요일 09:00"
        )
        XCTAssertTrue(snapshot.color.isEqual(NSColor.systemOrange))
        XCTAssertEqual(snapshot.tooltip, "typed tooltip")
        XCTAssertNil(snapshot.icon)
        XCTAssertNil(snapshot.styleIcon)
        XCTAssertNil(snapshot.resetText)
        XCTAssertEqual(
            snapshot.accessibilityLabel,
            "typed accessibility label"
        )
        XCTAssertEqual(
            snapshot.accessibilityValue,
            "typed accessibility value"
        )

        let content = MenuBarStatusComposer.singleProviderContent(
            snapshot: snapshot,
            secondaryColor: .secondaryLabelColor,
            appearance: NSAppearance(named: .aqua)!
        )
        XCTAssertEqual(
            content.accessibilityLabel,
            presentation.accessibilityLabel
        )
        XCTAssertEqual(
            content.accessibilityValue,
            presentation.accessibilityValue
        )
    }

    func testAntigravityV2StaleContentAddsRestrainedVisualAndSpokenMarker() throws {
        let presentation = makeAntigravityMenuBarPresentation(
            showsProviderIcon: false,
            style: .none,
            regularText: "주간 68%",
            condensedText: "68%",
            tooltip: "Antigravity typed tooltip",
            accessibilityValue: "주간, 68퍼센트 사용"
        )
        let freshSnapshot = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: presentation,
                context: .init(phase: .current),
                icon: nil
            )
        )
        let staleSnapshot = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: presentation,
                context: .init(
                    phase: .stale(
                        .sourceUnavailable(.cliReport)
                    )
                ),
                icon: nil
            )
        )
        let appearance = try XCTUnwrap(
            NSAppearance(named: .aqua)
        )
        let freshContent =
            MenuBarStatusComposer.singleProviderContent(
                snapshot: freshSnapshot,
                secondaryColor: .secondaryLabelColor,
                appearance: appearance
            )
        let staleContent =
            MenuBarStatusComposer.singleProviderContent(
                snapshot: staleSnapshot,
                secondaryColor: .secondaryLabelColor,
                appearance: appearance
            )

        XCTAssertFalse(freshSnapshot.isStale)
        XCTAssertTrue(staleSnapshot.isStale)
        XCTAssertGreaterThan(
            staleContent.image.size.width,
            freshContent.image.size.width
        )
        XCTAssertTrue(
            staleContent.tooltip.contains("상태: \(UsageStatusLabel.previousValue)")
        )
        XCTAssertTrue(
            staleContent.accessibilityValue?
                .contains(UsageStatusLabel.previousValue)
                == true
        )
    }

    func testRenderedContentAppliesAndClearsStatusBarAccessibility() throws {
        let statusItem = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.variableLength
        )
        defer {
            NSStatusBar.system.removeStatusItem(
                statusItem
            )
        }
        let button = try XCTUnwrap(statusItem.button)
        let content = MenuBarRenderedContent(
            image: NSImage(
                size: NSSize(width: 18, height: 18)
            ),
            tooltip: "tooltip",
            accessibilityLabel: "Antigravity 메뉴 막대 사용량",
            accessibilityValue: "주간, 68퍼센트 사용"
        )

        content.applyAccessibility(to: button)

        XCTAssertEqual(
            button.accessibilityLabel(),
            content.accessibilityLabel
        )
        XCTAssertEqual(
            button.accessibilityValue() as? String,
            content.accessibilityValue
        )

        MenuBarRenderedContent(
            image: content.image,
            tooltip: "placeholder"
        )
        .applyAccessibility(to: button)

        XCTAssertNil(button.accessibilityLabel())
        XCTAssertNil(button.accessibilityValue())
    }

    func testStableAccessibilityTitleSurvivesTitleAndContentUpdates() throws {
        XCTAssertEqual(
            AppIdentifiers.statusItemAccessibilityTitle,
            "ClaudeUsage",
            "메뉴바 관리 앱의 저장 위치와 숨김 설정이 이 값에 묶여 있다"
        )
        let autosaveName = "claudeusage-tests"
        let statusItem = AppDelegate.makeStatusItem(
            autosaveName: autosaveName
        )
        defer {
            NSStatusBar.system.removeStatusItem(
                statusItem
            )
            for key in UserDefaults.standard.dictionaryRepresentation().keys
            where key.hasPrefix("NSStatusItem ") && key.hasSuffix(autosaveName) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let button = try XCTUnwrap(statusItem.button)

        XCTAssertEqual(statusItem.autosaveName, autosaveName)
        XCTAssertEqual(button.title, "...")
        XCTAssertEqual(
            button.accessibilityTitle(),
            AppIdentifiers.statusItemAccessibilityTitle
        )

        let content = MenuBarRenderedContent(
            image: NSImage(
                size: NSSize(width: 18, height: 18)
            ),
            tooltip: "tooltip",
            accessibilityLabel: "Claude 사용량, Codex 사용량",
            accessibilityValue: "5시간, 42퍼센트 사용"
        )
        AppDelegate.applyRenderedContent(content, to: button)
        button.setAccessibilityHelp("Claude 정상, Codex 정상")

        XCTAssertEqual(button.title, "")
        XCTAssertEqual(
            button.accessibilityTitle(),
            AppIdentifiers.statusItemAccessibilityTitle
        )
        XCTAssertEqual(
            button.accessibilityLabel(),
            content.accessibilityLabel
        )
        XCTAssertEqual(
            button.accessibilityValue() as? String,
            content.accessibilityValue
        )

        let installedImage = button.image
        MenuBarContentMetadata(
            tooltip: "접근성 설명 갱신", accessibilityLabel: content.accessibilityLabel,
            accessibilityValue: "5시간, 마지막 성공 데이터"
        ).applyAccessibility(to: button)

        XCTAssertTrue(button.image === installedImage)
        XCTAssertEqual(button.accessibilityValue() as? String, "5시간, 마지막 성공 데이터")
        XCTAssertNil(button.toolTip)

        AppDelegate.applyRenderedContent(
            MenuBarRenderedContent(
                image: content.image,
                tooltip: "placeholder"
            ),
            to: button
        )
        button.setAccessibilityHelp(nil)

        XCTAssertEqual(
            button.accessibilityTitle(),
            AppIdentifiers.statusItemAccessibilityTitle
        )
        XCTAssertNil(button.accessibilityLabel())
    }

    func testAntigravityV2ToneMapsDirectlyToAppKitColor() throws {
        let cases: [(AntigravityQuotaRiskTone, NSColor)] = [
            (.neutral, .secondaryLabelColor),
            (.healthy, .systemGreen),
            (.attention, .systemYellow),
            (.warning, .systemOrange),
            (.critical, .systemRed),
        ]

        for (tone, expectedColor) in cases {
            let snapshot = try XCTUnwrap(
                MenuBarStatusComposer.antigravitySnapshot(
                    presentation: makeAntigravityMenuBarPresentation(
                        tone: tone
                    ),
                    icon: nil
                )
            )

            XCTAssertTrue(
                snapshot.color.isEqual(expectedColor),
                "Unexpected AppKit color for \(tone)"
            )
        }
    }

    func testAntigravityV2StyleUsesOnlyPresentationGaugeAndIconIntent() throws {
        let providerIcon = NSImage(
            size: NSSize(width: 18, height: 18)
        )
        let batteryWithoutPercentage = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: makeAntigravityMenuBarPresentation(
                    style: .batteryBar,
                    gaugePercentage: 37,
                    showsGaugePercentage: false
                ),
                icon: providerIcon
            )
        )
        let batteryWithPercentage = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: makeAntigravityMenuBarPresentation(
                    style: .batteryBar,
                    gaugePercentage: 37,
                    showsGaugePercentage: true
                ),
                icon: providerIcon
            )
        )
        let circular37 = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: makeAntigravityMenuBarPresentation(
                    style: .circular,
                    gaugePercentage: 37
                ),
                icon: providerIcon
            )
        )
        let circular81 = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: makeAntigravityMenuBarPresentation(
                    style: .circular,
                    gaugePercentage: 81
                ),
                icon: providerIcon
            )
        )

        XCTAssertTrue(batteryWithoutPercentage.icon === providerIcon)
        XCTAssertEqual(
            try XCTUnwrap(batteryWithoutPercentage.styleIcon).size,
            BatteryGeometry.Layout.single.size
        )
        XCTAssertNotEqual(
            try XCTUnwrap(
                batteryWithoutPercentage.styleIcon?.tiffRepresentation
            ),
            try XCTUnwrap(
                batteryWithPercentage.styleIcon?.tiffRepresentation
            )
        )
        XCTAssertEqual(
            try XCTUnwrap(circular37.styleIcon).size,
            NSSize(width: 20, height: 20)
        )
        XCTAssertNotEqual(
            try XCTUnwrap(circular37.styleIcon?.tiffRepresentation),
            try XCTUnwrap(circular81.styleIcon?.tiffRepresentation)
        )
    }

    func testAntigravityV2SingleAndMultipleContentUseRegularAndCondensedText() throws {
        let presentation = makeAntigravityMenuBarPresentation(
            style: .none,
            regularText: "Claude·GPT · 주간 68% 월요일 09:00",
            condensedText: "68%",
            accessibilityLabel: "Antigravity 사용량",
            accessibilityValue: "Claude·GPT 주간, 68퍼센트 사용"
        )
        let snapshot = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: presentation,
                icon: nil
            )
        )
        let appearance = try XCTUnwrap(
            NSAppearance(named: .aqua)
        )
        let single = MenuBarStatusComposer.singleProviderContent(
            snapshot: snapshot,
            secondaryColor: .secondaryLabelColor,
            appearance: appearance
        )
        let multiple = MenuBarStatusComposer.multipleProviderContent(
            snapshots: [snapshot],
            secondaryColor: .secondaryLabelColor,
            appearance: appearance
        )

        XCTAssertGreaterThan(single.image.size.width, multiple.image.size.width)
        XCTAssertEqual(
            multiple.accessibilityLabel,
            presentation.accessibilityLabel
        )
        XCTAssertEqual(
            multiple.accessibilityValue,
            presentation.accessibilityValue
        )
    }

    func testAntigravityV2StyleWithoutGaugeDoesNotSynthesizeZero() throws {
        let snapshot = try XCTUnwrap(
            MenuBarStatusComposer.antigravitySnapshot(
                presentation: makeAntigravityMenuBarPresentation(
                    style: .batteryBar,
                    gaugePercentage: nil
                ),
                icon: nil
            )
        )

        XCTAssertNil(snapshot.styleIcon)
    }

    private func makeAntigravityMenuBarPresentation(
        isVisible: Bool = true,
        showsProviderIcon: Bool = true,
        style: AntigravityDisplaySettings.MenuBarPresentationIntent.Style = .none,
        regularText: String? = "Claude·GPT · 주간 68%",
        condensedText: String? = "68%",
        gaugePercentage: Double? = nil,
        showsGaugePercentage: Bool = true,
        tooltip: String = "Antigravity typed tooltip",
        tone: AntigravityQuotaRiskTone = .healthy,
        accessibilityLabel: String = "Antigravity 메뉴 막대 사용량",
        accessibilityValue: String = "Claude·GPT 주간, 68퍼센트 사용"
    ) -> AntigravityMenuBarQuotaPresentation {
        AntigravityMenuBarQuotaPresentation(
            isVisible: isVisible,
            showsProviderIcon: showsProviderIcon,
            style: style,
            selectedLaneID: .thirdPartyWeekly,
            regularText: regularText,
            condensedText: condensedText,
            gaugePercentage: gaugePercentage,
            showsGaugePercentage: showsGaugePercentage,
            tooltip: tooltip,
            tone: tone,
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue
        )
    }

    private func codexAssetImage() -> NSImage? {
        ProviderBrandIconResolver.baseImage(for: .codex)
    }

    private func averageOpaqueLuminance(of image: NSImage) throws -> CGFloat {
        let representation = try XCTUnwrap(
            image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        )
        var luminance: CGFloat = 0
        var pixelCount: CGFloat = 0

        for y in 0..<representation.pixelsHigh {
            for x in 0..<representation.pixelsWide {
                guard
                    let color = representation.colorAt(x: x, y: y)?
                        .usingColorSpace(.deviceRGB),
                    color.alphaComponent > 0.05
                else {
                    continue
                }
                luminance += (0.2126 * color.redComponent)
                    + (0.7152 * color.greenComponent)
                    + (0.0722 * color.blueComponent)
                pixelCount += 1
            }
        }

        XCTAssertGreaterThan(pixelCount, 0)
        return luminance / max(pixelCount, 1)
    }
}
