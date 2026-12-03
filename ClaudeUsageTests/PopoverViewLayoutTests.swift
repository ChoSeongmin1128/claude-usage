import SwiftUI
import XCTest
@testable import ClaudeUsage

@MainActor
final class PopoverViewLayoutTests: XCTestCase {
    func testCompactHeaderHidesNormalSingleAccountMetadata() {
        let account = makeClaudeAccount(
            email: "nathan@example.com",
            organizationName: "Glorang",
            planLabel: "team"
        )

        XCTAssertNil(
            CompactPopoverHeaderPresentationPolicy.resolve(
                showsAccount: false,
                accountLabel: account.identity.email ?? account.identity.organizationName,
                isLoading: false,
                isAuthenticationRequired: false,
                hasRefreshError: false
            )
        )
    }

    func testCompactHeaderNamesReconnectSeparatelyFromLogin() {
        let reconnect = CompactPopoverHeaderPresentationPolicy.resolve(
            showsAccount: false, accountLabel: nil, isLoading: false,
            isAuthenticationRequired: true, hasRefreshError: false,
            claudeCodeCredentialIssue: .reconnectRequired)
        let login = CompactPopoverHeaderPresentationPolicy.resolve(
            showsAccount: false, accountLabel: nil, isLoading: false,
            isAuthenticationRequired: true, hasRefreshError: false)

        XCTAssertEqual(reconnect?.labels, ["다시 연결 필요"])
        XCTAssertEqual(login?.labels, ["로그인 필요"])
    }

    func testClaudeAuthPanelOffersReconnectWhenClaudeCodeCopyIsStale() {
        let reconnect = CatalogPopoverPresentationAdapter.statusSummary(
            phase: .authRequired, error: nil, service: .claude,
            claudeCodeCredentialIssue: .reconnectRequired)
        let login = CatalogPopoverPresentationAdapter.statusSummary(
            phase: .authRequired, error: nil, service: .claude)

        XCTAssertEqual(reconnect?.title, "Claude Code 다시 연결 필요")
        XCTAssertEqual(reconnect?.actionTitle, "다시 연결")
        XCTAssertEqual(login?.title, "Claude 로그인 필요")
    }

    func testCompactHeaderShowsActualIdentityOnlyForMultipleAccounts() {
        let account = makeClaudeAccount(
            email: "nathan@example.com",
            organizationName: "Glorang",
            planLabel: "team"
        )

        let context = CompactPopoverHeaderPresentationPolicy.resolve(
            showsAccount: true,
            accountLabel: account.identity.email ?? account.identity.organizationName,
            isLoading: false,
            isAuthenticationRequired: false,
            hasRefreshError: false
        )

        XCTAssertEqual(context?.labels, ["nathan@example.com"])
    }

    func testCompactHeaderDoesNotUsePlanAsAccountIdentity() {
        let account = makeClaudeAccount(
            email: nil,
            organizationName: nil,
            planLabel: "team"
        )

        XCTAssertNil(
            CompactPopoverHeaderPresentationPolicy.resolve(
                showsAccount: true,
                accountLabel: account.identity.email ?? account.identity.organizationName,
                isLoading: false,
                isAuthenticationRequired: false,
                hasRefreshError: false
            )
        )
    }

    func testCompactHeaderShowsOnlyActionableRuntimeStates() {
        XCTAssertEqual(
            CompactPopoverHeaderPresentationPolicy.resolve(
                showsAccount: false,
                accountLabel: nil,
                isLoading: true,
                isAuthenticationRequired: false,
                hasRefreshError: false
            )?.labels,
            ["갱신 중"]
        )
        XCTAssertEqual(
            CompactPopoverHeaderPresentationPolicy.resolve(
                showsAccount: false,
                accountLabel: nil,
                isLoading: false,
                isAuthenticationRequired: true,
                hasRefreshError: false
            )?.labels,
            ["로그인 필요"]
        )
        XCTAssertEqual(
            CompactPopoverHeaderPresentationPolicy.resolve(
                showsAccount: false,
                accountLabel: nil,
                isLoading: false,
                isAuthenticationRequired: false,
                hasRefreshError: true
            )?.labels,
            ["갱신 실패"]
        )
    }

    func testRelativeTimestampAvoidsSecondLevelPseudoPrecision() {
        let reference = Date(timeIntervalSince1970: 10_000)

        XCTAssertEqual(PopoverViewModel.relativeTimestamp(for: reference, relativeTo: reference), "방금")
        XCTAssertEqual(
            PopoverViewModel.relativeTimestamp(for: reference.addingTimeInterval(-59), relativeTo: reference),
            "방금"
        )
        XCTAssertEqual(
            PopoverViewModel.relativeTimestamp(for: reference.addingTimeInterval(-60), relativeTo: reference),
            "1분 전"
        )
        XCTAssertEqual(
            PopoverViewModel.relativeTimestamp(for: reference.addingTimeInterval(15), relativeTo: reference),
            "방금"
        )
    }

