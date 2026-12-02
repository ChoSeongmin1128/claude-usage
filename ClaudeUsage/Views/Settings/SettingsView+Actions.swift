import Foundation

extension SettingsView {
    @discardableResult
    func syncStoredSessionKeyState() -> Task<Void, Never> {
        // 저장된 세션 키를 입력칸에 채우지 않는다. 화면 공유나 캡처로 계정 로그인이 드러날 수 있다.
        sessionKey = ""
        lastVerifiedSessionKey = nil
        return storedSessionKey.reload()
    }

    func syncClaudeAccountsState() {
        let state = claudeAccountStore.state()
        claudeAccounts = state.accounts
        activeClaudeAccountID = state.activeAccountID
    }

    func testConnection() {
        let normalizedKey = normalizeSessionKey(sessionKey)
        guard !normalizedKey.isEmpty else { return }
        if normalizedKey != sessionKey {
            sessionKey = normalizedKey
        }
        isTesting = true
        testResult = nil

        Task {
            do {
                // ad-hoc 인스턴스로 keychain 저장 없이 일회성 검증만 수행.
                // 영구 저장은 검증 통과 후 saveVerifiedSessionKey() 가 담당한다.
                let service = ClaudeAPIService(sessionKey: normalizedKey)
                await service.updatePreferredOrganizationID(appliedPreferredOrganizationID)
                let _ = try await service.validateCurrentSessionUsage()
                await MainActor.run {
                    lastVerifiedSessionKey = normalizedKey
                    testResult = .success("확인됨")
                    isTesting = false
                    loadUsageHealthSnapshot()
                }
            } catch {
                await MainActor.run {
                    lastVerifiedSessionKey = nil
                    testResult = .failure(error.localizedDescription)
                    isTesting = false
                    loadUsageHealthSnapshot()
                }
            }
        }
    }

    func saveVerifiedSessionKey() {
        guard sessionSaveTask == nil else { return }
        let normalizedKey = normalizeSessionKey(sessionKey)
        if normalizedKey != sessionKey {
            sessionKey = normalizedKey
        }

        guard !normalizedKey.isEmpty,
              normalizedKey == lastVerifiedSessionKey else {
            testResult = .failure("먼저 연결 테스트를 하세요.")
            return
        }

        guard !storedSessionKey.matches(normalizedKey) else {
            testResult = .success("이미 저장된 세션 키입니다.")
            return
        }

        isTesting = true
        sessionSaveTask = Task { @MainActor in
            defer { isTesting = false; sessionSaveTask = nil }
            do {
                if let onSaveClaudeSession {
                    try await onSaveClaudeSession(normalizedKey, appliedPreferredOrganizationID)
                } else {
                    try KeychainManager.shared.save(
                        normalizedKey,
                        preferredOrganizationID: appliedPreferredOrganizationID,
                        displayName: nil, source: .manualInput, sourceDetail: nil)
                }
                syncClaudeAccountsState()
                let reference = ClaudeAccountStore.webSessionAccountID(
                    fingerprint: ClaudeAccountStore.fingerprint(for: normalizedKey))
                if activeClaudeAccountID == reference {
                    storedSessionKey.markSaved(normalizedKey)
                } else {
                    await storedSessionKey.reload().value
                }
                testResult = .success("저장했습니다.")
            } catch {
                testResult = .failure(error.localizedDescription)
            }
        }
    }

    func deleteClaudeWebAccount(_ account: ClaudeAccount) {
        guard account.kind == .webSession else { return }
        guard claudeAccountStore.deleteAccount(id: account.id) else {
            claudeAccountMessage = SettingsNotice("웹 로그인을 지우지 못했습니다. 다시 시도할 수 있습니다.", isWarning: true)
            return
        }
        cancelUsageHealthLoad(clearSnapshot: true)
        profileMetadata = nil
        usageAccounts?.removeResetCreditStateForDeletedWebLogin(account.id)
        syncClaudeAccountsState()
        syncStoredSessionKeyState()
        claudeAccountMessage = SettingsNotice("웹 로그인을 지웠습니다.")
    }

    func activeClaudeAccount() -> ClaudeAccount? {
        guard let activeClaudeAccountID else { return nil }
        return claudeAccounts.first(where: { $0.id == activeClaudeAccountID })
    }

