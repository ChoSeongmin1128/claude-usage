import Foundation

extension AppDelegate {
    // MARK: - Runtime Presentation

    func syncRuntimePresentation() {
        updateMenuBar()
        updatePopoverViewModel()
        refreshAdaptiveSchedule()
    }

    func runtimeProviderSnapshots() -> [RuntimeProviderSnapshot] {
        ServiceSelectionHelper.supportedPopoverServices.map(runtimeProviderSnapshot(for:))
    }

    func runtimeProviderSnapshot(for service: PopoverService) -> RuntimeProviderSnapshot {
        if service == .claude, let managed = usageAccountsController.managedClaudeSnapshot() { return managed }
        return withRuntimeState {
            $0.snapshot(
                for: service,
                codexAuthenticated: isCodexDisplayAccountAvailable
            )
        }
    }

    var isClaudeMenuBarAccountSwitchRefreshing: Bool {
        let snapshot = runtimeProviderSnapshot(for: .claude)
        let isLegacySwitch = !usageAccountsController.hasManagedClaudeSelection && claudeCredentialRefreshRequest != nil
        return (snapshot.isLoading || isLegacySwitch)
            && (!snapshot.hasContent || snapshot.isClaudeDisplayPreviewUnverified)
    }

    func runtimePresentationState(for service: PopoverService) -> RuntimeProviderPresentationState {
        let snapshot = runtimeProviderSnapshot(for: service)
        let hasContent =
            service == .antigravity
                ? currentAntigravityRuntimeSnapshot
                    .hasQuotaContent
                : snapshot.hasContent
        return RuntimeProviderPresentationState(
            service: service,
            lastUpdated: snapshot.lastUpdated,
            hasContent: hasContent,
            error: snapshot.error,
            lastAttemptState: snapshot.lastAttemptState,
            nextRefreshAllowedAt: snapshot.nextRefreshAllowedAt
        )
    }

    func runtimeActivationState(for service: PopoverService, enabled: Bool) -> RuntimeProviderActivationState {
        let snapshot = runtimeProviderSnapshot(for: service)
        return RuntimeProviderActivationState(
            service: service,
            enabled: enabled,
            hasCredential: snapshot.hasCredential
        )
    }

    // MARK: - Monitoring

    /// 진행 중인 조회는 조회 준비 단계가 겹치지 않게 막으므로 여기서 조회 중 표시를 풀지 않는다.
    func startMonitoring() {
        updateMenuBar()
        updatePopoverViewModel()
        refreshAll(force: true)
        startTimer()
    }

    func syncRefreshTimerState() {
        guard !isTerminating else { return }
        let change = refreshScheduler.sync(
            autoRefresh: refreshConfiguration.autoRefresh,
            shouldPoll: shouldPollRuntimeProviders,
            intervals: adaptiveRefreshIntervals()
        ) { [weak self] dueServices in
            guard let self, self.refreshConfiguration.autoRefresh, self.shouldPollRuntimeProviders else { return }
            for service in dueServices where self.refreshableServices.contains(service) {
                self.performRuntimeAction(.refresh(service: service, force: false))
            }
        }

        switch change {
        case .started(let interval):
            Logger.info("자동 갱신 주기 \(Int(interval))초")
        case .stopped:
            Logger.info("자동 새로고침 비활성화")
        case .unchanged:
            break
        }
    }

    func startTimer() {
        syncRefreshTimerState()
    }

    // MARK: - Observers