    func testProviderStatusRailAlwaysIdentifiesSelectedProvider() {
        XCTAssertEqual(
            PopoverView.providerStatusRailLabels(
                serviceName: "Claude",
                account: nil,
                source: nil,
                status: "로그인 필요"
            ),
            ["Claude", "로그인 필요"]
        )
        XCTAssertEqual(
            PopoverView.providerStatusRailLabels(
                serviceName: "Claude",
                account: "nathan@example.com",
                source: "Chrome",
                status: "방금 갱신"
            ),
            ["Claude", "nathan@example.com", "Chrome", "방금 갱신"]
        )
    }

    func testProviderSelectorGeometryKeepsWarningDotInsideSelectionBackground() {
        XCTAssertEqual(PopoverLayoutMetrics.providerSelectorSize(compact: false), 26)
        XCTAssertEqual(PopoverLayoutMetrics.providerIconSize(compact: false), 16)
        XCTAssertEqual(PopoverLayoutMetrics.providerWarningDotSize(compact: false), 6)
        XCTAssertGreaterThan(
            PopoverLayoutMetrics.providerSelectorSize(compact: false),
            PopoverLayoutMetrics.providerIconSize(compact: false)
        )
        XCTAssertGreaterThanOrEqual(
            PopoverLayoutMetrics.providerSelectorSize(compact: false),
            PopoverLayoutMetrics.providerWarningDotSize(compact: false)
                + PopoverLayoutMetrics.providerWarningDotInset(compact: false) * 2
        )

        XCTAssertEqual(PopoverLayoutMetrics.providerSelectorSize(compact: true), 20)
        XCTAssertEqual(PopoverLayoutMetrics.providerIconSize(compact: true), 14)
        XCTAssertEqual(PopoverLayoutMetrics.providerWarningDotSize(compact: true), 4)
        XCTAssertGreaterThanOrEqual(
            PopoverLayoutMetrics.providerSelectorSize(compact: true),
            PopoverLayoutMetrics.providerWarningDotSize(compact: true)
                + PopoverLayoutMetrics.providerWarningDotInset(compact: true) * 2
        )
    }

    func testProviderSelectorWarningNeverAnnouncesAvailability() {
        let warningState =
            PopoverViewModel.RuntimeServiceState(
                service: .antigravity,
                summary: "2개 사용량 한도 · 일부만 표시",
                meta: nil,
                lastUpdated: nil,
                isLoading: false,
                error: nil,
                hasContent: true,
                isAuthRequired: false,
                shouldShowWarningDot: true,
                freshness: .fresh,
                sourceLabel: nil,
                accountID: nil
            )

        XCTAssertEqual(
            warningState
                .providerSelectorAccessibilityValue(
                    isSelected: false
                ),
            "2개 사용량 한도 · 일부만 표시"
        )
        XCTAssertEqual(
            warningState
                .providerSelectorAccessibilityValue(
                    isSelected: true
                ),
            "선택됨, 2개 사용량 한도 · 일부만 표시"
        )
    }

    func testCompactDisplayModeDoesNotShowPersistentIdentityRail() {
        XCTAssertTrue(
            PopoverDisplayEditorMode.standard
                .showsPersistentIdentityRail
        )
        XCTAssertFalse(
            PopoverDisplayEditorMode.compact
                .showsPersistentIdentityRail
        )
    }

