//
//  AppDelegate.swift
//  ClaudeUsage
//
//  AppKit 진입점과 코디네이터/서비스 구성만 담당
//

import AppKit
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate {
    var ownsSingleInstanceLease = false
    var didFinishRuntimeLaunch = false
    var statusItem: NSStatusItem?
    let refreshScheduler = RefreshScheduler()
    lazy var refreshConfiguration = RuntimeRefreshConfiguration(settings: .shared)
    let sessionActivityMonitor = SessionActivityMonitor()
    var lastPopoverOpenedAt: Date?
    var claudePreparedRetryScope: ServerRetryScope?
    var resetFollowUpDueDates: [PopoverService: Date] = [:]
    var antigravityRefreshTask: Task<Void, Never>?
    var antigravityRefreshGeneration: UInt64 = 0
    var resetFollowUpTimers: [PopoverService: Timer] = [:]
    var popoverCloseObserver: NSObjectProtocol?
    var viewedResetCreditRows: Set<ResetCreditVisibility.SeenRow> = []
    let usageAccountsController = AppDelegate.makeUsageAccountsController()
    var usageAccountsObserver: NSObjectProtocol?
    var usageAccountsProviderObservation: AnyCancellable?
    var usageAccountsTimer: Timer?
    let updateCoordinator = AppUpdateCoordinator()
    lazy var apiService = ClaudeAPIService()
    var pendingClaudeDisplayAccount: UsageAccount?
    let codexAPIService = CodexAPIService(authManager: CodexAuthManager.shared)
    lazy var codexRefreshController = makeCodexRefreshController()
    lazy var antigravityRuntimeTask:
        Task<
            AntigravityProductRuntimeComposition,
            Never
        > = {
            let settingsBootstrap =
                AntigravityApplicationBootstrap
                    .prepareSettings()
            return Task {
                await AntigravityProductRuntimeLoader
                    .makeProduction(
                        settingsBootstrap:
                            settingsBootstrap
                    )
            }
        }()
    let popoverCoordinator = AppPopoverCoordinator()
    let runtimeObservationCoordinator = AppRuntimeObservationCoordinator()
    let settingsWindowCoordinator = SettingsWindowCoordinator()
    let loginWindowCoordinator = LoginWindowCoordinator()
    let whatsNewWindowCoordinator = WhatsNewWindowCoordinator()
    let runtimeState = AppRuntimeStateFacade()

    var statusTimer: Timer?
    var appearanceObservation: NSKeyValueObservation?
    var accessibilityDisplayObservation: NSObjectProtocol?
    var menuBarAppearanceChangeState =
        MenuBarAppearanceChangeState()
    var menuBarUpdateRequestState =
        MenuBarUpdateRequestState()
    var menuBarContentApplicationState =
        MenuBarContentApplicationState()
    var statusItemPlacementCheckTask: Task<Void, Never>?
    var lastObservedProviderSelectionState: ProviderSelectionState?
    var eventMonitor: Any?
    var popoverLocalClickMonitor: Any?
    var popoverGlobalClickMonitor: Any?
    var isPresentingPopover = false
    var isShowingStatusContextMenu = false
    let serviceStatusHover = ServiceStatusHoverController(presenter: ServiceStatusPanelWindowPresenter())
    var claudeCredentialRefreshTask: Task<Void, Never>?
    lazy var claudeRefreshController = makeClaudeRefreshController()
    lazy var claudeWebRecovery = makeClaudeWebRecovery()
    var claudeWebRetryTask: Task<Void, Never>?
    var pendingClaudeWebRecovery: ClaudeWebSessionRecoveryCoordinator.Request?
    var claudeManualSessionIntent: ClaudeWebSessionSaveIntent = .recoverExisting
    var claudeCredentialRefreshGeneration = 0
    var claudeCredentialRefreshRequest: ClaudeCredentialRefreshRequest?
    var antigravityRuntimeObservationTask:
        Task<Void, Never>?
    var antigravityRuntimeBootstrapTask:
        Task<Void, Never>?
    var antigravityTerminationTask:
        Task<Void, Never>?
    var antigravityTerminationTimeoutTask:
        Task<Void, Never>?
    var settingsWindowPresentationTask:
        Task<Void, Never>?
    var pendingSettingsSection: SettingsSection?
    var hasRepliedToTermination = false
    /// 종료를 시작한 뒤에는 조회와 타이머를 새로 시작하지 않는다.
    var isTerminating = false

    var popover: NSPopover? { popoverCoordinator.popover }
    var popoverViewModel: PopoverViewModel { popoverCoordinator.viewModel }
    lazy var runtimeRefreshHandlers: [PopoverService: (Bool) -> Void] =
        RuntimeRefreshHandlerRegistry.makeHandlers(
            refreshClaude: { [weak self] force in self?.refreshUsage(force: force) },
            refreshCodex: { [weak self] force in self?.refreshCodexUsage(force: force) },
            refreshAntigravity: { [weak self] force in self?.refreshAntigravityUsage(force: force) }
        )
}