    func bindRuntimeObservers() {
        refreshConfiguration = RuntimeRefreshConfiguration(settings: .shared)
        lastObservedProviderSelectionState =
            AppSettings.shared.providerSelectionState
        runtimeObservationCoordinator.bind(
            onRefreshConfigurationChanged: { [weak self] configuration in
                guard let self else { return }
                self.refreshConfiguration = configuration
                self.syncRefreshTimerState()
                self.scheduleResetFollowUps()
                self.usageAccountsController.refreshIfNeeded()
            },
            onUpdateConfigurationChanged: { [weak self] in
                self?.syncUpdateCheckState(runImmediate: true)
            },
            onMenuBarDisplayChanged: { [weak self] in
                self?.updateMenuBar()
            },
            onProviderSelectionChanged: { [weak self] selectionState in
                guard let self else { return }
                let previous =
                    self.lastObservedProviderSelectionState
                    ?? selectionState
                self.lastObservedProviderSelectionState = selectionState
                self.handleProviderSelectionTransition(from: previous, to: selectionState)
            },
            onClaudeCredentialContextChanged: { [weak self] in
                guard let self else { return }
                if usageAccountsController.hasManagedClaudeSelection {
                    usageAccountsController.rediscover()
                } else {
                    handleClaudeCredentialContextChanged()
                }
            },
            onAntigravityDisabled: { [weak self] in
                self?.cancelAntigravityRefresh()
            },
            onUsageDisplayModeChanged: { [weak self] in
                guard let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    let runtime = await antigravityRuntimeTask.value
                    let basis = AppSettings.shared.usageDisplayMode.basis
                    let revision = AppSettings.shared.usageDisplayModeRevision
                    await runtime.runtimeController.setUsageDisplayBasis(basis, revision: revision)
                }
            },
            onTimeFormatChanged: { [weak self] in
                guard let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    let runtime = await antigravityRuntimeTask.value
                    await runtime.runtimeController.setTimeFormat(
                        AppSettings.shared.timeFormat)
                }
            },
            onPopoverBehaviorChanged: { [weak self] in
                self?.applyPopoverBehavior()
            }
        )
    }

    @discardableResult
    func handleClaudeCredentialContextChanged(
        refreshOAuthCredentialInventory: Bool = false,
        requireUsageValidation: Bool = false,
        displayAccount: UsageAccount? = nil
    ) -> Task<Void, Never> {
        let accountState = ClaudeAccountStore.shared.state()
        let requestedAccountID = accountState.activeAccountID
        let previousAccountID = withRuntimeState { $0.activeClaudeAccountID }
        let shouldRefreshOAuthCredentialInventory =
            ClaudeCredentialRefreshRequest.shouldRefreshOAuthInventory(
                explicitlyRequested: refreshOAuthCredentialInventory,
                previousAccountID: previousAccountID,
                activeAccount: accountState.activeAccount
            )
        let request = ClaudeCredentialRefreshRequest(
            accountID: requestedAccountID,
            organizationID: accountState.activeAccount?.userSelectedPreferredOrganizationID,
            refreshOAuthCredentialInventory: shouldRefreshOAuthCredentialInventory,
            requireUsageValidation: requireUsageValidation
        )
        if let activeRequest = claudeCredentialRefreshRequest,
           activeRequest.satisfies(request),
           let activeTask = claudeCredentialRefreshTask {
            return activeTask
        }

        claudeCredentialRefreshGeneration &+= 1
        let generation = claudeCredentialRefreshGeneration
        claudeCredentialRefreshTask?.cancel()
        claudeRefreshController.cancel()
        claudeCredentialRefreshRequest = request
        let selected =
            displayAccount
            ?? usageAccountsController.comparisonAccounts(for: .claude).first {
                usageAccountsController.isMenuBarSelected($0)
        }
        let candidatePreview = selected.flatMap { usageAccountsController.cachedClaudeDisplayState(for: $0) }
        var immediatePreview =
            candidatePreview
            ?? selected.flatMap { usageAccountsController.historicalClaudeDisplayState(for: $0) }
        immediatePreview?.cachedAccountObservation = .stale
        immediatePreview?.isClaudeDisplayPreviewUnverified = true
        resetClaudeRuntimeAfterAccountBoundaryChange(refreshHealthSnapshot: false, preview: immediatePreview)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.claudeCredentialRefreshGeneration {
                    self.claudeCredentialRefreshTask = nil
                    self.claudeCredentialRefreshRequest = nil
                    self.updateMenuBar()
                    self.updatePopoverViewModel()
                }
            }
            let preview = await usageAccountsController.verifiedDisplay(candidatePreview, for: .claude)
            guard !Task.isCancelled, generation == claudeCredentialRefreshGeneration else { return }
            if let preview {
                usageAccountsController.bindRuntimeAccount(preview.lastSuccessfulMetadata?.account, for: .claude)
                setRuntimeProviderState(preview, for: .claude)
                syncRuntimePresentation()
            }
            await apiService.reloadActiveAccount()

            async let snapshotTask = apiService.fetchUsageHealthSnapshot(
                refreshOAuthCredentialInventory: shouldRefreshOAuthCredentialInventory
            )
            async let metadataTask = apiService.fetchCachedProfileMetadata()
            let snapshot = await snapshotTask
            let cachedProfileMetadata = await metadataTask
            let responseAccountID = await apiService.currentActiveAccountID()
            guard !Task.isCancelled,
                  requestedAccountID == responseAccountID else {
                return
            }
            let keepPreview: Bool
            if let preview, !requireUsageValidation, !refreshOAuthCredentialInventory,
                snapshot.runtime.credentialAvailability.hasAnyCredential
            {
                keepPreview = usageAccountsController.hasCompleteCachedDisplay(preview)
            } else {
                keepPreview = false
            }
            guard !Task.isCancelled else { return }
            let usageTask: Task<Void, Never>? = await MainActor.run {
                guard generation == self.claudeCredentialRefreshGeneration else { return nil }
                self.currentClaudeProfileMetadata = cachedProfileMetadata
                self.currentClaudeNotificationPolicy = cachedProfileMetadata.map(ClaudeNotificationPolicy.init(metadata:))
                self.applyUsageHealthSnapshot(snapshot)

                let providerEnabled = ServiceSelectionHelper.isEnabled(.claude, settings: AppSettings.shared)
                if providerEnabled {
                    self.syncRefreshTimerState()
                }
                if keepPreview, let preview {
                    // The health snapshot resets the old account's runtime state on an account switch.
                    if self.runtimeProviderState(for: .claude).lastSuccessfulPayload == nil {
                        self.setRuntimeProviderState(preview, for: .claude)
                    }
                    self.observeAcceptedAccountPreview(preview, for: .claude)
                }
                if !keepPreview,
                    ClaudeCredentialRefreshRequest.shouldAttemptUsage(
                    activeAccount: accountState.activeAccount,
                    providerEnabled: providerEnabled,
                    requireUsageValidation: requireUsageValidation
                ) {
                    return self.refreshUsage(
                        force: true,
                        syncHealthAfterCompletion: false,
                        allowWhenDisabled: requireUsageValidation
                    )
                }

                if !snapshot.runtime.credentialAvailability.hasAnyCredential,
                    self.runtimeProviderState(for: .claude).lastSuccessfulPayload == nil
                {
                    self.clearClaudePresentationState(markSetupIncomplete: false)
                }
                self.updateMenuBar()
                self.updatePopoverViewModel()
                self.syncRefreshTimerState()
                return nil
            }
            await usageTask?.value
        }
        claudeCredentialRefreshTask = task
        return task
    }

    func handleProviderSelectionTransition(from previous: ProviderSelectionState, to current: ProviderSelectionState) {
        let resolvedService = resolvedPopoverService()
        popoverViewModel.selectedService = resolvedService
        applyPopoverBehavior()

        for kind in ServiceSelectionHelper.supportedProviderKinds {
            let previousEnabled = previous.runtimeEnabledKinds.contains(kind)
            let currentEnabled = current.runtimeEnabledKinds.contains(kind)
            guard previousEnabled != currentEnabled,
                  let service = ServiceSelectionHelper.service(for: kind) else { continue }
            handleProviderEnabledChange(currentEnabled, for: service)
        }

        updatePopoverViewModel()
        startTimer()
        updateMenuBar()
    }

    func handleProviderEnabledChange(_ enabled: Bool, for service: PopoverService) {
        guard enabled, service == .codex else {
            applyProviderEnabledChange(enabled, for: service)
            return
        }
        // 앱이 켜진 뒤 codex login을 했을 수 있어 auth.json을 다시 읽고 판단한다.
        Task { @MainActor [weak self] in
            _ = try? await CodexAuthManager.shared.loadSnapshot()
            guard let self, AppSettings.shared.isProviderEnabled(service.providerKind) else { return }
            self.applyProviderEnabledChange(true, for: service)
        }
    }

    private func applyProviderEnabledChange(_ enabled: Bool, for service: PopoverService) {
        if enabled {
            resetTransientProviderAuthStateIfNeeded(for: service)
        }
        let action = RefreshOrchestration.actionForEnabledChange(
            state: runtimeActivationState(for: service, enabled: enabled)
        )
        performRuntimeAction(action)
    }

    func resetTransientProviderAuthStateIfNeeded(for service: PopoverService) {
        switch service {
        case .claude:
            return
        case .codex:
            if isCodexDisplayAccountAvailable {
                codexError = nil
                hasCodexAuthError = false
                nextCodexRefreshAllowedAt = runtimeProviderState(for: .codex).serverRetryNotBefore
            }
        case .antigravity:
            return
        }
    }

    // MARK: - API

    func refreshAll(force: Bool = false) {
        let actions = RefreshOrchestration.actionsForRefreshAll(
            supportedServices: ServiceSelectionHelper.supportedPopoverServices,
            refreshableServices: refreshableServices,
            settings: AppSettings.shared,
            force: force
        )

        for action in actions {
            performRuntimeAction(action)
        }
    }

    func performRuntimeAction(_ action: ProviderRuntimeAction) {
        guard !isTerminating else { return }
        switch action {
        case .refresh(let service, let force):
            refresh(service: service, force: force)
        case .clearState(let service):
            clearRuntimeServiceState(service)
        case .clearAndPromptAuth(let service):
            clearStateForAuthPrompt(service)
            showSettingsWindow()
        }
    }

    func refresh(service: PopoverService, force: Bool) {
        runtimeRefreshHandlers[service]?(force)
    }

    func clearRuntimeServiceState(_ service: PopoverService) {
        if service == .codex { codexRefreshController.cancel() }
        if service == .antigravity {
            cancelAntigravityRefresh()
            syncRuntimePresentation()
            return
        }

        if service == .claude {
            withRuntimeState { $0.invalidateClaudeRequestContext() }
            popoverViewModel.nextUsageRetryAt = nil
        }

        setRuntimeProviderState(
            RuntimeProviderRefreshCoordinator.clearedState(
                service: service,
                isCodexAuthenticated: isCodexDisplayAccountAvailable,
                requiresInteractiveSetup: false
            ),
            for: service
        )
    }

    func clearStateForAuthPrompt(_ service: PopoverService) {
        if service == .codex { codexRefreshController.cancel() }
        if service == .antigravity {
            syncRuntimePresentation()
            return
        }

        if service == .claude {
            withRuntimeState { $0.invalidateClaudeRequestContext() }
            popoverViewModel.nextUsageRetryAt = nil
        }

        usageAccountsController.bindRuntimeAccount(nil, for: service)
        setRuntimeProviderState(RuntimeProviderState(), for: service)
    }

    func resetClaudeRuntimeAfterAccountBoundaryChange(
        refreshHealthSnapshot: Bool = true, preview: RuntimeProviderState? = nil
    ) {
        if !usageAccountsController.hasManagedClaudeSelection {
            NotificationManager.shared.updateAccountBoundary(.claude, accountID: nil)
            resetFollowUpDueDates[.claude] = nil
        }
        claudeWebRecovery.cancel()
        withRuntimeState { $0.invalidateClaudeRequestContext() }
        popoverViewModel.nextUsageRetryAt = nil
        usageAccountsController.bindRuntimeAccount(nil, for: .claude)
        currentClaudeProfileMetadata = preview?.lastSuccessfulMetadata?.claudeProfileMetadata
        currentClaudeNotificationPolicy = nil
        setRuntimeProviderState(preview ?? RuntimeProviderState(), for: .claude)
        syncRuntimePresentation()
        if refreshHealthSnapshot {
            syncUsageHealthSnapshotToUI()
        }
    }

    private func claudeServerRetryScope() -> ServerRetryScope? {
        guard let account = ClaudeAccountStore.shared.activeAccount() else { return nil }
        switch account.kind {
        case .claudeCodeExternal:
            let slot = ClaudeCodeLoginSlot.defaultSlot()
            guard let identity = slot.identity() else { return nil }
            return .claudeCode(source: slot.configDirectory.path, identity: identity)
        case .webSession:
            return .claudeWeb(account: account)
        }
    }

    private func restoreServerRetry(for service: PopoverService, scope: ServerRetryScope?) {
        guard let deadline = usageAccountsController.serverRetryDeadline(for: scope) else { return }
        applyServerRetryDeadline(deadline, for: service)
    }

    private func applyServerRetryDeadline(_ deadline: Date, for service: PopoverService) {
        var state = runtimeProviderState(for: service)
        state.serverRetryNotBefore = max(state.serverRetryNotBefore ?? deadline, deadline)
        state.nextRefreshAllowedAt = max(state.nextRefreshAllowedAt ?? deadline, deadline)
        setRuntimeProviderState(state, for: service)
    }

    private func recordServerRetry(_ error: APIError, scope: ServerRetryScope?) {
        if let seconds = RefreshExecutionPolicy.serverRetryAfterSeconds(for: error) {
            usageAccountsController.recordServerRetry(seconds, for: scope)
        }
    }

    func prepareRefresh(
        for service: PopoverService,
        force: Bool,
        respectBackoffWithoutPayload: Bool = true
    ) -> Bool {
        if service == .claude {
            let scope = claudeServerRetryScope()
            if scope != claudePreparedRetryScope {
                claudePreparedRetryScope = scope
                updateRuntimeProviderState(for: service) { state in
                    if state.serverRetryNotBefore != nil { state.nextRefreshAllowedAt = nil }
                    state.serverRetryNotBefore = nil
                }
            }
            restoreServerRetry(for: service, scope: scope)
        }
        var state = runtimeProviderState(for: service)
        let preparation = RuntimeProviderRefreshCoordinator.prepareForRefresh(
            state: &state,
            force: force,
            respectBackoffWithoutPayload: respectBackoffWithoutPayload
        )
        setRuntimeProviderState(state, for: service)

        switch preparation {
        case .start:
            consumeResetFollowUp(for: service)
            if service == .claude {
                popoverViewModel.nextUsageRetryAt = state.nextRefreshAllowedAt
            }
            syncRuntimePresentation()
            return true
        case .skip(.backoff(let remainingSeconds, let nextAllowedAt)):
            Logger.debug("\(service.displayName) 갱신 스킵: 임시 오류 백오프 \(remainingSeconds)초 남음")
            if service == .claude {
                popoverViewModel.nextUsageRetryAt = nextAllowedAt
            }
            return false
        case .skip(.alreadyInFlight):
            Logger.debug("\(service.displayName) 갱신 스킵: 이미 요청 진행 중")
            return false
        }
    }

    @discardableResult
    func refreshUsage(
        force: Bool = false, syncHealthAfterCompletion: Bool = true, allowWhenDisabled: Bool = false
    ) -> Task<Void, Never>? {
        if usageAccountsController.hasManagedClaudeSelection {
            guard let task = usageAccountsController.refreshManagedClaudeSelection(force: force) else { return nil }
            consumeResetFollowUp(for: .claude)
            return task
        }
        return claudeRefreshController.refresh(
            force: force, syncHealthAfterCompletion: syncHealthAfterCompletion, allowWhenDisabled: allowWhenDisabled)
    }

    func makeClaudeRefreshController() -> ClaudeRefreshController {
        ClaudeRefreshController(
            apiService: apiService,
            host: .init(
                isEnabled: { ServiceSelectionHelper.isEnabled(.claude, settings: .shared) },
                prepare: { [weak self] force in self?.prepareRefresh(for: .claude, force: force) ?? false },
                beginRequest: { [weak self] in self?.withRuntimeState { $0.beginClaudeUsageRequest() } ?? UUID() },
                currentRequest: { [weak self] in self?.withRuntimeState { $0.claudeRequestRevision } ?? UUID() },
                releaseUnfinishedRequest: { [weak self] revision in
                    self?.withRuntimeState { $0.finishCancelledClaudeUsageRequest(revision) } ?? false
                },
                inputs: { [weak self] in
                    ClaudeRefreshController.Inputs(
                        lastOverageAttemptAt: self?.lastOverageAttemptAt,
                        overageOwnerKey: self?.withRuntimeState { $0.overageOwnerKey },
                        knownIdentities: self?.usageAccountsController.preferences.knownIdentities ?? [:])
                },
                applySuccess: { [weak self] result, profile, syncHealth in
                    self?.applyClaudeUsage(result, profile: profile, syncHealth: syncHealth)
                },
                applyFailure: { [weak self] error, metadata, syncHealth in
                    self?.applyClaudeFailure(error, metadata: metadata, syncHealth: syncHealth)
                },
                didReleaseRequest: { [weak self] in
                    guard let self else { return }
                    self.popoverViewModel.nextUsageRetryAt =
                        self.runtimeProviderState(for: .claude).nextRefreshAllowedAt
                    self.syncRuntimePresentation()
                },
                webUsageRetryDeadline: { [weak self] scope in
                    self?.usageAccountsController.serverRetryDeadline(for: scope)
                },
                applyWebUsageDeferral: { [weak self] deferred in
                    guard let self, claudeServerRetryScope()?.admitsClaudeWebUsage(at: deferred.scope) == true
                    else { return }
                    claudePreparedRetryScope = deferred.scope
                    applyServerRetryDeadline(deferred.deadline, for: .claude)
                }))
    }

    private func applyClaudeUsage(
        _ result: ClaudeRuntimeRefreshSuccess, profile: ClaudeProfileMetadata?, syncHealth: Bool
    ) {
        guard !usageAccountsController.hasManagedClaudeSelection else { return }
        let scopedMetadata = result.metadata.withClaudeProfileMetadata(profile)
        usageAccountsController.bindRuntimeAccount(scopedMetadata.account, for: .claude)
        if let candidate = scopedMetadata.account {
            usageAccountsController.rememberRuntimeUsage(
                .init(claude: result.usage), account: candidate, for: .claude, now: result.fetchedAt,
                payload: .claude(result.usage), metadata: scopedMetadata, credentialRevision: result.credentialRevision)
        }
        if let candidate = scopedMetadata.account, candidate.source.role == .web {
            ClaudeAccountStore.shared.mergeIdentity(
                ClaudeAccountIdentity(
                    email: candidate.identity.email,
                    organizationName: candidate.identity.organizationName,
                    organizationID: candidate.identity.organizationID),
                for: candidate.source.reference)
        }
        currentClaudeProfileMetadata = scopedMetadata.claudeProfileMetadata
        currentClaudeNotificationPolicy = scopedMetadata.claudeProfileMetadata.map(
            ClaudeNotificationPolicy.init(metadata:))
        if let accountID = result.provenance.accountID {
            withRuntimeState {
                $0.applyClaudeSupplementalUsage(
                    result.supplementalUsage, accountID: accountID, ownerKey: scopedMetadata.supplementalAccountKey)
            }
        }
        var state = runtimeProviderState(for: .claude)
        RuntimeProviderRefreshCoordinator.applySuccess(
            state: &state, payload: .claude(result.usage), metadata: scopedMetadata, updatedAt: result.fetchedAt)
        setRuntimeProviderState(state, for: .claude)
        observeResetCredits(for: .claude, credentialRevision: result.credentialRevision)
        popoverViewModel.nextUsageRetryAt = state.nextRefreshAllowedAt
        syncRuntimePresentation()
        if syncHealth { syncUsageHealthSnapshotToUI() }
        NotificationManager.shared.checkClaude(
            result.usage, accountID: scopedMetadata.notificationAccountKey(for: .claude),
            policy: currentClaudeNotificationPolicy)
        if let candidate = scopedMetadata.account, let read = result.readResetCredits {
            let binding = UsageAccountFetchBinding(account: candidate, credentialRevision: result.credentialRevision)
            usageAccountsController.scheduleClaudeCreditRead(
                usage: result.usage, binding: binding, fetchedAt: result.fetchedAt, read: read,
                isLegacyCurrent: { [weak self] in
                    guard let self, !self.usageAccountsController.hasManagedClaudeSelection else { return false }
                    let current = self.runtimeProviderSnapshot(for: .claude)
                    return current.lastSuccessfulMetadata?.account == candidate && current.error == nil
                })
        }
    }

    private func applyClaudeFailure(_ error: APIError, metadata: RuntimeProviderFetchMetadata?, syncHealth: Bool) {
        guard !usageAccountsController.hasManagedClaudeSelection else { return }
        let currentScope = claudeServerRetryScope()
        if let source = metadata?.account?.source, source.role == .web {
            let resolved = ServerRetryScope.claudeWeb(reference: source.reference, organization: source.organizationID)
            if currentScope?.admitsClaudeWebUsage(at: resolved) == true {
                recordServerRetry(error, scope: resolved)
                if RefreshExecutionPolicy.serverRetryAfterSeconds(for: error) != nil {
                    claudePreparedRetryScope = resolved
                }
            }
        } else if claudePreparedRetryScope == currentScope {
            recordServerRetry(error, scope: currentScope?.claudeWebLoginFallback ?? currentScope)
        }
        if error.isDefinitiveAuthFailure { usageAccountsController.forgetDisplayObservation(for: .claude) }
        var state = runtimeProviderState(for: .claude)
        if let previous = state.lastSuccessfulMetadata?.account {
            usageAccountsController.recordClaudeCreditReading(previous, payload: nil, now: Date())
        }
        let resolution = RuntimeProviderRefreshCoordinator.applyFailure(
            state: &state, error: error, metadata: metadata, minimumInterval: AdaptiveRefreshPolicy.minimumInterval)
        setRuntimeProviderState(state, for: .claude)
        popoverViewModel.nextUsageRetryAt = resolution.nextAllowedAt
        if let backoffSeconds = resolution.backoffSeconds {
            Logger.info("임시 오류 백오프 적용: 다음 자동 시도까지 약 \(backoffSeconds)초")
        }
        syncRuntimePresentation()
        if syncHealth { syncUsageHealthSnapshotToUI() }
    }

    var isCodexDisplayAccountAvailable: Bool {
        switch usageAccountsController.codexMenuBarTarget {
        case .defaultLogin: CodexAuthManager.shared.isAuthenticated
        case .account: true
        case .missing: false
        }
    }

    func refreshCodexUsage(force: Bool = false) {
        let target = usageAccountsController.codexMenuBarTarget
        let changed = codexRefreshController.select(target)
        codexRefreshController.refresh(force: force || changed)
    }

    func makeCodexRefreshController() -> CodexRefreshController {
        CodexRefreshController(
            authManager: .shared, apiService: codexAPIService,
            isEnabled: { ServiceSelectionHelper.isEnabled(.codex, settings: .shared) },
            prepare: { [weak self] force in self?.prepareRefresh(for: .codex, force: force) ?? false },
            clearPresentation: { [weak self] in
                guard let self else { return }
                self.usageAccountsController.bindRuntimeAccount(nil, for: .codex)
                self.setRuntimeProviderState(RuntimeProviderState(), for: .codex)
                self.syncRuntimePresentation()
            },
            applySuccess: { [weak self] result in self?.applyCodexUsage(result) },
            applyFailure: { [weak self] error in self?.applyCodexFailure(error) },
            applyDetails: { [weak self] result in self?.applyCodexResetCreditDetails(result) },
            applySelected: { [weak self] usage, account, revision in
                self?.applyCodexUsage(usage, account: account, revision: revision)
            },
            applySelectedFailure: { [weak self] error, account in
                guard let self, usageAccountsController.recordSelectedCodexFailure(error, account: account) else {
                    return
                }
                applyCodexFailure(error, attemptedAccount: account)
            },
            onSelectedAccountChanged: { [weak self] in self?.usageAccountsController.rediscover() },
            restoreServerRetry: { [weak self] scope in self?.restoreServerRetry(for: .codex, scope: scope) },
            recordServerRetry: { [weak self] error, scope in self?.recordServerRetry(error, scope: scope) },
            didFinishPreparation: { [weak self] in self?.scheduleResetFollowUps() }
        )
    }

    private func applyCodexUsage(_ result: CodexUsageSnapshot) {
        applyCodexUsage(
            result.usage, account: CodexUsageAccountProvider.runtimeAccount(for: result),
            revision: try? UsageAccountCredentialRevision.codex(result.credential))
    }

    private func applyCodexUsage(_ usage: CodexUsageResponse, account: UsageAccountCandidate, revision: String?) {
        let accountID = account.identity.organizationID
        let fetchedAt = Date()
        usageAccountsController.bindRuntimeAccount(account, for: .codex)
        usageAccountsController.rememberRuntimeUsage(
            .init(codex: usage), account: account, for: .codex, now: fetchedAt,
            payload: .codex(usage), metadata: .init(sourceLabel: "Codex 로그인", accountID: accountID, account: account),
            credentialRevision: revision)
        var state = runtimeProviderState(for: .codex)
        RuntimeProviderRefreshCoordinator.applySuccess(
            state: &state, payload: .codex(usage),
            metadata: RuntimeProviderFetchMetadata(
                sourceLabel: "Codex 로그인", accountID: accountID, account: account), updatedAt: fetchedAt
        )
        setRuntimeProviderState(state, for: .codex)
        observeResetCredits(for: .codex)
        syncRuntimePresentation()
        NotificationManager.shared.checkCodex(
            usage, accountID: RuntimeProviderFetchMetadata(account: account).notificationAccountKey(for: .codex))
    }

    private func applyCodexResetCreditDetails(_ result: CodexUsageSnapshot) {
        var state = runtimeProviderState(for: .codex)
        guard case .codex(var usage)? = state.lastSuccessfulPayload,
            state.lastSuccessfulMetadata?.account == CodexUsageAccountProvider.runtimeAccount(for: result)
        else { return }
        usage.resetCredits = result.usage.resetCredits
        usage.resetCreditMetadata = result.usage.resetCreditMetadata
        state.lastSuccessfulPayload = .codex(usage)
        if let account = state.lastSuccessfulMetadata?.account, let fetchedAt = state.lastSuccessfulAt {
            usageAccountsController.rememberRuntimeUsage(
                .init(codex: usage), account: account, for: .codex,
                now: fetchedAt, payload: .codex(usage), metadata: state.lastSuccessfulMetadata,
                credentialRevision: try? UsageAccountCredentialRevision.codex(result.credential))
        }
        setRuntimeProviderState(state, for: .codex)
        observeResetCredits(for: .codex)
        syncRuntimePresentation()
    }

    private func applyCodexFailure(_ error: APIError, attemptedAccount: UsageAccountCandidate? = nil) {
        if error.isDefinitiveAuthFailure { usageAccountsController.forgetDisplayObservation(for: .codex) }
        var state = runtimeProviderState(for: .codex)
        _ = RuntimeProviderRefreshCoordinator.applyFailure(
            state: &state, error: error, metadata: attemptedAccount.map { RuntimeProviderFetchMetadata(account: $0) },
            minimumInterval: AdaptiveRefreshPolicy.minimumInterval
        )
        setRuntimeProviderState(state, for: .codex)
        syncRuntimePresentation()
    }

    func cancelAntigravityRefresh() {
        antigravityRefreshGeneration &+= 1
        antigravityRefreshTask?.cancel()
    }

    @discardableResult
    func refreshAntigravityUsage(force: Bool = false) -> Bool {
        guard !isTerminating, AppSettings.shared.isProviderEnabled(.antigravity) else { return false }
        let previous = antigravityRefreshTask
        guard previous == nil || previous?.isCancelled == true else { return false }
        if !force, let lastAttemptAt = currentAntigravityRuntimeSnapshot.lastAttemptAt,
            Date().timeIntervalSince(lastAttemptAt) < AdaptiveRefreshPolicy.minimumInterval
        {
            return false
        }
        antigravityRefreshGeneration &+= 1
        let generation = antigravityRefreshGeneration
        antigravityRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == self.antigravityRefreshGeneration {
                    self.antigravityRefreshTask = nil
                    self.scheduleResetFollowUps()
                }
            }
            await previous?.value
            await antigravityRuntimeBootstrapTask?.value
            let runtime = await antigravityRuntimeTask.value
            guard !Task.isCancelled, !isTerminating, AppSettings.shared.isProviderEnabled(.antigravity) else { return }
            let snapshot = await runtime.runtimeController.refresh(trigger: force ? .manual : .scheduled)
            guard !Task.isCancelled, !isTerminating, AppSettings.shared.isProviderEnabled(.antigravity) else { return }
            if let attemptedAt = snapshot.lastAttemptAt {
                consumeResetFollowUp(for: .antigravity, now: attemptedAt)
            }
            NotificationManager.shared.checkAntigravityThresholds(snapshot: snapshot)
        }
        return true
    }
}