    @MainActor
    func testSelectedProviderWarningVisualRendersAtExpectedSize() throws {
        let preview = ProviderSelectorButtonLabel(
            provider: .claude,
            isSelected: true,
            showsWarning: true,
            compact: false
        )
        .padding(6)
        .background(Color(NSColor.windowBackgroundColor))
        .preferredColorScheme(.dark)

        let renderer = ImageRenderer(content: preview)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertEqual(image.size.width, 38, accuracy: 0.1)
        XCTAssertEqual(image.size.height, 38, accuracy: 0.1)

        let attachment = XCTAttachment(image: image)
        attachment.name = "Selected Claude provider with contained warning badge"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testStandardPopoverWidthIsReducedTo340() {
        XCTAssertEqual(PopoverView.preferredPopoverWidth(compact: false), 340)
        XCTAssertEqual(PopoverLayoutMetrics.preferredPopoverWidth(compact: false), 340)
        XCTAssertEqual(PopoverLayoutMetrics.standardPopoverWidth, 340)
    }

    func testCompactPopoverWidthRemainsUnchanged() {
        XCTAssertEqual(PopoverView.preferredPopoverWidth(compact: true), 296)
        XCTAssertEqual(PopoverLayoutMetrics.preferredPopoverWidth(compact: true), 296)
        XCTAssertEqual(PopoverLayoutMetrics.compactPopoverWidth, 296)
    }

    func testCompactUsageRowMetricsAreFixed() {
        XCTAssertEqual(PopoverLayoutMetrics.compactRowLabelWidth, 112)
        XCTAssertEqual(PopoverLayoutMetrics.compactRowMeterWidth, 150)
        XCTAssertEqual(PopoverLayoutMetrics.compactRowSpacing, 6)
        XCTAssertEqual(PopoverLayoutMetrics.compactUsageRowHeight, 18)
        XCTAssertEqual(PopoverLayoutMetrics.compactCreditsRowHeight, 18)
        XCTAssertEqual(PopoverLayoutMetrics.compactStatusRowHeight, 18)
        XCTAssertEqual(PopoverLayoutMetrics.compactOverageRowHeight, 18)
        XCTAssertEqual(PopoverLayoutMetrics.compactProgressBarHeight, 4)
        XCTAssertEqual(PopoverLayoutMetrics.compactProgressBarCornerRadius, 1)
        XCTAssertEqual(PopoverLayoutMetrics.compactContentBottomSpacing, 9)
    }

    func testStandardPopoverHeightUsesStatusVariants() {
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: false, phase: .authRequired, rowCount: 0),
            207
        )
        // Claude 미인증 rich 패널(아이콘+2줄 안내+버튼 2개)은 88pt 뷰포트에
        // 들어가지 않아 푸터와 겹쳤다. rich 플래그가 본문 192pt를 확보해야 한다.
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(
                compact: false, phase: .authRequired, rowCount: 0, richAuthPanel: true
            ),
            311
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.standardBodyViewportHeight(phase: .authRequired, richAuthPanel: true),
            PopoverLayoutMetrics.standardRichAuthPanelHeight
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: false, phase: .loading, rowCount: 0),
            191
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: false, phase: .content, rowCount: 2),
            242
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: false, phase: .content, rowCount: 3),
            312
        )
    }

    func testStandardLayoutSpecUsesTallerInteractiveStatusBodyHeight() async {
        // Claude 미인증은 rich 패널이므로 일반 interactive 패널(88pt)이 아니라
        // rich 전용 높이를 받아야 한다. 88pt를 기대하던 이전 버전은 겹침 버그를
        // 고정하고 있었다.
        let expectedHeights = await MainActor.run {
            (
                PopoverLayoutMetrics.standardRichAuthPanelHeight,
                PopoverLayoutMetrics.standardStatusPanelHeight
            )
        }

        let result = await MainActor.run { () -> (CGFloat, CGFloat) in
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.popoverCompact = false
            settings.setProviderEnabled(true, for: .claude)

            let authRequiredLayout = PopoverViewModel().layoutSpec(for: .claude, settings: settings)

            let loadingViewModel = PopoverViewModel()
            loadingViewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: nil,
                        error: nil,
                        isLoading: true,
                        lastUpdated: nil,
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    )
                ]
            )
            let loadingLayout = loadingViewModel.layoutSpec(for: .claude, settings: settings)
            return (authRequiredLayout.bodyViewportHeight, loadingLayout.bodyViewportHeight)
        }

        XCTAssertEqual(result.0, expectedHeights.0)
        XCTAssertEqual(result.1, expectedHeights.1)
    }

    func testCompactPopoverHeightUsesShorterStatusVariant() {
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .empty, rowCount: 0),
            106
        )
        // 행 수 기반 높이: 1행은 최소 높이(96)에 걸리고, 이후 행마다 21pt씩 커진다.
        // 최대 표시 행 수(5)를 넘으면 고정 + 내부 스크롤.
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .content, rowCount: 1),
            96
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .content, rowCount: 2),
            96
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .content, rowCount: 3),
            116
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .content, rowCount: 4),
            137
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .content, rowCount: 5),
            158
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.preferredPopoverHeight(compact: true, phase: .content, rowCount: 6),
            158
        )
    }

    private func makeClaudeAccount(
        email: String?,
        organizationName: String?,
        planLabel: String?
    ) -> ClaudeAccount {
        ClaudeAccount(
            id: "test-account",
            kind: .webSession,
            displayName: planLabel ?? "브라우저 계정",
            identity: ClaudeAccountIdentity(
                email: email,
                organizationName: organizationName,
                planLabel: planLabel
            ),
            lastValidationState: .verified
        )
    }

    func testCompactLayoutSpecSizesViewportByVisibleRowCount() async {
        let result = await MainActor.run { () -> (CGFloat, CGFloat, CGFloat) in
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.popoverCompact = true
            settings.separateCompactConfig = true
            settings.setProviderEnabled(true, for: .claude)
            settings.setCompactPopoverItems(
                makePopoverItems(
                    ("currentSession", true),
                    ("weeklyLimit", true),
                    ("modelUsage", false),
                    ("overageUsage", false),
                    ("claudeResetCredits", false)
                ),
                for: .claude
            )

            let viewModel = PopoverViewModel()
            viewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: layoutTestClaudePayload,
                        error: nil,
                        isLoading: false,
                        lastUpdated: Date(),
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    )
                ]
            )

            let layoutSpec = viewModel.layoutSpec(for: .claude, settings: settings)
            return (layoutSpec.bodyViewportHeight, layoutSpec.contentBottomSpacing, layoutSpec.size.height)
        }

        // 표시 행 2개(currentSession, weeklyLimit) → 2행 크기 뷰포트
        let expectedBodyHeight = await MainActor.run {
            PopoverLayoutMetrics.compactContentBodyHeight(rowCount: 2)
        }

        XCTAssertEqual(result.0, expectedBodyHeight)
        XCTAssertEqual(result.1, 9)
        XCTAssertEqual(result.2, 96)
    }

    func testCompactPopoverContentHeightFollowsVisibleRowCounts() async {
        let result = await MainActor.run { () -> (CGFloat, CGFloat) in
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.popoverCompact = true
            settings.separateCompactConfig = true
            settings.setProviderEnabled(true, for: .claude)
            settings.setProviderEnabled(true, for: .codex)
            settings.setCompactPopoverItems(
                makePopoverItems(
                    ("currentSession", true),
                    ("weeklyLimit", true),
                    ("modelUsage", true),
                    ("overageUsage", false),
                    ("claudeResetCredits", false)
                ),
                for: .claude
            )
            settings.setCompactPopoverItems(
                makePopoverItems(
                    ("codexPrimary", true),
                    ("codexSecondary", true),
                    ("codexCredits", false)
                ),
                for: .codex
            )

            let viewModel = PopoverViewModel()
            viewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: layoutTestClaudeThreeRowPayload,
                        error: nil,
                        isLoading: false,
                        lastUpdated: Date(),
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    ),
                    RuntimeProviderSnapshot(
                        service: .codex,
                        payload: layoutTestCodexTwoRowPayload,
                        error: nil,
                        isLoading: false,
                        lastUpdated: Date(),
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    ),
                ]
            )

            let claudeHeight = viewModel.layoutSpec(for: .claude, settings: settings).size.height
            let codexHeight = viewModel.layoutSpec(for: .codex, settings: settings).size.height
            return (claudeHeight, codexHeight)
        }

        // Claude 3행(현재+주간+Sonnet) → 132, Codex 2행 → 111
        XCTAssertEqual(result.0, 116)
        XCTAssertEqual(result.1, 96)
    }

    func testStandardAntigravityHeightUsesGroupsAndLanesWithoutPhantomRows() {
        XCTAssertEqual(
            PopoverLayoutMetrics.standardAntigravityContentHeight(
                laneCounts: [2]
            ),
            133
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.standardAntigravityContentHeight(
                laneCounts: [2, 2]
            ),
            283
        )
        XCTAssertEqual(
            PopoverLayoutMetrics.standardPopoverHeight(
                forBodyHeight: PopoverLayoutMetrics.standardAntigravityContentHeight(laneCounts: [2, 2])
            ),
            402
        )
    }

    func testStandardAntigravityLayoutKeepsFullContentHeightAndLimitsOnlyTheViewport() {
        let contentHeight = PopoverLayoutMetrics.standardAntigravityContentHeight(laneCounts: [3, 3, 3])
        let spec = PopoverLayoutMetrics.layoutSpec(
            density: .standard, phase: .content, sections: [], rowCount: 9,
            preferredStandardBodyHeight: contentHeight)
        XCTAssertEqual(contentHeight, 604)
        XCTAssertEqual(spec.bodyContentHeight, contentHeight)
        XCTAssertEqual(spec.bodyViewportHeight, PopoverLayoutMetrics.standardMaximumBodyHeight)
        XCTAssertEqual(spec.size.height, 452)
        XCTAssertTrue(spec.scrollsBody)
    }

    func testStandardScrollPolicyDistinguishesContentBelowAtAndAboveTheLimit() {
        let limit = PopoverLayoutMetrics.standardMaximumBodyHeight
        for height in [limit - 1, limit, limit + 1] {
            let spec = PopoverLayoutMetrics.layoutSpec(
                density: .standard, phase: .content, sections: [], rowCount: 1,
                preferredStandardBodyHeight: height)
            XCTAssertEqual(spec.bodyContentHeight, height)
            XCTAssertEqual(spec.bodyViewportHeight, min(height, limit))
            XCTAssertEqual(spec.scrollsBody, height > limit)
            for viewportHeight in [spec.size.height - 1, spec.size.height, spec.size.height + 50] {
                let fitted = spec.fittingViewport(CGSize(width: spec.size.width, height: viewportHeight))
                XCTAssertEqual(fitted.scrollsBody, spec.scrollsBody)
                XCTAssertEqual(fitted.bodyContentHeight, spec.bodyContentHeight)
                XCTAssertEqual(fitted.includingDesignIntroduction().scrollsBody, spec.scrollsBody)
            }
        }
    }

    func testCatalogContentHeightIsNotDiscardedAboveFiveRows() {
        let spec = PopoverLayoutMetrics.layoutSpec(
            density: .standard, phase: .content, sections: [], rowCount: 6)
        XCTAssertEqual(spec.bodyContentHeight, 403)
        XCTAssertEqual(spec.bodyViewportHeight, 333)
        XCTAssertTrue(spec.scrollsBody)
        XCTAssertEqual(PopoverLayoutMetrics.preferredPopoverHeight(compact: false, phase: .content, rowCount: 6), 452)
    }

    func testCompactScrollPolicyUsesFinalRowCountDuringNativeResize() {
        for rowCount in [4, 5, 6] {
            let spec = PopoverLayoutMetrics.layoutSpec(
                density: .compact, phase: .content, sections: [], rowCount: rowCount)
            XCTAssertEqual(spec.scrollsBody, rowCount > 5)
            let smaller = spec.fittingViewport(CGSize(width: spec.size.width, height: spec.size.height - 20))
            XCTAssertEqual(smaller.scrollsBody, spec.scrollsBody)
            XCTAssertEqual(smaller.bodyContentHeight, spec.bodyContentHeight)
        }
    }

    func testPopoverCompactStateIsGlobalAcrossProviders() async {
        let result = await MainActor.run { () -> (Bool, Bool) in
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.popoverCompact = true
            let enabled = settings.popoverCompact

            settings.popoverCompact = false
            let disabled = settings.popoverCompact

            return (enabled, disabled)
        }

        XCTAssertTrue(result.0)
        XCTAssertFalse(result.1)
    }

    func testMenuBarServiceIsIndependentFromActivePopoverSelectionState() async {
        let services = await MainActor.run { () -> (PopoverService?, PopoverService?, PopoverService?, PopoverService?) in
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.setProviderEnabled(true, for: .claude)
            settings.setProviderEnabled(true, for: .codex)
            settings.setProviderMenuBarVisible(true, for: .claude)
            settings.setProviderMenuBarVisible(true, for: .codex)
            settings.setActiveMenuBarService(.claude)

            ServiceSelectionHelper.setActivePopoverService(.codex, settings: settings)
            let codexPopover = ServiceSelectionHelper.resolvedPopoverService(settings: settings)
            let codexMenuBar = ServiceSelectionHelper.resolvedMenuBarService(settings: settings)

            settings.setActiveMenuBarService(.codex)
            ServiceSelectionHelper.setActivePopoverService(.claude, settings: settings)
            let claudePopover = ServiceSelectionHelper.resolvedPopoverService(settings: settings)
            let claudeMenuBar = ServiceSelectionHelper.resolvedMenuBarService(settings: settings)

            return (codexPopover, codexMenuBar, claudePopover, claudeMenuBar)
        }

        XCTAssertEqual(services.0, .codex)
        XCTAssertEqual(services.1, .claude)
        XCTAssertEqual(services.2, .claude)
        XCTAssertEqual(services.3, .codex)
    }

    func testCompactPopoverBodyHeightFollowsRowCountPerProvider() async {
        let expectedBodyHeights = await MainActor.run {
            (
                claude: PopoverLayoutMetrics.compactContentBodyHeight(rowCount: 3),
                codex: PopoverLayoutMetrics.compactContentBodyHeight(rowCount: 2)
            )
        }

        let result = await MainActor.run { () -> (CGFloat, CGFloat) in
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.popoverCompact = true
            settings.separateCompactConfig = true
            settings.setProviderEnabled(true, for: .claude)
            settings.setProviderEnabled(true, for: .codex)
            settings.setCompactPopoverItems(
                makePopoverItems(
                    ("currentSession", true),
                    ("weeklyLimit", true),
                    ("modelUsage", true),
                    ("overageUsage", false),
                    ("claudeResetCredits", false)
                ),
                for: .claude
            )
            settings.setCompactPopoverItems(
                makePopoverItems(
                    ("codexPrimary", true),
                    ("codexSecondary", true),
                    ("codexCredits", false)
                ),
                for: .codex
            )

            let viewModel = PopoverViewModel()
            viewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: layoutTestClaudeThreeRowPayload,
                        error: nil,
                        isLoading: false,
                        lastUpdated: Date(),
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    ),
                    RuntimeProviderSnapshot(
                        service: .codex,
                        payload: layoutTestCodexTwoRowPayload,
                        error: nil,
                        isLoading: false,
                        lastUpdated: Date(),
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    ),
                ]
            )

            let claudeHeight = viewModel.layoutSpec(for: .claude, settings: settings).bodyViewportHeight
            let codexHeight = viewModel.layoutSpec(for: .codex, settings: settings).bodyViewportHeight
            return (claudeHeight, codexHeight)
        }

        XCTAssertEqual(result.0, expectedBodyHeights.claude)
        XCTAssertEqual(result.1, expectedBodyHeights.codex)
    }

    func testStandardWidthStaysFixedAcrossAllPopoverPhases() async {
        let widths = await widthsForAllPhases(compact: false)

        XCTAssertEqual(widths.authRequired, 340)
        XCTAssertEqual(widths.loading, 340)
        XCTAssertEqual(widths.error, 340)
        XCTAssertEqual(widths.content, 340)
        XCTAssertEqual(widths.empty, 340)
    }

    func testCompactWidthStaysFixedAcrossAllPopoverPhases() async {
        let widths = await widthsForAllPhases(compact: true)

        XCTAssertEqual(widths.authRequired, 296)
        XCTAssertEqual(widths.loading, 296)
        XCTAssertEqual(widths.error, 296)
        XCTAssertEqual(widths.content, 296)
        XCTAssertEqual(widths.empty, 296)
    }

    private func widthsForAllPhases(compact: Bool) async -> (
        authRequired: CGFloat,
        loading: CGFloat,
        error: CGFloat,
        content: CGFloat,
        empty: CGFloat
    ) {
        await MainActor.run {
            let settings = AppSettings.shared
            let snapshot = settings.createSnapshot()
            defer { settings.restore(from: snapshot) }

            settings.popoverCompact = compact
            settings.setProviderEnabled(true, for: .claude)

            let authRequiredWidth = PopoverViewModel()
                .layoutSpec(for: .claude, settings: settings)
                .size.width

            let loadingViewModel = PopoverViewModel()
            loadingViewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: nil,
                        error: nil,
                        isLoading: true,
                        lastUpdated: nil,
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    )
                ]
            )
            let loadingWidth = loadingViewModel.layoutSpec(for: .claude, settings: settings).size.width

            let errorViewModel = PopoverViewModel()
            errorViewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: nil,
                        error: .networkError("offline"),
                        isLoading: false,
                        lastUpdated: nil,
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    )
                ]
            )
            let errorWidth = errorViewModel.layoutSpec(for: .claude, settings: settings).size.width

            let contentViewModel = PopoverViewModel()
            contentViewModel.update(
                snapshots: [
                    RuntimeProviderSnapshot(
                        service: .claude,
                        payload: layoutTestClaudePayload,
                        error: nil,
                        isLoading: false,
                        lastUpdated: Date(),
                        nextRefreshAllowedAt: nil,
                        credentialState: .usable,
                        isDetected: true,
                        canAttemptRefresh: true,
                        hasAuthError: false
                    )
                ]
            )
            let contentWidth = contentViewModel.layoutSpec(for: .claude, settings: settings).size.width

            settings.setProviderEnabled(false, for: .claude)
            let emptyWidth = PopoverViewModel()
                .layoutSpec(for: .claude, settings: settings)
                .size.width

            return (
                authRequired: authRequiredWidth,
                loading: loadingWidth,
                error: errorWidth,
                content: contentWidth,
                empty: emptyWidth
            )
        }
    }
}

