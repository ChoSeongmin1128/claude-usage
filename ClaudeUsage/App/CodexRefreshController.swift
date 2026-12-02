import Foundation

nonisolated enum CodexMenuBarTarget: Equatable {
    case defaultLogin
    case account(UsageAccountCandidate)
    case missing(String)
}

/// Owns the UI transaction separately from the shared network request. A login
/// change invalidates both stale successes and failures before presentation.
@MainActor
final class CodexRefreshController {
    private let authManager: CodexAuthManager
    private let apiService: CodexAPIService
    private let isEnabled: () -> Bool
    private let prepare: (Bool) -> Bool
    private let restoreServerRetry: (ServerRetryScope?) -> Void
    private let recordServerRetry: (APIError, ServerRetryScope?) -> Void
    private let didFinishPreparation: () -> Void
    var isPreparing: Bool { preparationID != nil }
    private let clearPresentation: () -> Void
    private let applySuccess: (CodexUsageSnapshot) -> Void
    private let applyFailure: (APIError) -> Void
    private let applyDetails: (CodexUsageSnapshot) -> Void
    private var target = CodexMenuBarTarget.defaultLogin
    private(set) var selectionGeneration = 0
    private let readSelected: @Sendable (UsageAccountCandidate) async throws -> CodexHomeAccount.OwnedUsage
    private let applySelected: (CodexUsageResponse, UsageAccountCandidate, String) -> Void
    private let applySelectedFailure: (APIError, UsageAccountCandidate) -> Void
    private let onSelectedAccountChanged: () -> Void
    private var selectedReads: [UUID: Task<Void, Never>] = [:]
    private var preparation: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var preparationID: UUID?
    private var requestID: UUID?
    private var credentialGeneration: UUID?
    private var credentialOwner: String?
    private var credentialRetryScope: ServerRetryScope?

    init(
        authManager: CodexAuthManager, apiService: CodexAPIService,
        isEnabled: @escaping () -> Bool, prepare: @escaping (Bool) -> Bool,
        clearPresentation: @escaping () -> Void,
        applySuccess: @escaping (CodexUsageSnapshot) -> Void,
        applyFailure: @escaping (APIError) -> Void,
        applyDetails: @escaping (CodexUsageSnapshot) -> Void,
        readSelected: @escaping @Sendable (UsageAccountCandidate) async throws -> CodexHomeAccount.OwnedUsage = {
            candidate in
            try await CodexHomeAccount.fetchOwnedUsage(
                home: URL(fileURLWithPath: candidate.source.reference), expectedIdentity: candidate.identity)
        },
        applySelected: @escaping (CodexUsageResponse, UsageAccountCandidate, String) -> Void = { _, _, _ in },
        applySelectedFailure: ((APIError, UsageAccountCandidate) -> Void)? = nil,
        onSelectedAccountChanged: @escaping () -> Void = {},
        restoreServerRetry: @escaping (ServerRetryScope?) -> Void = { _ in },
        recordServerRetry: @escaping (APIError, ServerRetryScope?) -> Void = { _, _ in },
        didFinishPreparation: @escaping () -> Void = {}
    ) {
        self.authManager = authManager
        self.apiService = apiService
        self.isEnabled = isEnabled
        self.prepare = prepare
        self.clearPresentation = clearPresentation
        self.applySuccess = applySuccess
        self.applyFailure = applyFailure
        self.applyDetails = applyDetails
        self.readSelected = readSelected
        self.applySelected = applySelected
        self.applySelectedFailure = applySelectedFailure ?? { error, _ in applyFailure(error) }
        self.onSelectedAccountChanged = onSelectedAccountChanged
        self.restoreServerRetry = restoreServerRetry
        self.recordServerRetry = recordServerRetry
        self.didFinishPreparation = didFinishPreparation
    }

    /// Invalidate both channels before exposing any status or quota for a different owner.
    @discardableResult
    func select(_ next: CodexMenuBarTarget) -> Bool {
        guard next != target else { return false }
        cancel()
        target = next
        selectionGeneration &+= 1
        clearPresentation()
        return true
    }

