import AppKit
import SwiftUI

extension AppDelegate {
    // MARK: - Claude Flow

    var hasReadyClaudeCredential: Bool {
        SetupCompletionPolicy.hasReadyCredential(
            sessionCredentialAvailable: KeychainManager.shared.hasSessionKey || claudeCredentialAvailability.sessionCredentialAvailable,
            oauthCredentialAvailable: claudeCredentialAvailability.oauthCredentialAvailable
        )
    }

    var hasSuccessfulClaudeFetch: Bool {
        lastUpdated != nil
    }

    var claudeSetupProgress: SetupCompletionPolicy.SetupProgress {
        SetupCompletionPolicy.resolveProgress(
            hasReadyCredential: hasReadyClaudeCredential,
            hasSuccessfulFetch: hasSuccessfulClaudeFetch,
            preferredOrganizationID: activeClaudePreferredOrganizationID,
            cachedMetadata: currentClaudeProfileMetadata
        )
    }

    private var activeClaudePreferredOrganizationID: String {
        ClaudeAccountStore.shared.activeWebAccount()?.userSelectedPreferredOrganizationID ?? ""
    }

    private func userSelectedPreferredOrganizationID(forSessionKey sessionKey: String) -> String {
        let accountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: sessionKey)
        )
        return ClaudeAccountStore.shared.accounts()
            .first(where: { $0.id == accountID })?
            .userSelectedPreferredOrganizationID ?? ""
    }

    func applyClaudeSetupLandingTabsIfNeeded() {
        guard claudeSetupProgress.stage != .complete else { return }

        AppSettings.shared.settingsLastTab = SettingsProviderPanel.accounts.rawValue
    }

    func clearClaudePresentationState(markSetupIncomplete: Bool) {
        _ = markSetupIncomplete
        withRuntimeState {
            $0.clearClaudePresentationState()
        }
        popoverViewModel.nextUsageRetryAt = nil
    }

    // MARK: - Settings Window

    func makeSettingsView(
        antigravityRuntimeController:
            AntigravityRuntimeController,
        initialPanel: SettingsProviderPanel? = nil,
        initialSection: SettingsSection? = nil
    ) -> SettingsView {
        SettingsView(
            claudeAPIService: apiService,
            antigravitySettings: AntigravitySettingsViewModel(
                runtimeController: antigravityRuntimeController,
                requestRefresh: { [weak self] in
                    guard let self, !Task.isCancelled, !self.isTerminating,
                        AppSettings.shared.isProviderEnabled(.antigravity)
                    else { return nil }
                    self.refreshAntigravityUsage(force: true)
                    await self.antigravityRefreshTask?.value
                    guard !Task.isCancelled, AppSettings.shared.isProviderEnabled(.antigravity) else { return nil }
                    return await antigravityRuntimeController.snapshot()
                }),
            onOpenLogin: { [weak self] in
                if AppSettings.shared.settingsLastTab != SettingsProviderPanel.welcome.rawValue {
                    self?.settingsWindowCoordinator.close()
                }
                self?.showLoginWindow(clearCookies: true, startEmbeddedWebOnOpen: true)
            },
            onReconnectClaudeCode: { [weak self] in
                if AppSettings.shared.settingsLastTab != SettingsProviderPanel.welcome.rawValue {
                    self?.settingsWindowCoordinator.close()
                }
                self?.showLoginWindow(startCLIActivationOnOpen: true)
            },
            onImportClaudeFromChrome: { [weak self] in
                if AppSettings.shared.settingsLastTab != SettingsProviderPanel.welcome.rawValue {
                    self?.settingsWindowCoordinator.close()
                }
                self?.showLoginWindow(startChromeImportOnOpen: true)
            },
            onRefreshClaudeUsage: { [weak self] in
                guard let self else { return }
                self.retryClaudeUsageFromUser()
            },
            onSaveClaudeSession: { [weak self] key, organization in
                guard let self else { throw CancellationError() }
                // 계정 선택이 바뀌어 낡은 요청은 버린다. 그대로 쓰면 복구가 취소로 끝나 키를 저장하지 못한다.
                if let pending = self.pendingClaudeWebRecovery, !Self.isCurrentWebRecovery(pending) {
                    self.pendingClaudeWebRecovery = nil
                }
                let shouldRecover = self.claudeManualSessionIntent.shouldRecover(
                    hasPendingRequest: self.pendingClaudeWebRecovery != nil,
                    authenticationFailed: self.hasWebAuthenticationFailure)
                if shouldRecover, let request = self.pendingClaudeWebRecovery ?? self.webRecoveryRequest() {
                    try await self.claudeWebRecovery.recover(
                        request, sessionKey: key, origin: .init(source: .manualInput))
                    self.pendingClaudeWebRecovery = nil
                } else if self.claudeManualSessionIntent == .addAccount {
                    try await self.addWebLogin(
                        key, displayName: nil, source: .manualInput, sourceDetail: nil,
                        browserSource: nil)
                } else {
                    let initial = ClaudeAccountStore.shared.activeAccount()
                    try await ClaudeSettingsApplyCoordinator.activateSessionKey(
                        key, apiService: self.apiService,
                        preferredOrganizationID: organization ?? "", source: .manualInput,
                        isCurrentActivation: {
                            let current = ClaudeAccountStore.shared.activeAccount()
                            return current?.id == initial?.id
                                && current?.userSelectedPreferredOrganizationID
                                    == initial?.userSelectedPreferredOrganizationID
                        })
                }
                self.claudeManualSessionIntent = .recoverExisting
            },
            onBeginAddingClaudeSession: { [weak self] in
                self?.pendingClaudeWebRecovery = nil
                self?.claudeManualSessionIntent = .addAccount
            },
            onClaudeOAuthMigrationCompleted: { [weak self] in
                self?.handleClaudeCredentialContextChanged(refreshOAuthCredentialInventory: true)
            },
            onCodexLogout: { [weak self] in
                guard let self else { return }
                CodexAuthManager.shared.clearCache()
                self.usageAccountsController.rediscover()
                guard self.usageAccountsController.codexMenuBarTarget == .defaultLogin else { return }
                self.codexRefreshController.cancel()
                self.usageAccountsController.bindRuntimeAccount(nil, for: .codex)
                self.setRuntimeProviderState(RuntimeProviderState(), for: .codex)
                self.updateMenuBar()
                self.updatePopoverViewModel()
            },
            claudeLastUsage: { [weak self] in
                self?.runtimeProviderSnapshot(for: .claude).claudeUsage
            },
            claudeLastOverage: { [weak self] in
                self?.runtimeProviderSnapshot(for: .claude).claudeOverage
            },
            claudeResetCredits: { [weak self] in
                guard let self else { return .unknown }
                return usageAccountsController.selectedClaudeResetCredits(for: runtimeProviderSnapshot(for: .claude))
                    .presentation
            },
            codexLastUsage: { [weak self] in
                self?.currentCodexUsage
            },
            accountComparison: { [weak self] service in
                guard let self, self.usageAccountsController.isMultiAccount(service),
                    let provider = self.usageAccountsController.provider(for: service)
                else { return nil }
                return self.usageAccountsController.comparisonPresentation(
                    provider: provider, runtime: self.runtimeProviderSnapshot(for: service),
                    basis: AppSettings.shared.usageValueBasis(for: service))
            },
            codexLastError: { [weak self] in
                self?.runtimeProviderState(for: .codex).error
            },
            initialPanel: initialPanel,
            initialSection: initialSection,
            welcomeStatuses: { [weak self] in
                guard let self else { return [:] }
                return Dictionary(
                    uniqueKeysWithValues: AppProviderKind.allCases.compactMap { provider in
                        guard let service = provider.runtimeService else { return nil }
                        return (
                            provider,
                            WelcomeServiceStatus.resolve(
                                snapshot: self.runtimeProviderSnapshot(for: service),
                                antigravity: self.currentAntigravityRuntimeSnapshot)
                        )
                    })
            },
            onVerifyService: { [weak self] service in self?.refresh(service: service, force: true) },
            onShowWhatsNew: { [weak self] in self?.presentLatestWhatsNew() },
            onImportClaudeFromBrowser: { [weak self] family in
                self?.showLoginWindow(startChromeImportOnOpen: true, importFamily: family)
            },
            onAddClaudeWebLogin: { [weak self] method in
                switch method {
                case .claudeCodeLogin:
                    self?.usageAccountsController.beginManagedClaudeLogin()
                case .browserLogin(let family, let email):
                    self?.showLoginWindow(
                        startChromeImportOnOpen: true, importFamily: family, addingWebLogin: true,
                        expectedAccountEmail: email)
                case .browserImport:
                    self?.showLoginWindow(startChromeImportOnOpen: true, addingWebLogin: true)
                case .inAppLogin:
                    self?.showLoginWindow(startEmbeddedWebOnOpen: true, addingWebLogin: true)
                case .folder, .deviceLogin, .sessionKey: break
                }
            },
            onOpenEmbeddedLogin: { [weak self] in self?.showLoginWindow(startEmbeddedWebOnOpen: true) },
            usageAccounts: usageAccountsController,
            resetCreditsAreNew: { [weak self] service in
                self?.currentResetCreditReceipt(for: service) != nil
            }
        )
    }

    func showSettingsWindow(destination: SettingsDestination) {
        showSettingsWindow(settingsPanelRawValue: destination.panel.rawValue, section: destination.section)
    }

    func showSettingsWindow(settingsPanelRawValue: String? = nil, section: SettingsSection? = nil) {
        if popover?.isShown == true, !isPopoverPinned { closePopover() }
        let settings = AppSettings.shared
        if settingsPanelRawValue == nil && settings.welcomeState == .pending {
            settings.settingsLastTab = SettingsProviderPanel.welcome.rawValue
        } else if settingsPanelRawValue == nil {
            applyClaudeSetupLandingTabsIfNeeded()
        } else if let settingsPanelRawValue,
            let resolved = SettingsProviderPanel.resolve(
                storedValue: settingsPanelRawValue, fallbackProvider: settings.activeProviderKind ?? .claude)
        {
            settings.settingsLastTab = resolved.panel.rawValue
        }
        pendingSettingsSection = section
        if settingsWindowCoordinator.focusIfVisible() {
            deliverPendingSettingsDestination()
            return
        }
        guard settingsWindowPresentationTask == nil else { return }
        settingsWindowPresentationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let runtime = await antigravityRuntimeTask.value
            guard !Task.isCancelled else {
                settingsWindowPresentationTask = nil
                pendingSettingsSection = nil
                return
            }
            defer { settingsWindowPresentationTask = nil }
            if settingsWindowCoordinator.focusIfVisible() {
                deliverPendingSettingsDestination()
                return
            }
            let initialPanel = SettingsProviderPanel.resolve(
                storedValue: settings.settingsLastTab,
                fallbackProvider: settings.activeProviderKind ?? .claude)?.panel
            let settingsView = makeSettingsView(
                antigravityRuntimeController: runtime.runtimeController,
                initialPanel: initialPanel, initialSection: pendingSettingsSection)
            pendingSettingsSection = nil
            settingsWindowCoordinator.present(rootView: settingsView)
        }
    }

    private func deliverPendingSettingsDestination() {
        guard
            let resolved = SettingsProviderPanel.resolve(
                storedValue: AppSettings.shared.settingsLastTab,
                fallbackProvider: AppSettings.shared.activeProviderKind ?? .claude)
        else { return }
        NotificationCenter.default.post(
            name: .settingsDestinationRequested,
            object: SettingsDestination(panel: resolved.panel, section: pendingSettingsSection))
        pendingSettingsSection = nil
    }

    /// 처음 설정과 같은 순서: Claude Code 로그인, 브라우저 로그인 가져오기, 없으면 로그인 방법 선택.
    func reconnectClaude() {
        if let account = usageAccountsController.managedClaudeSelection {
            usageAccountsController.requestReconnect(service: .claude, accountID: account.id)
            return
        }
        if ClaudeAccountStore.shared.activeWebAccount() != nil {
            retryClaudeUsageFromUser(reconnect: true)
            return
        }
        Task { @MainActor [weak self] in
            let (claudeCode, finding) = await Task.detached(priority: .userInitiated) {
                (await ClaudeCodeLoginDetector.hasLogin(), ClaudeBrowserLoginDetector.findLogin())
            }.value
            guard let self else { return }
            let activeKind = ClaudeAccountStore.shared.state().activeAccount?.kind
            if claudeCode, activeKind != .webSession {
                self.showLoginWindow(startCLIActivationOnOpen: true)
            } else if let finding, finding.presence != .absent {
                self.showLoginWindow(startChromeImportOnOpen: true, importFamily: finding.family)
            } else {
                self.showLoginWindow()
            }
        }
    }

    // MARK: - Login Window

    private func addWebLogin(
        _ key: String, displayName: String?, source: ClaudeAccountSource?, sourceDetail: String?,
        browserSource: ClaudeBrowserSource?, expectedAccountEmail: String? = nil
    ) async throws {
        let store = ClaudeAccountStore.shared
        let reference = ClaudeAccountStore.webSessionAccountID(fingerprint: ClaudeAccountStore.fingerprint(for: key))
        let preferred = userSelectedPreferredOrganizationID(forSessionKey: key)
        let validator = ClaudeAPIService(sessionKey: key, validationOwnerStore: .shared)
        await validator.updatePreferredOrganizationID(preferred)
        let validated = try await validator.validateWebSession(expectedEmail: expectedAccountEmail)
        let observedAt = Date()
        try Task.checkCancellation()
        let identity = validated.identity
        let exists = store.accounts().contains { $0.id == reference }
        let otherRows = usageAccountsController.orderedAccounts(for: .claude)
        if let expectedAccountEmail {
            let alreadyConnected =
                exists
                || otherRows.contains {
                    $0.identity.mergeKey == identity.mergeKey && $0.source(.web) != nil
                }
            if alreadyConnected { throw ClaudeAccountAdditionIssue.alreadyConnected(email: expectedAccountEmail) }
        }
        let alert = NSAlert()
        alert.messageText = exists ? "이미 연결된 Claude 로그인입니다" : "이 Claude 계정을 연결할까요?"
        alert.informativeText = [identity.email, identity.organizationName ?? identity.organizationID]
            .compactMap { $0 }.joined(separator: " / ")
        alert.addButton(withTitle: exists ? "확인" : "연결")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        try Task.checkCancellation()
        try store.addVerifiedWebLogin(
            sessionKey: key, identity: identity,
            origin: .init(
                source: source, sourceDetail: sourceDetail, browserSource: browserSource, displayName: displayName),
            showTogether: otherRows.contains { $0.identity.mergeKey != identity.mergeKey }
                || store.accounts().contains { $0.id != reference && otherRows.isEmpty })
        await usageAccountsController.adoptValidatedClaudeWebUsage(
            reference: reference, validation: validated, sessionKey: key, observedAt: observedAt)
        usageAccountsController.refreshIfNeeded()
    }

    func showLoginWindow(
        clearCookies: Bool = false,
        startChromeImportOnOpen: Bool = false,
        startCLIActivationOnOpen: Bool = false,
        startEmbeddedWebOnOpen: Bool = false,
        importFamily: ClaudeBrowserFamily? = nil,
        addingWebLogin: Bool = false,
        expectedAccountEmail: String? = nil,
        replacingWebConnection: ClaudeWebSessionRecoveryCoordinator.Request? = nil
    ) {
        pendingClaudeWebRecovery = replacingWebConnection
        claudeManualSessionIntent = replacingWebConnection == nil ? .addAccount : .recoverExisting
        if loginWindowCoordinator.focusIfVisible() {
            if clearCookies || startChromeImportOnOpen || startCLIActivationOnOpen || startEmbeddedWebOnOpen {
                loginWindowCoordinator.close()
            } else {
                return
            }
        }

        let presentLoginWindow = { [weak self] in
            guard let self else { return }

            if self.loginWindowCoordinator.focusIfVisible() {
                return
            }

            let loginView = LoginWindowView(
                clearOnOpen: clearCookies,
                startChromeImportOnOpen: startChromeImportOnOpen,
                startCLIActivationOnOpen: startCLIActivationOnOpen,
                startEmbeddedWebOnOpen: startEmbeddedWebOnOpen,
                importFamily: importFamily,
                expectedAccountEmail: expectedAccountEmail,
                onSessionKeyFound: { [weak self] key, displayName, source, sourceDetail, browserSource in
                    guard let self else { return }

                    await MainActor.run {
                        guard !addingWebLogin else { return }
                        self.currentError = nil
                        self.hasAuthError = false
                        if ServiceSelectionHelper.isEnabled(.claude, settings: AppSettings.shared) {
                            self.isLoading = true
                            self.loadingStartedAt = Date()
                        }
                        self.updateMenuBar()
                        self.updatePopoverViewModel()
                    }

                    do {
                        if let request = replacingWebConnection {
                            try await self.claudeWebRecovery.recover(
                                request, sessionKey: key,
                                origin: .init(
                                    source: source, sourceDetail: sourceDetail, browserSource: browserSource,
                                    displayName: displayName))
                            await MainActor.run {
                                if self.pendingClaudeWebRecovery == request { self.pendingClaudeWebRecovery = nil }
                            }
                            return
                        }
                        if addingWebLogin {
                            try await self.addWebLogin(
                                key, displayName: displayName, source: source, sourceDetail: sourceDetail,
                                browserSource: browserSource, expectedAccountEmail: expectedAccountEmail)
                            return
                        }
                        let initial = ClaudeAccountStore.shared.activeAccount()
                        try await ClaudeSettingsApplyCoordinator.activateSessionKey(
                            key,
                            apiService: self.apiService,
                            // Chrome의 다른 프로필을 연결할 때 현재 활성 계정의
                            // organization preference를 잘못 이식하지 않는다.
                            preferredOrganizationID: self.userSelectedPreferredOrganizationID(
                                forSessionKey: key
                            ),
                            displayName: displayName,
                            source: source,
                            sourceDetail: sourceDetail,
                            browserSource: browserSource,
                            isCurrentActivation: {
                                let current = ClaudeAccountStore.shared.activeAccount()
                                return current?.id == initial?.id
                                    && current?.userSelectedPreferredOrganizationID
                                        == initial?.userSelectedPreferredOrganizationID
                            }
                        )
                        // 저장 완료 알림이 AppRuntimeObservationCoordinator의 단일
                        // credential transaction을 시작한다. 여기서는 health/usage를
                        // 직접 다시 요청하지 않는다.
                        Logger.info("로그인 저장 완료, credential refresh transaction 요청")
                    } catch {
                        await MainActor.run {
                            guard !addingWebLogin else { return }
                            self.isLoading = false
                            self.loadingStartedAt = nil
                            self.updateMenuBar()
                            self.updatePopoverViewModel()
                        }
                        throw error
                    }
                },
                onActivateCLI: { [weak self] in
                    guard let self else {
                        throw APIError.unknownError("앱 상태가 유효하지 않습니다")
                    }
                    return try await self.activateClaudeCodeCLI()
                },
                onLoadCLIPreview: { [weak self] in
                    guard let self else { return nil }
                    return await self.loadClaudeCodeCLIPreview()
                },
                onOpenAdvancedSettings: { [weak self] in
                    AppSettings.shared.settingsLastTab = SettingsProviderPanel.accounts.rawValue
                    AppSettings.shared.shouldRevealClaudeAdvancedAuth = true
                    self?.loginWindowCoordinator.close()
                    self?.showSettingsWindow(destination: SettingsDestination(panel: .claude, section: .connection))
                },
                onCancel: { [weak self] in
                    self?.claudeWebRecovery.cancel()
                    self?.loginWindowCoordinator.close()
                }
            )
            self.loginWindowCoordinator.present(rootView: loginView)
        }

        // 로그인 창은 창마다 임시 세션을 써서 앱 쪽에서 지울 웹 데이터가 없다.
        presentLoginWindow()
    }

    // MARK: - LoginWindow CLI Bridge

    /// 로그인 윈도우 Step 1 의 "Claude Code 로그인 사용" 카드 미리보기.
    /// 저장된 credential inventory와 메타데이터만 사용하며 외부 Keychain은 조회하지 않는다.
    /// inventory가 없어도 카드는 활성 상태로 남아 명시적 연결 액션에서 확인한다.
    @MainActor
    func loadClaudeCodeCLIPreview() async -> LoginWindowView.CLIPreview? {
        guard await apiService.hasStoredClaudeCodeCredentialInventory() else { return nil }
        let metadata = await apiService.fetchCachedClaudeCodeProfileMetadata()
        // 이전에 CLI 활성화 경험이 있으면 store 의 identity 에 email/조직 이름이 있을 수 있다.
        let existing = ClaudeAccountStore.shared.accounts()
            .first(where: { $0.id == ClaudeAccountStore.claudeCodeExternalAccountID })
        return LoginWindowView.CLIPreview(
            email: existing?.identity.email,
            organizationName: existing?.identity.organizationName,
            planLabel: metadata?.subscriptionType ?? metadata?.rateLimitTier
        )
    }

    /// 로그인 윈도우의 "Claude Code 로그인 사용" 카드 활성화 액션.
    /// 1) CLI external account 를 active 로 강제 전환 (이미 있으면 setActiveAccountID 만)
    /// 2) 공용 credential transaction 의 사용량 fetch 로 검증
    /// 3) 성공 요약을 wizard 에 반환 (이메일/조직/플랜 표시)
    @MainActor
    func activateClaudeCodeCLI() async throws -> LoginWindowView.ActivationSummary {
        try Task.checkCancellation()
        let store = ClaudeAccountStore.shared
        guard store.canUseAccountID(ClaudeAccountStore.claudeCodeExternalAccountID) else {
            throw APIError.unknownError("저장된 Claude Code 계정 자료를 확인할 수 없어 연결하지 않았습니다")
        }
        // 사용자가 이 카드를 누른 시점에만 CLI Keychain 항목의 대화형 읽기를
        // 허용한다. 성공한 payload는 앱 vault로 복사되므로 이후 전환은 무프롬프트다.
        try await apiService.importClaudeCodeCredentialForActivation()
        try Task.checkCancellation()
        guard !isTerminating else { throw CancellationError() }

        guard store.canUseAccountID(ClaudeAccountStore.claudeCodeExternalAccountID) else {
            throw APIError.unknownError("Claude Code 계정 자료가 변경되어 연결하지 않았습니다")
        }
        let previousActiveAccountID = store.state().activeAccountID
        // 1. CLI external account 등록을 보장하고 active 로 설정.
        //    OAuth credential 자체는 fetchUsage 가 첫 호출에서 자체적으로 검사하므로 여기서는
        //    "최소 1개의 CLI 계정이 store 에 존재" 만 보장한다.
        _ = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(),
            validationState: .detected,
            setActiveIfMissing: false
        )
        try Task.checkCancellation()
        guard !isTerminating else { throw CancellationError() }
        store.setActiveAccountID(ClaudeAccountStore.claudeCodeExternalAccountID)
        guard store.state().activeAccountID == ClaudeAccountStore.claudeCodeExternalAccountID else {
            throw APIError.unknownError("Claude Code 계정 선택을 저장하지 못했습니다")
        }

        // 2. account 변경 알림도 같은 request 에 합류한다. provider 가 꺼져 있어도
        // 연결 액션 자체는 실제 사용량 1회로 검증한다.
        let transaction = handleClaudeCredentialContextChanged(
            refreshOAuthCredentialInventory: true,
            requireUsageValidation: true
        )
        await transaction.value
        try Task.checkCancellation()
        guard !isTerminating else { throw CancellationError() }

        let snapshot = runtimeProviderSnapshot(for: .claude)
        let expectedAccountID = ClaudeAccountStore.claudeCodeExternalAccountID
        guard snapshot.lastSuccessfulMetadata?.accountID == expectedAccountID,
              let usage = currentUsage else {
            // 확인하지 못했으면 쓰던 계정으로 되돌려 메뉴바가 확인되지 않은 계정을 따라가지 않게 한다.
            if let previousActiveAccountID, previousActiveAccountID != expectedAccountID {
                store.setActiveAccountID(previousActiveAccountID)
            }
            throw snapshot.error ?? APIError.unknownError("Claude Code 사용량을 확인하지 못했습니다")
        }
        Logger.info("Claude Code CLI 활성화 성공 (\(usage.usageSummaryText))")

        // 3. 사용자에게 보여줄 요약 라인 구성. OAuth 사용량 성공 뒤 시작된
        // profile 동기화가 아직 끝나지 않았으면 안전하게 제목만 표시한다.
        let activeAccount = ClaudeAccountStore.shared.activeAccount()
        let metadata = await apiService.fetchCachedClaudeCodeProfileMetadata()
        try Task.checkCancellation()
        let email = activeAccount?.identity.email
        let organizationName = activeAccount?.identity.organizationName
        let plan = metadata?.subscriptionType ?? metadata?.rateLimitTier
        let detailParts = [email, organizationName, plan].compactMap { $0?.isEmpty == false ? $0 : nil }
        return LoginWindowView.ActivationSummary(
            title: "Claude Code 로그인을 연결했습니다",
            detail: detailParts.isEmpty ? nil : detailParts.joined(separator: " · "),
            methodLabel: "Claude Code CLI"
        )
    }
}