private let layoutTestClaudePayload: RuntimeProviderPayload = .claude(
    ClaudeUsageResponse(
        fiveHour: UsageWindow(utilization: 24, resetsAt: nil),
        sevenDay: UsageWindow(utilization: 35, resetsAt: nil)
    )
)

private let layoutTestClaudeThreeRowPayload: RuntimeProviderPayload = .claude(
    ClaudeUsageResponse(
        fiveHour: UsageWindow(utilization: 2, resetsAt: nil),
        sevenDay: UsageWindow(utilization: 47, resetsAt: nil),
        sevenDaySonnet: UsageWindow(utilization: 5, resetsAt: nil)
    )
)

private let layoutTestCodexTwoRowPayload: RuntimeProviderPayload = .codex(
    decodeCodexUsageResponse(
        """
        {
          "plan_type": "pro",
          "rate_limit": {
            "primary_window": {
              "used_percent": 2,
              "reset_at": 1735689600,
              "limit_window_seconds": 18000
            },
            "secondary_window": {
              "used_percent": 69,
              "reset_at": 1736294400,
              "limit_window_seconds": 604800
            }
          }
        }
        """
    )
)

private func decodeCodexUsageResponse(_ json: String) -> CodexUsageResponse {
    let data = Data(json.utf8)
    return try! JSONDecoder().decode(CodexUsageResponse.self, from: data)
}

