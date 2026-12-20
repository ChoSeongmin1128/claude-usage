import AppKit
import XCTest
@testable import ClaudeUsage

@MainActor
final class PopoverInteractionTests: XCTestCase {
    private let overage = OverageSpendLimitResponse(
        monthlyCreditLimitCents: 10000, usedCreditsCents: 300,
        isEnabled: true, outOfCredits: false, currency: "USD"
    )

    func testEscapeClosesOnlyAShownUnpinnedPopoverWithoutModifiers() {
        func closes(
            keyCode: UInt16 = PopoverEscapeKey.keyCode, modifiers: NSEvent.ModifierFlags = [],
            inPopover: Bool = true, pinned: Bool = false
        ) -> Bool {
            PopoverEscapeKey.closesPopover(
                keyCode: keyCode, modifierFlags: modifiers, isInShownPopover: inPopover, isPinned: pinned)
        }

        XCTAssertTrue(closes())
        XCTAssertTrue(closes(modifiers: [.capsLock, .function]))
        XCTAssertFalse(closes(pinned: true))
        XCTAssertFalse(closes(inPopover: false))
        XCTAssertFalse(closes(keyCode: 36))
        for modifier: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            XCTAssertFalse(closes(modifiers: modifier))
        }
    }

    func testDeactivationClosesUnpinnedPopoverUnlessAnAnchorPressIsInProgress() {
        let anchor = NSRect(x: 100, y: 200, width: 20, height: 20)
        let onAnchor = NSPoint(x: 110, y: 210)
        let besideAnchor = NSPoint(x: 122, y: 210)

        @MainActor
        func shouldDismiss(
            isShown: Bool = true, isPinned: Bool = false, mousePressed: Bool = false,
            pointer: NSPoint, hasAnchor: Bool = true
        ) -> Bool {
            PopoverOutsideClick.shouldDismissOnDeactivation(
                isShown: isShown, isPinned: isPinned, isPrimaryOrSecondaryMousePressed: mousePressed,
                pointerLocation: pointer, anchorScreenFrame: hasAnchor ? anchor : nil)
        }

        XCTAssertTrue(shouldDismiss(pointer: onAnchor))
        XCTAssertFalse(shouldDismiss(isPinned: true, pointer: besideAnchor))
        XCTAssertFalse(shouldDismiss(isShown: false, pointer: besideAnchor))
        XCTAssertFalse(shouldDismiss(mousePressed: true, pointer: onAnchor))
        XCTAssertTrue(shouldDismiss(mousePressed: true, pointer: besideAnchor))
        XCTAssertTrue(shouldDismiss(mousePressed: true, pointer: onAnchor, hasAnchor: false))
    }

    func testSupplementalUsageCannotSurviveAnAccountBoundary() {
        let facade = AppRuntimeStateFacade()
        let viewModel = PopoverViewModel()
        facade.activeClaudeAccountID = "A"
        facade.applyClaudeSupplementalUsage(
            .success(overage, fetchedAt: Date()), accountID: "A",
            ownerKey: fixtureClaudeMetadata(accountID: "A").supplementalAccountKey)
        facade[.claude] = quotaState(accountID: "A")
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])
        XCTAssertEqual(viewModel.overage, overage)

        let revisionA = facade.claudeRequestRevision
        facade.activeClaudeAccountID = "B"
        facade[.claude] = RuntimeProviderState()
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])
        XCTAssertNil(viewModel.overage)
        facade[.claude] = quotaState(accountID: "B")
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])
        XCTAssertNil(viewModel.overage)
        XCTAssertNil(facade.lastOverageFetchAt)

        facade.activeClaudeAccountID = "A"
        XCTAssertNotEqual(facade.claudeRequestRevision, revisionA, "A → B → A must reject the original request")
    }

    func testSameAccountTemporaryFailureRetainsSupplementalUsage() {
        let facade = AppRuntimeStateFacade()
        facade.activeClaudeAccountID = "A"
        facade.applyClaudeSupplementalUsage(
            .success(overage, fetchedAt: Date()), accountID: "A",
            ownerKey: fixtureClaudeMetadata(accountID: "A").supplementalAccountKey)
        var state = quotaState(accountID: "A")
        _ = RuntimeProviderRefreshCoordinator.applyFailure(
            state: &state, error: .networkError("fixture"), minimumInterval: 30
        )
        facade[.claude] = state
        XCTAssertEqual(facade.snapshot(for: .claude, codexAuthenticated: false).claudeOverage, overage)
        facade.clearClaudePresentationState()
        XCTAssertNil(facade.snapshot(for: .claude, codexAuthenticated: false).claudeOverage)
    }

    func testSnapshotDoesNotAttachSupplementalUsageToAnotherQuotaAccount() {
        let facade = AppRuntimeStateFacade()
        facade.activeClaudeAccountID = "B"
        facade.applyClaudeSupplementalUsage(
            .success(overage, fetchedAt: Date()), accountID: "B",
            ownerKey: fixtureClaudeMetadata(accountID: "B").supplementalAccountKey)
        facade[.claude] = quotaState(accountID: "A")
        XCTAssertNil(facade.snapshot(for: .claude, codexAuthenticated: false).claudeOverage)
    }

    func testSupplementalFailureAndSkippedFetchKeepTheSuccessfulValueAndTime() {
        let facade = AppRuntimeStateFacade()
        let checkedAt = Date(timeIntervalSince1970: 100)
        facade.activeClaudeAccountID = "A"
        facade[.claude] = quotaState(accountID: "A")
        facade.applyClaudeSupplementalUsage(
            .success(overage, fetchedAt: checkedAt), accountID: "A",
            ownerKey: fixtureClaudeMetadata(accountID: "A").supplementalAccountKey)
        facade.applyClaudeSupplementalUsage(
            .failed, accountID: "A", ownerKey: fixtureClaudeMetadata(accountID: "A").supplementalAccountKey)
        facade.applyClaudeSupplementalUsage(
            .unchanged, accountID: "A", ownerKey: fixtureClaudeMetadata(accountID: "A").supplementalAccountKey)
        let snapshot = facade.snapshot(for: .claude, codexAuthenticated: false)
        XCTAssertEqual(snapshot.claudeOverage, overage)
        XCTAssertEqual(snapshot.claudeOverageUpdatedAt, checkedAt)
        XCTAssertTrue(snapshot.claudeOverageIsStale)
        facade.applyClaudeSupplementalUsage(
            .success(overage, fetchedAt: checkedAt.addingTimeInterval(300)), accountID: "A",
            ownerKey: fixtureClaudeMetadata(accountID: "A").supplementalAccountKey)
        XCTAssertFalse(facade.snapshot(for: .claude, codexAuthenticated: false).claudeOverageIsStale)
    }

    func testManualRefreshIgnoresRepeatsUntilDoneThenStaysQuietForTenSeconds() {
        let base = Date()
        var clock = base
        let viewModel = PopoverViewModel(now: { clock })
        var requests: [PopoverService] = []
        viewModel.onRefreshService = { requests.append($0) }

        viewModel.refresh(service: .claude)
        viewModel.refresh(service: .claude)
        XCTAssertEqual(requests, [.claude])
        XCTAssertEqual(viewModel.refreshHelp(for: .claude, isLoading: false), "사용량 갱신 중")

        viewModel.selectService(.codex)
        XCTAssertNil(viewModel.manualRefreshAvailableAt(for: .codex))
        viewModel.refresh()
        XCTAssertEqual(requests, [.claude, .codex])

        let facade = AppRuntimeStateFacade()
        facade[.claude] = quotaState(accountID: "A")
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])
        XCTAssertNotNil(viewModel.manualRefreshAvailableAt(for: .claude))
        XCTAssertEqual(viewModel.refreshHelp(for: .claude, isLoading: false), "방금 갱신됨")
        viewModel.refresh(service: .claude)
        XCTAssertEqual(requests, [.claude, .codex])

        clock = base.addingTimeInterval(11)
        XCTAssertNil(viewModel.manualRefreshAvailableAt(for: .claude))
        viewModel.refresh(service: .claude)
        XCTAssertEqual(requests, [.claude, .codex, .claude])
    }

    func testFailedRequestReleasesTheManualRefreshButton() {
        let base = Date()
        let viewModel = PopoverViewModel(now: { base })
        var requests: [PopoverService] = []
        viewModel.onRefreshService = { requests.append($0) }
        viewModel.refresh(service: .claude)

        var state = RuntimeProviderState()
        RuntimeProviderRefreshCoordinator.applySuccess(
            state: &state,
            payload: .claude(ClaudeUsageResponse(fiveHour: UsageWindow(utilization: 8, resetsAt: nil), sevenDay: nil)),
            metadata: fixtureClaudeMetadata(accountID: "A"), updatedAt: base.addingTimeInterval(-600))
        _ = RuntimeProviderRefreshCoordinator.applyFailure(
            state: &state, error: .serverError(404), minimumInterval: 120)
        let facade = AppRuntimeStateFacade()
        facade[.claude] = state
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])

        XCTAssertNotEqual(viewModel.refreshHelp(for: .claude, isLoading: false), "사용량 갱신 중")
        viewModel.refresh(service: .claude)
        XCTAssertEqual(requests, [.claude, .claude])
    }

    func testRetryAfterBlocksManualRefreshWithCountdown() {
        let base = Date()
        let viewModel = PopoverViewModel(now: { base })
        var state = quotaState(accountID: "A")
        _ = RuntimeProviderRefreshCoordinator.applyFailure(
            state: &state, error: .rateLimited(retryAfter: 90), minimumInterval: 120)
        let facade = AppRuntimeStateFacade()
        facade[.claude] = state
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])
        XCTAssertNotNil(viewModel.manualRefreshAvailableAt(for: .claude))
        XCTAssertTrue(viewModel.refreshHelp(for: .claude, isLoading: false).hasSuffix("초 후 다시 시도"))
    }

    func testHeaderRefreshStillRequestsOtherAccountsWhenSelectedAccountIsRateLimited() {
        let now = Date()
        let viewModel = PopoverViewModel(now: { now })
        let facade = AppRuntimeStateFacade()
        var state = quotaState(accountID: "A")
        _ = RuntimeProviderRefreshCoordinator.applyFailure(
            state: &state, error: .rateLimited(retryAfter: 90), minimumInterval: 120)
        facade[.claude] = state
        viewModel.update(snapshots: [facade.snapshot(for: .claude, codexAuthenticated: false)])
        var comparison = PopoverAccountRowData(
            id: "B", service: .claude, name: "B", status: .stale, usage: nil,
            fetchedAt: nil, isRuntime: false, basis: .remaining)
        comparison.canRefreshComparison = true
        viewModel.multiAccount[.claude] = .init(service: .claude, rows: [comparison])
        var selectedRequests: [PopoverService] = []
        var comparisonRequests: [PopoverService] = []
        viewModel.onRefreshService = { selectedRequests.append($0) }
        viewModel.onRefreshComparisonAccounts = { comparisonRequests.append($0) }

        XCTAssertTrue(viewModel.canRefresh(service: .claude))
        viewModel.refreshSelectedAccount(.claude)
        XCTAssertTrue(comparisonRequests.isEmpty)
        viewModel.refresh(service: .claude)
        XCTAssertEqual(selectedRequests, [])
        XCTAssertEqual(comparisonRequests, [.claude])

        comparison.isCheckingUsage = true
        viewModel.multiAccount[.claude] = .init(service: .claude, rows: [comparison])
        XCTAssertFalse(viewModel.canRefresh(service: .claude))
        XCTAssertTrue(viewModel.isRefreshingComparisonAccounts(.claude))
    }

    func testServiceSettingsActionsUseCanonicalDestinationCallback() throws {
        let suite = "PopoverSettingsRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let coordinator = AppPopoverCoordinator(settings: settings, reduceMotion: { true })
        var destinations: [SettingsDestination] = []
        coordinator.configure(
            initialService: .claude,
            onRefreshService: { _ in },
            onOpenSettingsDestination: { destinations.append($0) },
            onServiceSelected: { _ in },
            onLayoutChanged: { _, _ in },
            onPinChanged: { _, _ in }
        )
        let model = coordinator.viewModel

        for service in [PopoverService.claude, .codex, .antigravity] {
            model.selectService(service)
            let host = ProviderPopoverContentHost(
                viewModel: model, settings: settings, service: service,
                layoutSpec: model.layoutSpec(for: service, settings: settings), sections: [],
                onOpenDisplaySettings: {}
            )
            destinations.removeAll()
            host.action(for: .openSettings)?()
            XCTAssertEqual(
                destinations,
                [
                    SettingsDestination(panel: .accounts, section: .accounts(for: service.providerKind)),
                ])
            XCTAssertEqual(model.selectedService, service)
        }
    }

    func testEmptySelectionAndDesignIntroductionRouteToTheirOwnSettingsSections() throws {
        let suite = "PopoverSettingsDisplayRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let model = PopoverViewModel(updateRuntimeState: UpdateRuntimeState(settings: settings))
        var destinations: [SettingsDestination] = []
        model.onOpenSettingsDestination = { destinations.append($0) }
        for service in [PopoverService.claude, .codex, .antigravity] {
            model.selectService(service)
            destinations.removeAll()
            model.openSettings(for: service, section: .popover)
            model.openSettings(panel: .display)
            XCTAssertEqual(
                destinations,
                [
                    SettingsDestination(panel: .service(service.providerKind), section: .popover),
                    SettingsDestination(panel: .display),
                ])
            XCTAssertEqual(model.selectedService, service)
        }

        let summary = CatalogPopoverPresentationAdapter.emptySelectionSummary()
        for service in [PopoverService.claude, .codex] {
            model.selectService(service)
            let host = ProviderPopoverContentHost(
                viewModel: model, settings: settings, service: service,
                layoutSpec: model.layoutSpec(for: service, settings: settings), sections: [],
                onOpenDisplaySettings: { model.openSettings(for: service, section: .popover) }
            )
            destinations.removeAll()
            host.action(for: summary.action)?()
            XCTAssertEqual(
                destinations, [SettingsDestination(panel: .service(service.providerKind), section: .popover)])
            XCTAssertEqual(model.selectedService, service)
        }
    }

    func testLoginFallbackRoutesClaudeConnectionWithoutChangingVisibleService() {
        let model = PopoverViewModel()
        model.selectService(.codex)
        var destinations: [SettingsDestination] = []
        model.onOpenSettingsDestination = { destinations.append($0) }

        model.startClaudeLogin()

        XCTAssertEqual(destinations, [SettingsDestination(panel: .claude, section: .connection)])
        XCTAssertEqual(model.selectedService, .codex)
        var loginsStarted = 0
        model.onStartClaudeLogin = { loginsStarted += 1 }
        model.startClaudeLogin()
        XCTAssertEqual(loginsStarted, 1)
        XCTAssertEqual(destinations.count, 1)
    }

    private func quotaState(accountID: String) -> RuntimeProviderState {
        var state = RuntimeProviderState()
        RuntimeProviderRefreshCoordinator.applySuccess(
            state: &state,
            payload: .claude(
                ClaudeUsageResponse(
                    fiveHour: UsageWindow(utilization: 8, resetsAt: nil), sevenDay: nil
                )),
            metadata: fixtureClaudeMetadata(accountID: accountID)
        )
        return state
    }
}