    /// Native credential inspection still clears the preview if the default login moved to another owner.
    func retainDefaultPreview(owner: UsageAccountIdentity?) {
        guard target == .defaultLogin, let workspace = owner?.organizationID, let email = owner?.email else { return }
        credentialOwner = workspace + "|" + email.lowercased()
    }

    func refresh(force: Bool, budget: CodexRequestBudget = CodexRequestBudget(), mayRetryCredentialChange: Bool = true)
    {
        guard isEnabled() else { return }
        switch target {
        case .missing:
            applyFailure(.codexReauthRequired(reason: "selected_account_unavailable"))
            // The selected folder may have been restored since discovery.
            onSelectedAccountChanged()
            return
        case .account(let candidate):
            refreshSelected(candidate, force: force)
            return
        case .defaultLogin: break
        }
        preparation?.cancel()
        let id = UUID()
        preparationID = id
        preparation = Task { [weak self] in
            guard let self else { return }
            defer {
                if preparationID == id {
                    preparationID = nil
                    preparation = nil
                    didFinishPreparation()
                }
            }
            do {
                let credential = try await authManager.loadSnapshot()
                try budget.check()
                guard preparationID == id, isEnabled() else { return }
                let scope = ServerRetryScope.codex(credential: credential)
                let changed = credentialGeneration != credential.generation || credentialRetryScope != scope
                if changed {
                    request?.cancel()
                    requestID = nil
                    let owner = Self.loginOwner(credential)
                    let sameLogin = owner != nil && owner == credentialOwner
                        && (credentialRetryScope == nil || credentialRetryScope == scope)
                    credentialGeneration = credential.generation
                    credentialOwner = owner
                    credentialRetryScope = scope
                    // 같은 로그인의 토큰 회전은 표시를 유지한다. 로그인을 확인하지 못하면 바뀐 것으로 본다.
                    if !sameLogin { clearPresentation() }
                }
                restoreServerRetry(scope)
                guard prepare(force || changed) else { return }
                start(credential, budget: budget, mayRetryCredentialChange: mayRetryCredentialChange, force: force)
            } catch is CancellationError {
                return
            } catch {
                guard preparationID == id, isEnabled() else { return }
                request?.cancel()
                requestID = nil
                credentialGeneration = nil
                credentialOwner = nil
                credentialRetryScope = nil
                clearPresentation()
                applyFailure((error as? APIError) ?? .codexReauthRequired(reason: "credential_unavailable"))
            }
        }
    }

    private func refreshSelected(_ candidate: UsageAccountCandidate, force: Bool) {
        guard requestID == nil else { return }
        restoreServerRetry(.codex(account: candidate))
        guard prepare(force) else { return }
        let id = UUID()
        requestID = id
        request = Task { [weak self] in
            guard let self else { return }
            defer {
                selectedReads[id] = nil
                if requestID == id { requestID = nil; request = nil }
            }
            do {
                try Task.checkCancellation()
                let result = try await readSelected(candidate)
                guard requestID == id, isEnabled(), !Task.isCancelled else { return }
                guard let key = candidate.identity.mergeKey, result.identity.mergeKey == key,
                    result.usage.accountID.map({ $0 == result.identity.organizationID }) != false
                else { throw UsageAccountFetchError.accountChanged }
                applySelected(
                    result.usage, .init(source: candidate.source, identity: result.identity), result.credentialRevision)
            } catch {
                guard requestID == id, isEnabled(), !Task.isCancelled else { return }
                if error as? UsageAccountFetchError == .accountChanged || error is CodexCredentialError {
                    clearPresentation()
                    applySelectedFailure(.codexReauthRequired(reason: "selected_account_unavailable"), candidate)
                    onSelectedAccountChanged()
                } else if error as? UsageAccountFetchError == .loginExpired {
                    applySelectedFailure(.codexReauthRequired(reason: "selected_account_expired"), candidate)
                } else if case .rateLimited(let retryAfter)? = error as? UsageAccountFetchError {
                    applySelectedFailure(.rateLimited(retryAfter: retryAfter), candidate)
                } else if let apiError = error as? APIError,
                    RefreshExecutionPolicy.serverRetryAfterSeconds(for: apiError) != nil
                {
                    applySelectedFailure(apiError, candidate)
                } else {
                    applySelectedFailure(.codexTokenRefreshTemporary(reason: "owner_refresh_failed"), candidate)
                }
            }
        }
        selectedReads[id] = request
    }