@MainActor
private func makePopoverItems(_ items: (String, Bool)...) -> [PopoverItemConfig] {
    items.map { PopoverItemConfig(id: $0.0, visible: $0.1) }
}

@MainActor
extension PopoverViewLayoutTests {
    func testStandardAccountGroupsOnlyRemoveTheStatusRailFromPopoverHeight() throws {
        let suite = "AccountGroupHeader.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.popoverCompact = false
        let viewModel = PopoverViewModel()
        let rows = (0..<2).map { index in
            PopoverAccountRowData(
                id: "account-\(index)", service: .claude, name: "Organization \(index)", status: .current,
                usage: .init(fiveHour: .init(usedPercent: 25, resetsAt: nil)), fetchedAt: nil,
                isRuntime: index == 0, basis: .remaining, menuBarSelection: index == 0 ? .selected : .available)
        }
        viewModel.multiAccount[.claude] = MultiAccountPresentation(service: .claude, rows: rows)
        let layout = viewModel.layoutWithSections(for: .claude, settings: settings)
        let spec = layout.spec
        let withStatusRail = PopoverLayoutMetrics.layoutSpec(
            density: .standard, phase: .content, sections: [], rowCount: 1,
            preferredStandardBodyHeight: spec.bodyContentHeight)

        XCTAssertEqual(layout.sections.map(\.kind), [.accountGroup, .accountGroup])
        XCTAssertFalse(spec.showsStandardStatusRail)
        XCTAssertTrue(withStatusRail.showsStandardStatusRail)
        XCTAssertEqual(withStatusRail.headerHeight - spec.headerHeight, 12)
        XCTAssertEqual(withStatusRail.size.height - spec.size.height, 12)
        XCTAssertEqual(spec.bodyRegionHeight, withStatusRail.bodyRegionHeight)
        XCTAssertEqual(spec.scrollsBody, withStatusRail.scrollsBody)
        XCTAssertEqual(spec.fittingViewport(spec.size).headerHeight, spec.headerHeight)
        XCTAssertEqual(spec.includingDesignIntroduction().headerHeight, spec.headerHeight)

        settings.popoverCompact = true
        let compact = viewModel.layoutSpec(for: .claude, settings: settings)
        XCTAssertEqual(compact.headerHeight, PopoverLayoutMetrics.compactHeaderHeight)
    }

