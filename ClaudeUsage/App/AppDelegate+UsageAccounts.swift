import AppKit
import Combine

extension AppDelegate {
    static func makeUsageAccountsController() -> UsageAccountsController {
        // 이 버전에서 처음 실행하는 기존 설치는 이전에 고른 메뉴바 계정을 그대로 쓴다.
        let isFirstRunWithAccounts = UserDefaults.standard.data(forKey: UsageAccountPreferences.key) == nil
        return UsageAccountsController(
            providers: [ClaudeUsageAccountProvider(), CodexUsageAccountProvider()],
            adoptsCurrentMenuBarAccount: isFirstRunWithAccounts && AppSettings.shared.welcomeState != .pending,
            isAutomaticRefreshEnabled: { AppSettings.shared.autoRefresh },
            isServiceEnabled: { AppSettings.shared.isProviderEnabled($0.providerKind) })
    }

    func bootstrapUsageAccounts() {
        let controller = usageAccountsController
        controller.onChange = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let target = usageAccountsController.codexMenuBarTarget
            if codexRefreshController.select(target) {
                let generation = codexRefreshController.selectionGeneration
                Task {
                    let preview = await controller.verifiedDisplay(
                        controller.cachedCodexDisplayState(for: target), for: .codex)
                    guard controller.codexMenuBarTarget == target,
                        codexRefreshController.selectionGeneration == generation
                    else { return }
                    let state = runtimeProviderState(for: .codex)
                    if let preview, state.lastSuccessfulPayload == nil, !state.isLoading, state.lastAttemptError == nil
                    {
                        codexRefreshController.retainDefaultPreview(
                            owner: preview.lastSuccessfulMetadata?.account?.identity)
                        setRuntimeProviderState(preview, for: .codex)
                        let complete = controller.hasCompleteCachedDisplay(preview)
                        if complete { observeAcceptedAccountPreview(preview, for: .codex) }
                        syncRuntimePresentation()
                        if complete { return }
                    }
                    refreshCodexUsage(force: true)
                }
                usageAccountsController.refreshIfNeeded()
            }
            controller.scheduleComparisonRefresh()
            updatePopoverViewModel()
            updateMenuBar()
            refreshServiceStatusPresentation()
            if let snapshot = controller.managedClaudeSnapshot() {
                if snapshot.hasAuthError {
                    NotificationManager.shared.updateAccountBoundary(.claude, accountID: nil)
                }
                NotificationCenter.default.post(name: .runtimeProviderStateUpdated, object: PopoverService.claude)
                refreshAdaptiveSchedule()
            }
        }
        controller.onClaudeDisplaySelection = { [weak self] account in
            self?.handleClaudeCredentialContextChanged(displayAccount: account)
        }
        controller.onMenuBarChoiceNeeded = { [weak self] choice, completion in
            self?.askMenuBarAccount(choice, completion: completion)
        }
        controller.onEnterManagedClaudeDisplay = { [weak self] in
            guard let self else { return }
            claudeCredentialRefreshGeneration &+= 1
            claudeCredentialRefreshTask?.cancel()
            claudeCredentialRefreshTask = nil
            claudeCredentialRefreshRequest = nil
            claudeRefreshController.cancel()
            claudeWebRecovery.cancel()
            claudeWebRetryTask?.cancel()
            usageAccountsController.bindRuntimeAccount(nil, for: .claude)
            withRuntimeState { $0.invalidateClaudeRequestContext() }
        }
        controller.onManagedClaudeSelectionChanged = { [weak self] in
            guard let self else { return }
            NotificationManager.shared.updateAccountBoundary(.claude, accountID: nil)
            resetFollowUpDueDates[.claude] = nil
            refreshAdaptiveSchedule()
        }
        controller.onSelectedManagedClaudeUsage = { [weak self] usage, metadata in
            guard let self, !isTerminating, let owner = metadata.notificationAccountKey(for: .claude) else { return }
            let policy = metadata.claudeProfileMetadata.map(ClaudeNotificationPolicy.init(metadata:))
            NotificationManager.shared.checkClaude(
                usage, accountID: owner, policy: policy)
        }
        controller.onManagedClaudeConnected = {
            AppSettings.shared.setProviderEnabled(true, for: .claude)
        }
        controller.onManagedClaudeReconnect = { [weak self] account in
            guard let self else { return }
            showSettingsWindow(destination: SettingsDestination(panel: .claude, section: .connection))
            usageAccountsController.beginManagedClaudeLogin(reconnecting: account)
        }
        controller.onWebReconnect = { [weak self, weak controller] account in
            guard let self else { return }
            if account.isDefaultLogin, controller?.isRuntime(account) == true,
                ClaudeAccountStore.shared.activeAccount()?.kind == .claudeCodeExternal
            {
                showLoginWindow(startCLIActivationOnOpen: true)
            } else {
                retryClaudeUsageFromUser(reconnect: true, account: account)
            }
        }
        controller.onDefaultLoginSwitched = { [weak self] service in self?.defaultLoginDidSwitch(service) }
        usageAccountsObserver = NotificationCenter.default.addObserver(
            forName: .claudeAccountsDidChange, object: nil, queue: .main
        ) { [weak controller] _ in
            MainActor.assumeIsolated { controller?.rediscover() }
        }
        // 서비스를 켜고 끄면 그 서비스의 계정을 찾거나 목록에서 뺀다.
        let enabledServices = {
            MainActor.assumeIsolated {
                Set(PopoverService.allCases.filter { AppSettings.shared.isProviderEnabled($0.providerKind) })
            }
        }
        usageAccountsProviderObservation = AppSettings.shared.objectWillChange
            .receive(on: RunLoop.main)
            .map { _ in enabledServices() }
            .prepend(enabledServices())
            .removeDuplicates()
            .dropFirst()
            .sink { [weak controller] _ in
                Task { @MainActor in
                    await controller?.discoverAndWait()
                    controller?.refreshIfNeeded()
                }
            }
        Task {
            await controller.discoverAndWait()
            controller.refreshIfNeeded()
        }
    }

    /// 메뉴바 계정 후보가 둘일 때 한 번만 묻는다. 기본 버튼은 서비스가 먼저 고른 계정이다.
    private func askMenuBarAccount(
        _ choice: UsageAccountMenuBarDefault, completion: @escaping (UsageAccount) -> Void
    ) {
        guard let alternative = choice.alternative else { return }
        let controller = usageAccountsController
        let preferred = choice.preferred
        let preferredName = controller.displayName(for: preferred.account)
        let alternativeName = controller.displayName(for: alternative.account)
        let alert = NSAlert()
        alert.messageText = "메뉴바에 표시할 \(preferred.account.service.displayName) 계정"
        alert.informativeText =
            "\(preferred.origin): \(preferredName)\n\(alternative.origin): \(alternativeName)"
        alert.addButton(withTitle: "\(preferredName) (\(preferred.origin))")
        alert.addButton(withTitle: "\(alternativeName) (\(alternative.origin))")
        NSApp.activate(ignoringOtherApps: true)
        completion(alert.runModal() == .alertSecondButtonReturn ? alternative.account : preferred.account)
    }

    private func defaultLoginDidSwitch(_ service: PopoverService) {
        switch service {
        case .claude:
            if usageAccountsController.hasManagedClaudeSelection {
                usageAccountsController.rediscover()
            } else {
                handleClaudeCredentialContextChanged(refreshOAuthCredentialInventory: true)
            }
        case .codex:
            CodexAuthManager.shared.clearCache()
            refreshCodexUsage(force: true)
        case .antigravity:
            break
        }
    }

    func multiAccountPresentations(now: Date = Date()) -> [PopoverService: MultiAccountPresentation] {
        let controller = usageAccountsController
        var result: [PopoverService: MultiAccountPresentation] = [:]
        for provider in controller.providers where controller.isMultiAccount(provider.service) {
            let service = provider.service
            result[service] = controller.comparisonPresentation(
                provider: provider, runtime: runtimeProviderSnapshot(for: service),
                basis: AppSettings.shared.usageValueBasis(for: service), now: now)
        }
        return result
    }
}