    private func start(
        _ credential: CodexCredentialSnapshot, budget: CodexRequestBudget, mayRetryCredentialChange: Bool, force: Bool
    ) {
        request?.cancel()
        let id = UUID()
        requestID = id
        request = Task { [weak self] in
            guard let self else { return }
            defer {
                if requestID == id { requestID = nil; request = nil }
            }
            do {
                let result = try await CodexRuntimeRefresher.refresh(
                    apiService: apiService, credential: credential, budget: budget
                )
                try await authManager.validate(result.credential)
                try Task.checkCancellation()
                guard requestID == id, isEnabled() else { return }
                credentialGeneration = result.credential.generation
                credentialOwner = Self.loginOwner(result.credential)
                credentialRetryScope = ServerRetryScope.codex(credential: result.credential)
                applySuccess(result)
                let detailed = try await apiService.fetchResetCreditDetails(for: result, force: force)
                try await authManager.validate(detailed.credential)
                try Task.checkCancellation()
                guard requestID == id, isEnabled() else { return }
                applyDetails(detailed)
            } catch is CancellationError {
                return
            } catch let failure as CodexUsageFailure {
                guard requestID == id, isEnabled() else { return }
                let current = try? await authManager.loadSnapshot()
                guard requestID == id, !Task.isCancelled, isEnabled() else { return }
                if let scope = failure.serverRetryScope {
                    recordServerRetry(failure.error, scope)
                }
                let currentScope = current.flatMap { ServerRetryScope.codex(credential: $0) }
                let keepsServerRetry = failure.serverRetryScope.map { $0 == currentScope } ?? false
                if let current, current.generation == failure.generation || keepsServerRetry {
                    credentialGeneration = current.generation
                    credentialOwner = Self.loginOwner(current)
                    credentialRetryScope = currentScope
                    if failure.serverRetryScope == nil { recordServerRetry(failure.error, currentScope) }
                    applyFailure(failure.error)
                } else {
                    retryChangedCredential(budget: budget, allowed: mayRetryCredentialChange)
                }
            } catch {
                guard requestID == id, !Task.isCancelled, isEnabled() else { return }
                retryChangedCredential(budget: budget, allowed: mayRetryCredentialChange)
            }
        }
    }

    private func retryChangedCredential(budget: CodexRequestBudget, allowed: Bool) {
        credentialGeneration = nil
        if allowed, budget.remaining > 0 {
            refresh(force: true, budget: budget, mayRetryCredentialChange: false)
        } else {
            clearPresentation()
            applyFailure(.codexTokenRefreshTemporary(reason: "credential_changed"))
        }
    }

    func cancel() {
        preparationID = nil
        requestID = nil
        preparation?.cancel()
        request?.cancel()
        preparation = nil
        request = nil
        credentialGeneration = nil
        credentialOwner = nil
        credentialRetryScope = nil
    }

    func shutdown() async {
        cancel()
        let settling = Array(selectedReads.values)
        for task in settling { await task.value }
        await apiService.shutdown()
    }

    /// 워크스페이스와 사용자 이메일을 모두 확인할 때만 로그인을 특정한다.
    private nonisolated static func loginOwner(_ credential: CodexCredentialSnapshot) -> String? {
        guard let account = credential.token.accountID, !account.isEmpty,
            let email = credential.token.idToken.flatMap(JWTClaims.decode)?["email"] as? String, !email.isEmpty
        else { return nil }
        return account + "|" + email.lowercased()
    }
}