    func testMenuBarAccountNamesStayVisibleWithoutMatchingUsageItems() throws {
        let suiteName = "AccountSelection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        let catalog = try XCTUnwrap(UsageItemCatalogRegistry.catalog(for: .claude))
        let rows = (0..<4).map { index in
            PopoverAccountRowData(
                id: "account-\(index)", service: .claude, name: "Account \(index)", status: .current,
                usage: .init(fiveHour: .init(usedPercent: 25, resetsAt: nil)),
                fetchedAt: Date(), isRuntime: index == 0, basis: .remaining,
                menuBarSelection: index == 0 ? .selected : .available)
        }
        let comparison = MultiAccountPresentation(service: .claude, rows: rows)

        for density in [PopoverDensity.standard, .compact] {
            let sections = PopoverViewModel.accountDisplaySections(
                for: comparison, catalog: catalog, items: makePopoverItems(("weeklyLimit", true)),
                density: density, settings: settings)
            XCTAssertEqual(sections.map(\.id), rows.map(\.id))
            XCTAssertEqual(sections.map(\.displayRowCount), [1, 1, 1, 1])
        }
    }

    func testAccountPreviewKeepsItsWidthAndGrowsToFitEveryAccount() throws {
        let suiteName = "AccountPreview.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        let items = [PopoverItemConfig(id: "currentSession", visible: true)]
        settings.setPopoverItems(items, for: .claude)
        settings.setCompactPopoverItems(items, for: .claude)
        let catalog = try XCTUnwrap(UsageItemCatalogRegistry.catalog(for: .claude))
        let accounts = (0..<10).map { index in
            PopoverAccountRowData(
                id: "account-\(index)", service: .claude, name: "Account \(index)", status: .current,
                usage: .init(fiveHour: .init(usedPercent: 25, resetsAt: nil)),
                fetchedAt: Date(), isRuntime: index == 0, basis: .remaining)
        }

        for mode in [PopoverDisplayEditorMode.standard, .compact] {
            let density: PopoverDensity = mode.isCompact ? .compact : .standard
            let width = PopoverLayoutMetrics.preferredPopoverWidth(compact: mode.isCompact)
            let insets =
                mode.isCompact ? PopoverLayoutMetrics.compactBodyInsets : PopoverLayoutMetrics.standardBodyInsets
            let visibleItems = settings.displayItems(for: .claude, surface: mode).filter(\.visible)
            func measure(_ rows: [PopoverAccountRowData], wouldScrollInPopover: Bool) -> CGFloat {
                let comparison = MultiAccountPresentation(service: .claude, rows: rows)
                let sections = PopoverViewModel.accountDisplaySections(
                    for: comparison, catalog: catalog, items: visibleItems, density: density, settings: settings)
                XCTAssertEqual(sections.count, rows.count)
                let layout = PopoverLayoutMetrics.layoutSpec(
                    density: density, phase: .content, sections: sections,
                    rowCount: sections.reduce(0) { $0 + $1.displayRowCount })
                XCTAssertEqual(layout.scrollsBody, wouldScrollInPopover)

                let preview = ProviderPopoverPreviewView(
                    settings: settings, service: .claude, mode: mode, claudeUsage: nil, claudeOverage: nil,
                    codexUsage: nil, accountComparison: comparison, codexError: nil)
                let size = NSHostingView(rootView: preview).fittingSize
                let list = PopoverCatalogSectionList(sections: sections, density: density)
                    .frame(width: width - insets.leading - insets.trailing)
                XCTAssertEqual(size.width, width, accuracy: 0.5)
                return size.height - NSHostingView(rootView: list).fittingSize.height
            }

            let chromeHeight = measure(Array(accounts.prefix(2)), wouldScrollInPopover: false)
            XCTAssertEqual(measure(accounts, wouldScrollInPopover: true), chromeHeight, accuracy: 1)
        }
    }