extension UsageAccountsController {
    func comparisonPresentation(
        provider: any UsageAccountProvider, runtime: RuntimeProviderSnapshot, basis: UsageValueBasis, now: Date = Date()
    )
        -> MultiAccountPresentation
    {
        let service = provider.service
        let visible = comparisonAccounts(for: service)
        let runtimeUsage = provider.runtimeUsage(from: runtime)
        let runtimeOwner = runtime.service == service ? runtime.lastSuccessfulMetadata?.account : nil
        let labels = tableLabels(for: visible)
        let rows = visible.map { account -> PopoverAccountRowData in
            let isSelected = isMenuBarSelected(account)
            let isRuntime = isSelected && runtimeOwner.map(account.matches) == true
            let state = self.states[account.id] ?? UsageAccountState()
            let archived = self.isArchived(account)
            let status: UsageAccountState.Status
            if isRuntime {
                status = runtime.accountRowStatus(hasUsage: runtimeUsage != nil)
            } else {
                let cachedStatus = state.status(isArchived: archived)
                status =
                    cachedStatus == .current && state.isExpired(at: now, maxAge: Self.refreshInterval)
                    ? .stale : cachedStatus
            }
            var row = PopoverAccountRowData(
                id: account.id, service: service, name: self.displayName(for: account),
                status: status,
                usage: isRuntime ? runtimeUsage : state.usage,
                fetchedAt: isRuntime ? runtime.lastUpdated : state.fetchedAt, isRuntime: isRuntime, basis: basis)
            row.canRefreshComparison = canRefreshComparison(account)
            row.usageRetryAt =
                isSelected
                ? runtime.nextRefreshAllowedAt : comparisonRetryAt(for: account, now: now)
            row.isCheckingUsage =
                isSelected ? runtime.isLoading : isComparisonPending(account) && row.usageRetryAt == nil
            if !archived, service == .claude || service == .codex {
                if isSelected {
                    row.menuBarSelection = .selected
                } else if canShowInMenuBar(account) {
                    row.menuBarSelection = .available
                }
            }
            row.email = labels[account.id]?.email
            row.scopeName = labels[account.id]?.scopeName
            if !isRuntime, status == .current {
                row.comparisonExpiresAt = state.expirationDate(maxAge: Self.refreshInterval)
            }
            if !archived, account.identity.mergeKey != nil,
                status == .current || status == .stale || status == .manualRefreshRequired
            {
                let payload = isRuntime ? runtime.displayPayload : cachedComparisonPayload(for: account)
                row.displayPayload = payload
                if service == .claude, case .claude(let usage) = payload {
                    if isRuntime, let overage = runtime.claudeOverage {
                        row.claudeOverage = overage
                        row.claudeOverageUpdatedAt = runtime.claudeOverageUpdatedAt ?? row.fetchedAt
                        row.claudeOverageIsStale = runtime.claudeOverageIsStale || status == .stale
                    } else if let overage = usage.extraUsage {
                        row.claudeOverage = overage
                        row.claudeOverageUpdatedAt = row.fetchedAt
                        row.claudeOverageIsStale = status != .current
                    }
                }
                if service != .claude {
                    let credits = resetCreditPresentation(
                        payload: payload, service: service, accountKey: account.id, fetchedAt: row.fetchedAt,
                        status: row.status)
                    row.resetCreditSummary = credits.summary
                    row.resetCreditIsNew = credits.isNew
                    row.resetCreditReceipt = credits.receipt
                }
                row.quotaAvailability =
                    isRuntime
                    ? runtime.quotaAvailability(now: now)
                    : payload?.quotaAvailability(isCurrent: status == .current, now: now) ?? .empty
                if case .codex(let usage) = payload {
                    row.codexSessionSlot = usage.sessionWindowWithSourceSlot?.slot
                    row.codexWeeklySlot = usage.weeklyWindowWithSourceSlot?.slot
                }
            }
            if !archived, row.displayPayload == nil, let usage = row.usage {
                row.quotaAvailability = QuotaAvailability(
                    limits: UsageLimitCatalog.comparisonFallback(usage, service: service), isCurrent: false, now: now)
            }
            if !archived, service == .claude {
                let credits: ClaudeResetCreditPresentation
                if isMenuBarSelected(account) {
                    let selected = selectedClaudeResetCredits(for: runtime, now: now)
                    credits = selected.presentation
                    row.resetCreditReceipt = selected.receipt
                } else {
                    let reading = claudeCreditReading(for: account, now: now)
                    if let current = reading.current {
                        credits = .current(current)
                    } else if let previous = reading.historical {
                        credits = .lastConfirmed(count: previous.count, at: previous.observedAt)
                    } else {
                        credits = .unknown
                    }
                    row.resetCreditReceipt = claudeCreditReceipt(for: account, summary: reading.current)
                }
                row.resetCreditSummary = credits.currentSummary
                row.resetCreditIsNew = row.resetCreditReceipt != nil
                if case .lastConfirmed = credits { row.previousResetCreditText = credits.statusText }
            }
            return row
        }
        return MultiAccountPresentation(service: service, rows: rows)
    }
}