    func activeClaudeWebAccount() -> ClaudeAccount? {
        guard let account = activeClaudeAccount(), account.kind == .webSession else { return nil }
        return account
    }

    func activeClaudePreferredOrganizationID() -> String {
        activeClaudeWebAccount()?.userSelectedPreferredOrganizationID ?? ""
    }

    func normalizeSessionKey(_ raw: String) -> String {
        ClaudeSessionKeyInput.normalize(raw)
    }

    func normalizeOrganizationID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancelUsageHealthLoad(clearSnapshot: Bool = false) {
        usageHealthLoadGeneration &+= 1
        usageHealthLoadTask?.cancel()
        usageHealthLoadTask = nil
        if clearSnapshot {
            usageHealthSnapshot = nil
        }
    }

    func loadUsageHealthSnapshot(refreshOAuthCredentialInventory: Bool = false) {
        cancelUsageHealthLoad()
        let generation = usageHealthLoadGeneration
        let requestedAccountID = claudeAccountStore.state().activeAccountID
        let service = claudeAPIService
        usageHealthLoadTask = Task {
            await service.reloadActiveAccount()
            async let snapshot = service.fetchUsageHealthSnapshot(
                refreshOAuthCredentialInventory: refreshOAuthCredentialInventory
            )
            async let metadata = service.fetchCachedProfileMetadata()
            let resolvedSnapshot = await snapshot
            let resolvedMetadata = await metadata
            let responseAccountID = await service.currentActiveAccountID()
            guard !Task.isCancelled,
                  requestedAccountID == responseAccountID else { return }
            await MainActor.run {
                let currentState = claudeAccountStore.state()
                guard generation == usageHealthLoadGeneration,
                      requestedAccountID == currentState.activeAccountID,
                      let resolvedAccountState = ClaudeAccountSnapshotPresentationPolicy.resolve(
                          snapshotActiveAccountID: resolvedSnapshot.activeAccountID,
                          currentState: currentState
                      ) else { return }
                usageHealthSnapshot = resolvedSnapshot
                profileMetadata = resolvedMetadata
                claudeAccounts = resolvedAccountState.accounts
                activeClaudeAccountID = resolvedAccountState.activeAccountID
                usageHealthLoadTask = nil
            }
        }
    }

    func refreshClaudeUsageFromSettings() {
        onRefreshClaudeUsage?()
    }

    func inspectClaudeOAuthMigration() {
        claudeOAuthMigrationTask?.cancel()
        let coordinator = claudeOAuthMigrationCoordinator
        claudeOAuthMigrationTask = Task {
            let state = await coordinator.inspect()
            guard !Task.isCancelled else { return }
            claudeOAuthMigrationState = state
            claudeOAuthMigrationTask = nil
        }
    }

    func migrateLegacyClaudeOAuthCredential() {
        guard claudeOAuthMigrationState == .available || isClaudeOAuthMigrationFailure else { return }
        claudeOAuthMigrationTask?.cancel()
        claudeOAuthMigrationState = .migrating
        let coordinator = claudeOAuthMigrationCoordinator
        let service = claudeAPIService
        claudeOAuthMigrationTask = Task {
            let state = await coordinator.migrate()
            guard !Task.isCancelled else { return }
            claudeOAuthMigrationState = state
            claudeOAuthMigrationTask = nil
            switch state {
            case .completed, .completedWithLegacyCleanupFailure:
                await service.invalidateClaudeCodeCredentialCache()
                onClaudeOAuthMigrationCompleted?()
            default:
                break
            }
        }
    }

    func deferClaudeOAuthMigration() {
        claudeOAuthMigrationTask?.cancel()
        let coordinator = claudeOAuthMigrationCoordinator
        claudeOAuthMigrationTask = Task {
            claudeOAuthMigrationState = await coordinator.deferForCurrentSession()
            claudeOAuthMigrationTask = nil
        }
    }

    var isClaudeOAuthMigrationFailure: Bool {
        if case .failed = claudeOAuthMigrationState { return true }
        return false
    }

    func resetClaudeAuthDisclosureState() {
        guard !settings.shouldRevealClaudeAdvancedAuth else { return }
        isAdvancedAuthExpanded = false
    }

    func resetToDefaults() {
        settings.resetToDefaults()
        claudeAccountMessage = nil
        checkCodexAuth()
    }
}