    func testCodexResetCreditDetailStatesRenderInBothDensities() throws {
        for compact in [false, true] {
            let statuses: [CodexResetCreditMetadata.Status] = [.loading, .fresh, .partial, .failed(.http(403))]
            let summaries = try statuses.map { status in
                var usage = try JSONDecoder().decode(CodexUsageResponse.self, from: Data("{}".utf8))
                usage.resetCredits = CodexResetCreditsResponse(
                    credits: [
                        CodexResetCredit(
                            id: "credit-a", status: "available",
                            expiresAtISO: ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 86_400))),
                        CodexResetCredit(id: "credit-b", status: "available", doesNotExpire: true),
                    ], availableCountField: 2)
                usage.resetCreditMetadata = .init(status: status, updatedAt: status == .loading ? nil : Date())
                return try XCTUnwrap(ResetCreditSummary.codex(usage))
            }
            let width = PopoverLayoutMetrics.preferredPopoverWidth(compact: compact)
            let content = VStack(spacing: 12) {
                ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(["확인 중", "정상", "일부 정보 없음", "이전 확인 정보"][index]).font(.caption)
                        let data = PopoverResetCreditsSectionData(summary: summary, isNew: false)
                        ResetCreditsView(data: data, density: compact ? .compact : .standard)
                    }
                }
            }
            .padding(compact ? PopoverLayoutMetrics.compactBodyInsets : PopoverLayoutMetrics.standardBodyInsets)
            .frame(width: width)
            .background(Color(NSColor.windowBackgroundColor))
            .preferredColorScheme(.dark)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size.width, width, accuracy: 0.1)
            let attachment = XCTAttachment(image: image)
            attachment.name = compact ? "Codex reset-credit details compact" : "Codex reset-credit details standard"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
