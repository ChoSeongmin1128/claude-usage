import Combine
import Foundation

/// 여러 계정 목록과 조회 결과. 메뉴바와 팝오버 큰 카드는 메뉴바 계정 하나를 쓰고, 이 컨트롤러는
/// 나머지 계정을 주기적으로 조회해 팝오버의 계정 줄과 설정의 계정 목록에 준다.
/// 서비스마다 다른 일은 `UsageAccountProvider`가 하고, 여기에는 서비스 분기가 없다.
@MainActor
final class UsageAccountsController: ObservableObject {
    /// 다른 계정 조회 주기. 앱의 주기 타이머도 이 값으로 돈다.
    static let refreshInterval: TimeInterval = 300
    /// 한 주기 안에서 계정을 차례로 조회하므로 뒤 계정은 늦게 시작한다. 그만큼 일찍 다음 차례로 본다.
    static let refreshTolerance: TimeInterval = 30

    let providers: [any UsageAccountProvider]
    @Published private(set) var accounts: [PopoverService: [UsageAccount]] = [:]
    @Published private(set) var states: [String: UsageAccountState] = [:]
    @Published private var storedPreferences: UsageAccountPreferences
    @Published private(set) var preferenceSaveError: String?
    private(set) var preferences: UsageAccountPreferences {
        get { storedPreferences }
        set { _ = commitPreferences(newValue, intent: .automatic) }
    }

    @discardableResult
    func commitPreferences(_ value: UsageAccountPreferences, intent: PreferenceChangeIntent) -> PreferenceSaveResult {
        var candidate = value
        candidate.inheritPersistence(from: storedPreferences)
        let result = candidate.commit(to: defaults, intent: intent)
        if result.accepted, result == .saved || candidate != storedPreferences { storedPreferences = candidate }
        if case .user = intent { preferenceSaveError = result.message }
        return result
    }

    @discardableResult
    private func changeUserPreferences(_ change: (inout UsageAccountPreferences) -> Void) -> Bool {
        var candidate = preferences
        change(&candidate)
        return commitPreferences(candidate, intent: .user).accepted
    }
    @Published private(set) var revertedSwitch: [PopoverService: String] = [:]
    @Published private(set) var managedLoginRecoveryLocations: [PopoverService: [URL]] = [:]
    @Published private(set) var recoveryNotices: [String: String] = [:]
    @Published private(set) var reconnectTarget: UsageAccount?

    var onWebReconnect: ((UsageAccount) -> Void)?

    @discardableResult
    func reconnectClaudeWebLogin(reference: String) -> Bool {
        let source = UsageAccountSource(role: .web, reference: reference)
        guard var row = accounts[.claude]?.first(where: { $0.sources.contains(source) }), let onWebReconnect else {
            return false
        }
        // Several browser sessions or the default CLI may share this row. Recover only the selected login.
        row.sources = [source]
        reconnectTarget = row
        onWebReconnect(row)
        return true
    }

    func requestReconnect(service: PopoverService, accountID: String) {
        reconnectTarget = accounts[service]?.first { $0.id == accountID }
        if let target = reconnectTarget, target.service == .claude, target.source(.web) != nil {
            onWebReconnect?(target)
        }
    }

    func recoveryNotice(for account: UsageAccount) -> String? { recoveryNotices[account.id] }

    private func refreshRecoveryNotices() async {
        var notices: [String: String] = [:]
        for provider in activeProviders {
            guard let recoveryProvider = CredentialRecoveryProvider(rawValue: provider.service.rawValue) else {
                continue
            }
            let affected = await recoveryCoordinator.affectedSources(provider: recoveryProvider)
            for account in accounts[provider.service] ?? [] {
                let sources = account.sources.filter { $0.role != .web }
                let isAffected = sources.contains { source in
                    affected.isUnknown || affected.sourceReferences.contains(source.reference)
                        || (affected.includesCurrentAppVault && source.role == .defaultLogin)
                }
                guard isAffected else { continue }
                let status = await recoveryCoordinator.status(
                    provider: recoveryProvider, accountID: account.identity.mergeKey)
                switch status {
                case .blocked, .reconnectRequired:
                    notices[account.id] = "로그인 상태를 확인할 수 없습니다. 해당 계정의 \(provider.cliName) 로그인과 폴더를 확인한 뒤 다시 연결하세요."
                case .ready, .recovering, .closing: break
                }
            }
        }
        recoveryNotices = notices
    }

    var onChange: (() -> Void)?
    /// 메뉴바 계정 후보가 둘이면 한 번 묻는다. 고른 계정을 넘기면 메뉴바에 둔다.
    var onMenuBarChoiceNeeded: ((UsageAccountMenuBarDefault, @escaping (UsageAccount) -> Void) -> Void)?
    /// 기본 로그인을 전환한 뒤 메뉴바 계정 조회가 새 로그인을 읽게 한다.
    var onDefaultLoginSwitched: ((PopoverService) -> Void)?

    private let defaults: UserDefaults
    private let recoveryCoordinator: CredentialRecoveryCoordinator
    private let isServiceEnabled: (PopoverService) -> Bool
    private let notifyAccountChange: @MainActor (String, String) -> Void
    private var refreshTask: Task<Void, Never>?
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    private let isAutomaticRefreshEnabled: () -> Bool
    private var isStopped = false
    private var managedLoginDeletionGeneration = 0
    private var managedLoginRecoveryChecked: Set<PopoverService> = []
    /// 조회를 기다리거나 조회 중인 계정. 같은 계정을 겹쳐 조회하지 않는다.
    private var queued: Set<String> = []
    private var pendingCLIRechecks: Set<String> = []
    private var lastAttempts: [String: Date] = [:]
    /// 서버가 기다리라고 한 계정은 이 시각 전에는 다시 조회하지 않는다.
    private var retryNotBefore: [String: Date] = [:]
    private var scopedRetryDeadlines = ServerRetryDeadlines()
    /// 사용자가 "허용"을 누른 계정. 다음 조회 한 번만 macOS 확인 창을 띄운다.
    private var interactiveOnce: Set<String> = []
    private var discoveryTask: Task<Void, Never>?
    private var needsAnotherDiscovery = false
    private var runtimeAccounts: [PopoverService: UsageAccountCandidate] = [:]
    private struct DisplayObservation {
        let payload: RuntimeProviderPayload
        let metadata: RuntimeProviderFetchMetadata
        let fetchedAt: Date
        let credentialRevision: String?
    }
    private var displayObservations: [String: DisplayObservation] = [:]
    private var resetCreditObservations: [String: (fetchedAt: Date, summary: ResetCreditSummary?)] = [:]
    var onClaudeDisplaySelection: ((UsageAccount?) -> Void)?
    private var successfulBindings: [String: UsageAccountFetchBinding] = [:]
    private var askingMenuBarChoice: Set<PopoverService> = []
    /// 마지막으로 본 메뉴바 계정과 앱이 바꾼 메뉴바 계정. 다른 경로로 바뀌면 사용자가 고른 것으로 본다.
    private var lastMenuBarTarget: [PopoverService: String] = [:]
    private var scheduledMenuBarTarget: [PopoverService: String] = [:]

    /// adoptsCurrentMenuBarAccount: 이전 버전에서 고른 메뉴바 계정이 있으면 사용자가 고른 것으로 본다.
    /// 업데이트한 사용자의 메뉴바 계정이 기본 규칙(Claude 앱 로그인 먼저)으로 바뀌지 않게 한다.
    init(
        providers: [any UsageAccountProvider], defaults: UserDefaults = .standard,
        recoveryCoordinator: CredentialRecoveryCoordinator = .shared,
        adoptsCurrentMenuBarAccount: Bool = false,
        notifyAccountChange: @escaping @MainActor (String, String) -> Void = { title, body in
            NotificationManager.shared.deliverAccountNotice(title: title, body: body)
        },
        isAutomaticRefreshEnabled: @escaping () -> Bool = { true },
        isServiceEnabled: @escaping (PopoverService) -> Bool
    ) {
        self.providers = providers
        self.defaults = defaults
        self.recoveryCoordinator = recoveryCoordinator
        self.isServiceEnabled = isServiceEnabled
        self.isAutomaticRefreshEnabled = isAutomaticRefreshEnabled
        self.notifyAccountChange = notifyAccountChange
        self.adoptsCurrentMenuBarAccount = adoptsCurrentMenuBarAccount
        storedPreferences = UsageAccountPreferences.load(from: defaults)
    }

    private var adoptsCurrentMenuBarAccount: Bool

    func provider(for service: PopoverService) -> (any UsageAccountProvider)? {
        providers.first { $0.service == service }
    }

    func supportsMultipleAccounts(_ service: PopoverService) -> Bool { provider(for: service) != nil }

    private var activeProviders: [any UsageAccountProvider] { providers.filter { isServiceEnabled($0.service) } }

    // MARK: - 목록

    /// 메뉴바 계정을 맨 위에 두고 나머지는 저장한 순서를 따른다.
    func orderedAccounts(for service: PopoverService) -> [UsageAccount] {
        let ordered = preferences.ordered(accounts[service] ?? [], service: service)
        return ordered.filter(isRuntime) + ordered.filter { !isRuntime($0) }
    }

    func visibleAccounts(for service: PopoverService) -> [UsageAccount] {
        orderedAccounts(for: service).filter { !preferences.hidden.contains($0.id) }
    }

    /// 설정과 팝오버는 메뉴바 계정과 관계없이 같은 순서를 쓴다.
    func displayAccounts(for service: PopoverService) -> [UsageAccount] {
        preferences.displayOrdered(accounts[service] ?? [], service: service)
    }

    func comparisonAccounts(for service: PopoverService) -> [UsageAccount] {
        displayAccounts(for: service).filter { !isHidden($0) }
    }

    func canMoveAccount(_ account: UsageAccount, by offset: Int) -> Bool {
        adjacentAccount(to: account, by: offset, in: displayAccounts(for: account.service)) != nil
    }

    func moveAccount(_ account: UsageAccount, by offset: Int) {
        guard let adjacent = adjacentAccount(to: account, by: offset, in: displayAccounts(for: account.service))
        else { return }
        moveAccount(id: account.id, in: account.service, relativeTo: adjacent.id, after: offset == 1)
    }

    func canMoveAccount(id: String, in service: PopoverService, relativeTo targetID: String?, after: Bool = false)
        -> Bool
    {
        movedDisplayOrder(id: id, in: service, relativeTo: targetID, after: after) != nil
    }

    /// 대상 ID가 없으면 발견된 계정 중 맨 끝으로 옮긴다.
    @discardableResult
    func moveAccount(id: String, in service: PopoverService, relativeTo targetID: String?, after: Bool = false) -> Bool
    {
        guard let ids = movedDisplayOrder(id: id, in: service, relativeTo: targetID, after: after),
            changeUserPreferences({ $0[service].displayOrder = ids })
        else { return false }
        onChange?()
        return true
    }

    private func movedDisplayOrder(id: String, in service: PopoverService, relativeTo targetID: String?, after: Bool)
        -> [String]?
    {
        let current = displayAccounts(for: service).map(\.id)
        guard let source = current.firstIndex(of: id) else { return nil }
        var moved = current
        moved.remove(at: source)
        if let targetID {
            guard let target = moved.firstIndex(of: targetID) else { return nil }
            moved.insert(id, at: after ? target + 1 : target)
        } else {
            moved.append(id)
        }
        guard moved != current else { return nil }

        // Keep recorded positions for accounts that discovery could not find.
        let discovered = Set(current)
        var seen = Set<String>()
        var reordered = moved.makeIterator()
        return (preferences[service].displayOrder + current)
            .filter { seen.insert($0).inserted }
            .map { discovered.contains($0) ? (reordered.next() ?? $0) : $0 }
    }

    private func adjacentAccount(to account: UsageAccount, by offset: Int, in rows: [UsageAccount]) -> UsageAccount? {
        guard offset == -1 || offset == 1, let index = rows.firstIndex(where: { $0.id == account.id }),
            rows.indices.contains(index + offset)
        else { return nil }
        return rows[index + offset]
    }

    var codexMenuBarTarget: CodexMenuBarTarget {
        guard let id = preferences[.codex].menuBarAccountID else { return .defaultLogin }
        guard let account = accounts[.codex]?.first(where: { $0.id == id }),
            let source = account.source(.defaultLogin) ?? account.source(.directory)
        else { return .missing(id) }
        return .account(.init(source: source, identity: account.identity))
    }

    func isRuntime(_ account: UsageAccount) -> Bool {
        if account.service == .codex, let id = preferences[.codex].menuBarAccountID { return id == account.id }
        if let candidate = runtimeAccounts[account.service] {
            return account.matches(candidate)
        }
        return provider(for: account.service)?.isRuntime(account) ?? false
    }

    /// 검증한 payload와 같은 출처의 identity만 쓴다. 호출자가 같은 main actor 실행 안에서
    /// payload를 공개하므로 여기서 onChange를 먼저 부르지 않는다.
    func bindRuntimeAccount(_ candidate: UsageAccountCandidate?, for service: PopoverService) {
        runtimeAccounts[service] = candidate
        guard let candidate else { return }
        if candidate.source.role == .web, candidate.identity.mergeKey != nil {
            var updated = preferences
            updated.knownIdentities[candidate.source.reference] = candidate.identity
            _ = commitPreferences(updated, intent: .automatic)
        }
        let candidates = (accounts[service] ?? []).flatMap { account in
            account.sources.filter { $0 != candidate.source }.map {
                UsageAccountCandidate(source: $0, identity: account.identity)
            }
        }
        let merged = UsageAccount.merge(candidates + [candidate], service: service)
        discardConflictingCachedUsage(in: [service: merged])
        carryOverRenamedAccounts(from: accounts, to: [service: merged])
        accounts[service] = merged
        preferences.remember(merged)
    }

    func rememberRuntimeUsage(
        _ usage: UsageAccountUsage, account: UsageAccountCandidate, for service: PopoverService,
        now: Date = Date(), payload: RuntimeProviderPayload? = nil, metadata: RuntimeProviderFetchMetadata? = nil,
        credentialRevision: String? = nil
    ) {
        guard account.identity.mergeKey != nil, metadata == nil || metadata?.account == account,
            let row = accounts[service]?.first(where: { $0.matches(account) })
        else { return }
        // Keep quota and its display payload together for the verified owner.
        states[row.id] = UsageAccountState(usage: usage, fetchedAt: now, attemptedAt: now)
        if let payload {
            displayObservations[row.id] = DisplayObservation(
                payload: payload, metadata: metadata ?? .init(account: account), fetchedAt: now,
                credentialRevision: credentialRevision)
        } else {
            displayObservations[row.id] = nil
        }
    }

    func observeResetCredits(
        payload: RuntimeProviderPayload?, accountKey: String?, fetchedAt: Date?
    ) {
        guard let accountKey, let fetchedAt,
            resetCreditObservations[accountKey].map({ $0.fetchedAt <= fetchedAt }) ?? true
        else { return }
        let summary = ResetCreditSummary.observed(payload)
        ResetCreditSeenStore.observe(
            summary: summary, count: summary?.availableCount, accountKey: accountKey, defaults: defaults)
        resetCreditObservations[accountKey] = (fetchedAt, summary)
    }

    func resetCreditPresentation(
        payload: RuntimeProviderPayload?, service: PopoverService, accountKey: String?, fetchedAt: Date?,
        status: UsageAccountState.Status
    ) -> (summary: ResetCreditSummary?, isNew: Bool, receipt: ResetCreditSeenReceipt?) {
        let summary = ResetCreditSummary.observed(payload)
        guard status == .current, let summary, summary.availableCount > 0, let accountKey, let fetchedAt,
            let observation = resetCreditObservations[accountKey], observation.fetchedAt == fetchedAt,
            observation.summary == summary,
            ResetCreditSeenStore.isNew(accountKey: accountKey, defaults: defaults)
        else { return (summary, false, nil) }
        let receipt = ResetCreditSeenStore.receipt(service: service, accountKey: accountKey, defaults: defaults)
        return (summary, true, receipt)
    }

    func cachedComparisonPayload(for account: UsageAccount) -> RuntimeProviderPayload? {
        // The selected row can still display its own comparison observation while the runtime catches up.
        guard !isArchived(account),
            let observation = displayObservations[account.id], let owner = observation.metadata.account,
            owner.identity.mergeKey != nil, account.matches(owner),
            let state = states[account.id], state.issue == nil, state.fetchedAt == observation.fetchedAt
        else { return nil }
        return observation.payload
    }

    /// Restore a previously validated payload only for the same user, organization and login source.
    func cachedDisplayState(for account: UsageAccount, source: UsageAccountSource, now: Date = Date())
        -> RuntimeProviderState?
    {
        guard isMenuBarSelected(account), let observation = displayObservations[account.id],
            let observed = observation.metadata.account, let owner = account.identity.mergeKey,
            observed.identity.mergeKey == owner,
            observed.source.role == source.role, observed.source.reference == source.reference,
            account.sources.contains(source), let state = states[account.id], state.issue == nil,
            state.usage != nil, state.fetchedAt == observation.fetchedAt, now >= observation.fetchedAt
        else { return nil }
        let candidate = UsageAccountCandidate(source: source, identity: observed.identity)
        let original = observation.metadata
        let metadata = RuntimeProviderFetchMetadata(
            sourceLabel: original.sourceLabel, accountID: original.accountID,
            attemptedSourceLabels: original.attemptedSourceLabels, account: candidate,
            claudeProfileMetadata: original.claudeProfileMetadata)
        var result = RuntimeProviderState(
            payload: observation.payload, lastUpdated: observation.fetchedAt,
            lastSuccessfulMetadata: metadata)
        result.cachedAccountObservation =
            state.isExpired(at: now, maxAge: Self.refreshInterval)
                || state.consecutiveFailures > 0 ? .stale : .recent
        return result
    }

    /// CLI folders are mutable even while the discovered list is unchanged. Never publish their
    /// cached numbers until the local credential has been checked against the original observation.
    func verifiedDisplay(_ preview: RuntimeProviderState?, for service: PopoverService) async -> RuntimeProviderState? {
        guard let preview, let candidate = preview.lastSuccessfulMetadata?.account,
            let row = accounts[service]?.first(where: { $0.matches(candidate) }), isMenuBarSelected(row),
            let provider = provider(for: service), let observation = displayObservations[row.id],
            observation.fetchedAt == preview.lastSuccessfulAt
        else { return nil }
        if candidate.source.role != .web {
            guard let revision = observation.credentialRevision else { return nil }
            do {
                try await provider.validateFetchBinding(.init(account: candidate, credentialRevision: revision))
            } catch {
                if !Task.isCancelled {
                    if displayObservations[row.id]?.fetchedAt == observation.fetchedAt {
                        displayObservations[row.id] = nil
                    }
                    rediscover()
                }
                return nil
            }
        }
        guard !Task.isCancelled, let current = accounts[service]?.first(where: { $0.matches(candidate) }),
            let rechecked = cachedDisplayState(for: current, source: candidate.source),
            rechecked.lastSuccessfulAt == preview.lastSuccessfulAt
        else { return nil }
        return rechecked
    }

    func hasCompleteCachedDisplay(_ preview: RuntimeProviderState) -> Bool {
        guard preview.cachedAccountObservation == .recent else { return false }
        switch preview.lastSuccessfulPayload {
        case .claude(let usage):
            return usage.extraUsage != nil && !usage.hasMalformedExtraUsage && !usage.hasMalformedSessionWindow
                && preview.lastSuccessfulMetadata?.claudeProfileMetadata != nil
        case .codex(let usage):
            guard let credits = usage.resetCredits, let count = credits.availableCountField else { return false }
            return count == 0 || credits.hasCompleteDetails
        case nil: return false
        }
    }

    func forgetDisplayObservation(for service: PopoverService) {
        if let selected = accounts[service]?.first(where: isMenuBarSelected) { displayObservations[selected.id] = nil }
    }

    func cachedCodexDisplayState(for target: CodexMenuBarTarget) -> RuntimeProviderState? {
        let row: UsageAccount?
        let source: UsageAccountSource?
        switch target {
        case .account(let candidate):
            row = accounts[.codex]?.first { $0.matches(candidate) }
            source = candidate.source
        case .defaultLogin:
            row = accounts[.codex]?.first(where: \.isDefaultLogin)
            source = row?.source(.defaultLogin)
        case .missing: return nil
        }
        guard let row, let source else { return nil }
        return cachedDisplayState(for: row, source: source)
    }

    func cachedClaudeDisplayState(for row: UsageAccount) -> RuntimeProviderState? {
        guard row.service == .claude, let current = provider(for: .claude)?.menuBar?.currentTarget else { return nil }
        if let provider = provider(for: .claude) as? ClaudeUsageAccountProvider,
            provider.storedWebLogins.contains(where: { $0.id == current && $0.lastValidationState == .failed })
        {
            return nil
        }
        let source =
            current == ClaudeAccountStore.claudeCodeExternalAccountID
            ? row.source(.defaultLogin)
            : row.sources.first { $0.role == .web && $0.reference == current }
        guard let source else { return nil }
        return cachedDisplayState(for: row, source: source)
    }

    /// Failed reads identify the requested row, but never establish ownership of any quota.
    @discardableResult
    func recordSelectedCodexFailure(_ error: APIError, account: UsageAccountCandidate, now: Date = Date()) -> Bool {
        guard case .account(let selected) = codexMenuBarTarget, selected.source == account.source,
            let key = selected.identity.mergeKey, account.identity.mergeKey == key,
            let row = accounts[.codex]?.first(where: { $0.matches(account) })
        else { return false }
        if let retryAfter = RefreshExecutionPolicy.serverRetryAfterSeconds(for: error), retryAfter > 0 {
            recordServerRetry(retryAfter, for: ServerRetryScope.codex(account: account), now: now)
        }
        var state = states[row.id] ?? UsageAccountState()
        state.attemptedAt = now
        state.consecutiveFailures += 1
        state.issue = nil
        if error.isDefinitiveAuthFailure {
            displayObservations[row.id] = nil
            state.usage = nil
            state.fetchedAt = nil
            if case .codexReauthRequired(let reason) = error, reason == "selected_account_expired" {
                state.issue = .loginExpired
            }
        }
        states[row.id] = state
        return true
    }

    func adoptWebSessionReplacement(oldReference: String, newReference: String) async {
        storedPreferences = UsageAccountPreferences.load(from: defaults)
        if runtimeAccounts[.claude]?.source.reference == oldReference { runtimeAccounts[.claude] = nil }
        accounts[.claude] = (accounts[.claude] ?? []).compactMap { account in
            let sources = account.sources.filter { !($0.role == .web && $0.reference == oldReference) }
            return UsageAccount.merge(
                sources.map { UsageAccountCandidate(source: $0, identity: account.identity) }, service: .claude
            ).first
        }
        await rediscover().value
        guard
            let next = enqueueRefresh({ controller in
                let affected = (controller.accounts[.claude] ?? []).filter { account in
                account.sources.contains { $0.role == .web && $0.reference == newReference }
                        && controller.canRefresh(account)
            }
            for account in affected {
                guard !Task.isCancelled else { return }
                    controller.lastAttempts[account.id] = nil
                    guard controller.queued.insert(account.id).inserted else { continue }
                    await controller.refresh(account, preferredWebReference: newReference)
            }
            })
        else { return }
        await withTaskCancellationHandler {
            await next.value
        } onCancel: {
            next.cancel()
        }
    }

    private func candidatesWithRuntimeAccount(
        _ candidates: [UsageAccountCandidate], service: PopoverService
    ) -> [UsageAccountCandidate] {
        guard let runtime = runtimeAccounts[service] else { return candidates }
        // Codex directories are mutable. Fresh discovery owns which login is in each folder.
        if service == .codex, preferences[service].menuBarAccountID != nil { return candidates }
        return candidates.filter { $0.source != runtime.source } + [runtime]
    }

    func isMultiAccountEnabled(_ service: PopoverService) -> Bool { preferences[service].isMultiAccountEnabled }

    /// 여러 계정을 켰고 계정이 2개 이상 보일 때만 여러 계정 화면을 쓴다. 아니면 메뉴바 계정 하나만 보인다.
    func isMultiAccount(_ service: PopoverService) -> Bool {
        isMultiAccountEnabled(service) && visibleAccounts(for: service).count >= 2
    }

    func setMultiAccountEnabled(_ enabled: Bool, for service: PopoverService) {
        guard changeUserPreferences({ $0[service].isMultiAccountEnabled = enabled }) else { return }
        if enabled { refreshIfNeeded(force: true) }
        onChange?()
    }

    func displayName(for account: UsageAccount) -> String {
        preferences.displayName(for: account, among: accounts[account.service] ?? [])
    }

    /// These labels group presentation only. Fetches, preferences and actions continue to use each row's canonical ID.
    func tableLabels(for rows: [UsageAccount], includeAliases: Bool = true) -> [String: UsageAccountTableLabel] {
        let verifiedEmails = Set(
            rows.compactMap { row -> String? in
                guard let email = row.identity.email, !email.isEmpty else { return nil }
                let owners = [runtimeAccounts[row.service], successfulBindings[row.id]?.account]
                let verified = owners.compactMap { $0 }.contains {
                    row.matches($0) && $0.identity.email?.caseInsensitiveCompare(email) == .orderedSame
                }
                return verified ? row.id : nil
            })
        return UsageAccountTableLabel.labels(
            for: rows, aliases: includeAliases ? preferences.aliases : [:], verifiedEmailRows: verifiedEmails)
    }

    func badges(for account: UsageAccount) -> [AccountBadge] {
        account.roles.map { role in
            AccountBadge(title: role.badgeTitle, help: provider(for: account.service)?.badgeHelp(for: role) ?? "")
        }
    }

    func alias(for account: UsageAccount) -> String { preferences.aliases[account.id] ?? "" }
    func isHidden(_ account: UsageAccount) -> Bool { preferences.hidden.contains(account.id) }
    func isArchived(_ account: UsageAccount) -> Bool { preferences.archived.contains(account.id) }

    /// 사용자가 직접 추가한 폴더라 목록에서 뺄 수 있는지
    func isUserAdded(_ account: UsageAccount) -> Bool {
        let added = preferences[account.service].directories
        return account.sources.contains {
            $0.role == .directory && added.contains($0.reference)
                && !isManagedDirectory($0.reference, service: account.service)
        }
    }

    /// 앱이 만든 로그인 폴더. 앱이 늘 찾으므로 목록에서 빼는 대신 폴더를 지운다.
    func managedFolders(of account: UsageAccount) -> [URL] {
        account.sources.filter { $0.role == .directory && isManagedDirectory($0.reference, service: account.service) }
            .map { URL(fileURLWithPath: $0.reference, isDirectory: true) }
    }

    private func isManagedDirectory(_ path: String, service: PopoverService) -> Bool {
        guard let root = provider(for: service)?.managedDirectoryRoot else { return false }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        return directory.lastPathComponent != "." && directory.lastPathComponent != ".."
            && directory.deletingLastPathComponent().path == root.path
    }

    // MARK: - 찾기

    /// 계정 찾기를 예약한다. 이미 찾는 중이면 끝난 뒤 한 번 더 찾는다. 찾기는 한 번에 하나만 돌아
    /// 늦게 끝난 결과가 새 결과를 덮지 않는다.
    @discardableResult
    func rediscover() -> Task<Void, Never> {
        if isStopped { return Task {} }
        if let discoveryTask {
            needsAnotherDiscovery = true
            return discoveryTask
        }
        let task = Task { [weak self] in
            repeat {
                self?.needsAnotherDiscovery = false
                await self?.discover()
            } while !Task.isCancelled && self?.needsAnotherDiscovery == true
            self?.discoveryTask = nil
        }
        discoveryTask = task
        return task
    }

    /// 지금 상태로 찾기를 마칠 때까지 기다린다.
    func discoverAndWait() async {
        await rediscover().value
    }

    private func discover() async {
        let deletionGeneration = managedLoginDeletionGeneration
        // Login verification/replacement can update the same store outside this controller.
        storedPreferences = UsageAccountPreferences.load(from: defaults)
        var found: [PopoverService: [UsageAccount]] = [:]
        var discovered: [PopoverService: [UsageAccount]] = [:]
        for provider in activeProviders {
            guard !Task.isCancelled, !isStopped else { return }
            let service = provider.service
            // A single app-instance lease and the MainActor serialize this startup recovery with deletion.
            if provider.managedDirectoryRoot != nil, managedLoginRecoveryChecked.insert(service).inserted {
                managedLoginRecoveryLocations[service] = provider.recoverManagedLoginMoves()
            }
            var input = provider.discoveryInput(
                directories: preferences[service].directories, knownIdentities: preferences.knownIdentities)
            input.trackedClaudeOrganizations = preferences.trackedClaudeOrganizations
            let discovery = Task.detached(priority: .utility) { await provider.candidates(input) }
            let candidates = await withTaskCancellationHandler {
                await discovery.value
            } onCancel: {
                discovery.cancel()
            }
            guard !Task.isCancelled, !isStopped else { return }
            discovered[service] = UsageAccount.merge(candidates, service: service)
            found[service] = UsageAccount.merge(
                candidatesWithRuntimeAccount(
                    candidatesWithObservedOwners(candidates, service: service), service: service),
                service: service)
        }
        guard deletionGeneration == managedLoginDeletionGeneration else { return }
        discardConflictingCachedUsage(in: found)
        carryOverRenamedAccounts(from: accounts, to: found)
        accounts = found
        preferences.remember(found.values.flatMap { $0 })
        detectRevertedSwitch(in: discovered)
        for provider in activeProviders { applyMenuBarDefault(provider) }
        await refreshRecoveryNotices()
        onChange?()
    }

    private func candidatesWithObservedOwners(
        _ candidates: [UsageAccountCandidate], service: PopoverService
    ) -> [UsageAccountCandidate] {
        candidates.map { candidate in
            guard candidate.identity.mergeKey == nil,
                let previous = accounts[service]?.first(where: { $0.sources.contains(candidate.source) }),
                let binding = successfulBindings[previous.id], binding.account.source == candidate.source,
                binding.account.identity.mergeKey != nil, binding.matchesOwner(of: candidate.identity)
            else { return candidate }
            // Incomplete discovery labels do not erase the last verified payload owner.
            return binding.account
        }
    }

    /// 웹 로그인의 계정을 확인하면 id가 출처 기준에서 계정 기준으로 바뀐다. 이름, 숨김, 조회 결과를 옮긴다.
    private func carryOverRenamedAccounts(
        from previous: [PopoverService: [UsageAccount]], to current: [PopoverService: [UsageAccount]]
    ) {
        var updated = preferences
        for (service, accounts) in current {
            for account in accounts {
                guard account.identity.mergeKey != nil else { continue }
                let oldAccounts = (previous[service] ?? []).filter { candidate in
                    candidate.identity.mergeKey == nil && candidate.id != account.id
                        && candidate.sources.contains(where: account.sources.contains)
                }
                for old in oldAccounts {
                    let sameWebCredential = old.sources.contains { $0.role == .web && account.sources.contains($0) }
                    guard
                        sameWebCredential
                            || (successfulBindings[old.id]?.matchesOwner(of: account.identity)
                                ?? UsageAccountFetchBinding.matches(expected: old.identity, observed: account.identity))
                    else { continue }
                    updated = updated.mergingAccountID(
                        from: old.id, into: account.id, service: service,
                        inheritVisibility: previous[service]?.contains(where: { $0.id == account.id }) != true,
                        keepVisible: runtimeAccounts[service].map(account.matches) == true)
                    // Existing canonical quota/binding belongs to its validated owner and wins.
                    if states[account.id] == nil, let binding = successfulBindings[old.id],
                        binding.matchesOwner(of: account.identity)
                    {
                        states[account.id] = states[old.id]
                        successfulBindings[account.id] = binding
                    }
                    states[old.id] = nil
                    successfulBindings[old.id] = nil
                }
            }
        }
        preferences = updated
    }

    private func discardConflictingCachedUsage(in found: [PopoverService: [UsageAccount]]) {
        // A removed or reconnected source must acquire a new observation before it can seed a display.
        for (service, rows) in found {
            let ids = Set(rows.map(\.id))
            displayObservations = displayObservations.filter { key, _ in
                !key.hasPrefix(service.rawValue + ":") || ids.contains(key)
            }
        }
        for account in found.values.flatMap({ $0 }) {
            guard let binding = successfulBindings[account.id],
                !account.sources.contains(binding.account.source) || !binding.matchesOwner(of: account.identity)
            else { continue }
            states[account.id] = nil
            successfulBindings[account.id] = nil
            displayObservations[account.id] = nil
        }
    }

    // MARK: - 메뉴바 계정

    func isMenuBarSelected(_ account: UsageAccount) -> Bool {
        if account.service == .codex, let id = preferences[.codex].menuBarAccountID { return account.id == id }
        return provider(for: account.service)?.isRuntime(account) ?? false
    }

    func selectMenuBarAccount(_ id: String, for service: PopoverService) {
        guard let account = visibleAccounts(for: service).first(where: { $0.id == id }),
            !isArchived(account), canShowInMenuBar(account)
        else { return }
        showInMenuBar(account)
    }

    func canShowInMenuBar(_ account: UsageAccount) -> Bool {
        if account.service == .codex {
            return !isMenuBarSelected(account)
                && (account.isDefaultLogin
                    || (account.source(.directory) != nil && account.identity.mergeKey != nil))
        }
        return provider(for: account.service)?.menuBar?.target(for: account) != nil && !isMenuBarSelected(account)
    }

    func showDefaultCodexInMenuBar() {
        guard
            changeUserPreferences({
                $0[.codex].menuBarAccountID = nil
                if let account = accounts[.codex]?.first(where: \.isDefaultLogin) {
                    $0.hidden.remove(account.id)
                    $0.archived.remove(account.id)
                }
            })
        else { return }
        runtimeAccounts[.codex] = nil
        onChange?()
    }

    func showInMenuBar(_ account: UsageAccount) {
        if account.service == .codex {
            if account.isDefaultLogin {
                showDefaultCodexInMenuBar()
                return
            }
            guard canShowInMenuBar(account),
                changeUserPreferences({
                    $0[.codex].menuBarAccountID = account.id
                    $0.hidden.remove(account.id)
                    $0.archived.remove(account.id)
                })
            else { return }
            runtimeAccounts[.codex] = nil
            onChange?()
            return
        }
        guard let policy = provider(for: account.service)?.menuBar, let target = policy.target(for: account) else {
            return
        }
        guard
            changeUserPreferences({
                $0[account.service].isMenuBarAccountChosen = true
                $0.hidden.remove(account.id)
                $0.archived.remove(account.id)
            })
        else { return }
        if target != policy.currentTarget {
            scheduledMenuBarTarget[account.service] = target
            policy.show(target)
            if account.service == .claude, isMenuBarSelected(account) {
                runtimeAccounts[.claude] = nil
                onClaudeDisplaySelection?(account)
            }
        }
        onChange?()
    }

    /// 메뉴바 계정을 숨기면 다음 계정이 메뉴바로 온다. 대신할 계정이 없으면 숨길 수 없다.
    func canHide(_ account: UsageAccount) -> Bool {
        guard isRuntime(account) else { return true }
        return replacementForMenuBar(excluding: account) != nil
    }

    private func replacementForMenuBar(excluding account: UsageAccount) -> UsageAccount? {
        if account.service == .codex {
            return visibleAccounts(for: .codex).first { $0.id != account.id && canShowInMenuBar($0) }
        }
        return provider(for: account.service)?.menuBar?.replacement(
            among: visibleAccounts(for: account.service).filter { $0.id != account.id })
    }

    /// 숨긴 계정이 메뉴바에 남지 않게 하고, 사용자가 정하기 전에는 서비스가 정한 기본 계정을 메뉴바에 둔다.
    private func applyMenuBarDefault(_ provider: any UsageAccountProvider) {
        guard let policy = provider.menuBar else { return }
        let service = provider.service
        let current = policy.currentTarget
        if adoptsCurrentMenuBarAccount, current != nil, lastMenuBarTarget[service] == nil {
            var candidate = preferences
            candidate[service].isMenuBarAccountChosen = true
            guard commitPreferences(candidate, intent: .automatic).accepted else { return }
        }
        if let last = lastMenuBarTarget[service], let current, current != last,
            current != scheduledMenuBarTarget[service]
        {
            var candidate = preferences
            candidate[service].isMenuBarAccountChosen = true
            guard commitPreferences(candidate, intent: .automatic).accepted else { return }
        }
        lastMenuBarTarget[service] = current

        if let runtime = accounts[service]?.first(where: provider.isRuntime), preferences.hidden.contains(runtime.id) {
            if let replacement = replacementForMenuBar(excluding: runtime), let target = policy.target(for: replacement)
            {
                show(target, policy: policy, service: service)
            }
            return
        }
        guard !preferences[service].isMenuBarAccountChosen,
            let choice = policy.defaultChoice(among: visibleAccounts(for: service))
        else { return }
        if let target = policy.target(for: choice.preferred.account), target != current {
            show(target, policy: policy, service: service)
        }
        guard choice.alternative != nil, let ask = onMenuBarChoiceNeeded, askingMenuBarChoice.insert(service).inserted
        else { return }
        Task { @MainActor [weak self] in
            ask(choice) { picked in
                self?.askingMenuBarChoice.remove(service)
                self?.showInMenuBar(picked)
            }
        }
    }

    /// 저장소를 바꾸면 다시 찾기가 불리므로 지금 찾는 중인 흐름이 끝난 뒤 바꾼다.
    private func show(_ target: String, policy: any UsageAccountMenuBarPolicy, service: PopoverService) {
        scheduledMenuBarTarget[service] = target
        Task { @MainActor in policy.show(target) }
    }

    // MARK: - 조회

    /// 앱 종료 중에는 다른 계정 조회(CLI 실행 포함)를 새로 시작하지 않는다.
    func stop() {
        isStopped = true
        refreshTasks.values.forEach { $0.cancel() }
        discoveryTask?.cancel()
        queued.removeAll()
        pendingCLIRechecks.removeAll()
    }

    func refreshIfNeeded(force: Bool = false) {
        guard !isStopped, force || isAutomaticRefreshEnabled() else { return }
        let now = Date()
        let due = activeProviders.filter { preferences[$0.service].isMultiAccountEnabled }.flatMap { provider in
            (accounts[provider.service] ?? []).filter { account in
                canRefresh(account) && !queued.contains(account.id) && !pendingCLIRechecks.contains(account.id)
                    && isRetryAllowed(account, now: now) && (force || isDue(account.id, now: now))
            }
        }
        guard !due.isEmpty else { return }
        queued.formUnion(due.map(\.id))
        enqueueRefresh { controller in
            for account in due {
                guard !Task.isCancelled else { return }
                guard force || controller.isAutomaticRefreshEnabled() else {
                    controller.queued.remove(account.id)
                    continue
                }
                await controller.refresh(account)
            }
        }
    }

    func serverRetryDeadline(for scope: ServerRetryScope?) -> Date? {
        guard let scope else { return nil }
        return [scope, scope.claudeWebLoginFallback].compactMap { $0 }
            .compactMap { scopedRetryDeadlines.deadline(for: $0) }.max()
    }

    func recordServerRetry(_ seconds: Int, for scope: ServerRetryScope?, now: Date = Date()) {
        guard let scope else { return }
        scopedRetryDeadlines.record(seconds, for: scope, now: now)
    }

    private func retryScope(for account: UsageAccount) -> ServerRetryScope? {
        switch account.service {
        case .codex:
            guard let source = account.source(.defaultLogin) ?? account.source(.directory) else { return nil }
            return .codex(account: .init(source: source, identity: account.identity))
        case .claude:
            if let web = account.source(.web) {
                let organization: String?
                if let provider = provider(for: .claude) as? ClaudeUsageAccountProvider {
                    organization = provider.explicitUsageOrganization(for: web)
                } else {
                    organization = web.organizationID ?? account.identity.organizationID
                }
                return .claudeWeb(reference: web.reference, organization: organization)
            }
            guard let source = account.source(.directory) ?? account.source(.defaultLogin) else { return nil }
            return .claudeCode(source: source.reference, identity: account.identity)
        case .antigravity:
            return nil
        }
    }

    private func recordRetryAfter(_ seconds: Int, for account: UsageAccount, now: Date = Date()) {
        guard seconds > 0 else { return }
        if let scope = retryScope(for: account) {
            recordServerRetry(seconds, for: scope, now: now)
        } else {
            let deadline = now.addingTimeInterval(TimeInterval(seconds))
            retryNotBefore[account.id] = max(retryNotBefore[account.id] ?? deadline, deadline)
        }
    }

    private func isRetryAllowed(_ account: UsageAccount, now: Date) -> Bool {
        if let scope = retryScope(for: account) {
            return [scope, scope.claudeWebLoginFallback].compactMap { $0 }
                .allSatisfy { scopedRetryDeadlines.deadline(for: $0, now: now) == nil }
        }
        return retryNotBefore[account.id].map { now >= $0 } ?? true
    }

    private func isDue(_ id: String, now: Date) -> Bool {
        guard let attempted = [states[id]?.attemptedAt, lastAttempts[id]].compactMap({ $0 }).max() else { return true }
        return now.timeIntervalSince(attempted) >= Self.refreshInterval - Self.refreshTolerance
    }

    func grantPermission(for account: UsageAccount) {
        guard !isStopped, isRetryAllowed(account, now: Date()) else { return }
        interactiveOnce.insert(account.id)
        refresh(soon: account)
    }

    func refresh(soon account: UsageAccount) {
        guard !isStopped, isRetryAllowed(account, now: Date()), queued.insert(account.id).inserted else { return }
        enqueueRefresh { controller in await controller.refresh(account) }
    }

    /// 설정에서 다시 확인한 CLI 로그인 한 행만 조회한다.
    func recheckCLILogin(_ account: UsageAccount) {
        guard !isStopped, canRefresh(account, isCLIRecheck: true), isRetryAllowed(account, now: Date()),
            pendingCLIRechecks.insert(account.id).inserted
        else { return }
        enqueueRefresh { controller in
            defer { controller.pendingCLIRechecks.remove(account.id) }
            await controller.refresh(account, isCLIRecheck: true)
        }
    }

    @discardableResult
    private func enqueueRefresh(
        _ operation: @escaping @MainActor (UsageAccountsController) async -> Void
    ) -> Task<Void, Never>? {
        guard !isStopped else { return nil }
        let id = UUID()
        let previous = refreshTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.refreshTasks[id] = nil }
            guard !self.isStopped, !Task.isCancelled else { return }
            await operation(self)
        }
        refreshTask = task
        refreshTasks[id] = task
        return task
    }

    private func refresh(
        _ queuedAccount: UsageAccount, preferredWebReference: String? = nil, isCLIRecheck: Bool = false
    ) async {
        defer { if !isCLIRecheck { queued.remove(queuedAccount.id) } }
        guard !isStopped, !Task.isCancelled,
            let provider = provider(for: queuedAccount.service),
            let account = accounts[queuedAccount.service]?.first(where: { $0.id == queuedAccount.id }),
            canRefresh(account, isCLIRecheck: isCLIRecheck),
            isCLIRecheck ? account == queuedAccount : !pendingCLIRechecks.contains(account.id)
        else { return }
        var queryAccount = account
        if let preferredWebReference,
            let preferred = account.sources.first(where: {
                $0.role == .web && $0.reference == preferredWebReference
            })
        {
            queryAccount.sources = [preferred] + account.sources.filter { $0 != preferred }
        }
        guard isRetryAllowed(queryAccount, now: Date()) else { return }
        let interactive = interactiveOnce.remove(account.id) != nil
        let previousFetchedAt = states[account.id]?.fetchedAt
        var state = states[account.id] ?? UsageAccountState()
        state.attemptedAt = Date()
        // 계정 불일치나 전환으로 끝나 상태를 남기지 않아도 다음 주기 전에는 다시 조회하지 않는다.
        lastAttempts[account.id] = state.attemptedAt
        do {
            let result: UsageAccountFetchResult
            if let claude = provider as? ClaudeUsageAccountProvider, let web = queryAccount.source(.web) {
                result = try await claude.fetchUsage(
                    for: queryAccount, interactive: interactive,
                    beforeWebUsageRequest: { [weak self] organization in
                        guard let self, !self.isStopped,
                            let current = self.accounts[account.service]?.first(where: { $0.id == account.id }),
                            current.sources.contains(web),
                            preferredWebReference != nil || current.source(.web) == web,
                            self.canRefresh(current)
                        else { throw CancellationError() }
                        let scope = ServerRetryScope.claudeWeb(reference: web.reference, organization: organization)
                        if let deadline = self.serverRetryDeadline(for: scope) {
                            throw ClaudeWebUsageDeferred(deadline: deadline, scope: scope)
                        }
                    })
            } else {
                result = try await provider.fetchUsage(for: queryAccount, interactive: interactive)
            }
            try Task.checkCancellation()
            guard account.sources.contains(result.binding.account.source) else {
                invalidateObservation(for: account.id, previouslyFetchedAt: previousFetchedAt)
                rediscover()
                return
            }
            try await provider.validateFetchBinding(result.binding)
            try Task.checkCancellation()
            guard let current = currentAccount(for: account, binding: result.binding) else {
                invalidateObservation(for: account.id, previouslyFetchedAt: previousFetchedAt)
                rediscover()
                return
            }
            guard canRefresh(current, isCLIRecheck: isCLIRecheck) else { return }
            guard !isCLIRecheck || current.sources == account.sources else { return }
            if let web = queryAccount.source(.web), preferredWebReference == nil, current.source(.web) != web {
                return
            }
            guard result.binding.matchesOwner(of: account.identity), result.binding.matchesOwner(of: current.identity)
            else {
                invalidateObservation(for: account.id, previouslyFetchedAt: previousFetchedAt)
                rememberLearnedIdentity(result)
                rediscover()
                return
            }
            let destination =
                current.identity.mergeKey == nil
                ? adoptObservedAccount(result.binding.account, replacing: current) : current
            guard canRefresh(destination, isCLIRecheck: isCLIRecheck) else { return }
            state.usage = result.usage
            let fetchedAt = Date()
            state.fetchedAt = fetchedAt
            if let payload = result.displayPayload, result.binding.account.identity.mergeKey != nil {
                let candidate = result.binding.account
                let accountID =
                    candidate.source.role == .web ? candidate.source.reference : candidate.identity.organizationID
                displayObservations[destination.id] = .init(
                    payload: payload, metadata: .init(accountID: accountID, account: candidate), fetchedAt: fetchedAt,
                    credentialRevision: result.binding.credentialRevision)
            } else {
                displayObservations[destination.id] = nil
            }
            if result.binding.account.identity.mergeKey != nil {
                observeResetCredits(payload: result.displayPayload, accountKey: destination.id, fetchedAt: fetchedAt)
            }
            state.consecutiveFailures = 0
            state.issue = nil
            successfulBindings[destination.id] = result.binding
            states[destination.id] = state
            let learned = rememberLearnedIdentity(result)
            onChange?()
            if learned { rediscover() }
            return
        } catch UsageAccountFetchError.accountChanged {
            guard !Task.isCancelled else { return }
            invalidateObservation(for: account.id, previouslyFetchedAt: previousFetchedAt)
            rediscover()
            return
        } catch is ClaudeWebUsageDeferred {
            return
        } catch UsageAccountFetchError.loginExpired {
            state.issue = .loginExpired
        } catch UsageAccountFetchError.needsPermission {
            state.issue = .needsPermission
        } catch UsageAccountFetchError.executableNotFound {
            state.consecutiveFailures += 1
            state.issue = .executableNotFound
        } catch let rateLimit as ClaudeWebUsageRateLimit {
            state.consecutiveFailures += 1
            state.issue = nil
            if let retryAfter = rateLimit.retryAfter, let source = queryAccount.source(.web), !Task.isCancelled {
                recordServerRetry(
                    retryAfter, for: .claudeWeb(reference: source.reference, organization: rateLimit.organizationID))
            }
        } catch UsageAccountFetchError.rateLimited(let retryAfter) {
            state.consecutiveFailures += 1
            state.issue = nil
            if let retryAfter, !Task.isCancelled { recordRetryAfter(retryAfter, for: queryAccount) }
        } catch is CancellationError {
            return
        } catch {
            state.consecutiveFailures += 1
            state.issue = nil
        }
        guard !Task.isCancelled, let current = accounts[account.service]?.first(where: { $0.id == account.id }),
            current.identity == account.identity, current.sources == account.sources,
            canRefresh(current, isCLIRecheck: isCLIRecheck)
        else { return }
        if state.issue != nil { displayObservations[account.id] = nil }
        states[account.id] = state
        onChange?()
    }

    private func canRefresh(_ account: UsageAccount, isCLIRecheck: Bool = false) -> Bool {
        let isEnabled =
            isCLIRecheck
            ? !account.sources.isEmpty && account.sources.allSatisfy { $0.role != .web }
            : preferences[account.service].isMultiAccountEnabled
        return isEnabled && isServiceEnabled(account.service)
            && !preferences.hidden.contains(account.id) && !preferences.archived.contains(account.id)
            && !isRuntime(account)
    }

    private func invalidateObservation(for id: String, previouslyFetchedAt: Date?) {
        // The selected-account path can publish a newer observation while the comparison read is suspended.
        guard states[id]?.fetchedAt == previouslyFetchedAt else { return }
        states[id] = nil
        successfulBindings[id] = nil
        displayObservations[id] = nil
        onChange?()
    }

    private func currentAccount(for captured: UsageAccount, binding: UsageAccountFetchBinding) -> UsageAccount? {
        let current = accounts[captured.service]?.first { $0.sources.contains(binding.account.source) }
        guard let current else { return nil }
        if captured.identity.mergeKey != nil, current.id != captured.id { return nil }
        return current
    }

    @discardableResult
    private func rememberLearnedIdentity(_ result: UsageAccountFetchResult) -> Bool {
        guard let learned = result.learnedIdentity,
            result.binding.account.source == UsageAccountSource(role: .web, reference: learned.reference),
            learned.identity == result.binding.account.identity,
            preferences.knownIdentities[learned.reference] != learned.identity
        else { return false }
        var candidate = preferences
        candidate.knownIdentities[learned.reference] = learned.identity
        return commitPreferences(candidate, intent: .automatic).accepted
    }

    private func adoptObservedAccount(_ candidate: UsageAccountCandidate, replacing account: UsageAccount)
        -> UsageAccount
    {
        let previous = accounts
        let candidates = (accounts[account.service] ?? []).flatMap { value in
            value.sources.filter { $0 != candidate.source }.map {
                UsageAccountCandidate(source: $0, identity: value.identity)
            }
        }
        let merged = UsageAccount.merge(candidates + [candidate], service: account.service)
        let destination = merged.first { $0.matches(candidate) }!
        let hadState = states[destination.id] != nil
        carryOverRenamedAccounts(from: previous, to: [account.service: merged])
        // A mutable CLI directory's older anonymous values have no proven owner.
        if candidate.source.role != .web, destination.id != account.id, !hadState {
            states[destination.id] = nil
            successfulBindings[destination.id] = nil
        }
        accounts[account.service] = merged
        preferences.remember(merged)
        return destination
    }

    // MARK: - 사용자 동작

    func setHidden(_ hidden: Bool, _ account: UsageAccount) {
        if hidden, isRuntime(account) {
            guard let replacement = replacementForMenuBar(excluding: account) else { return }
            guard changeUserPreferences({ $0.hidden.insert(account.id) }) else { return }
            showInMenuBar(replacement)
            return
        }
        guard
            changeUserPreferences({ if hidden { $0.hidden.insert(account.id) } else { $0.hidden.remove(account.id) } })
        else { return }
        onChange?()
    }

    func setArchived(_ archived: Bool, _ account: UsageAccount) {
        guard
            changeUserPreferences({
                if archived { $0.archived.insert(account.id) } else { $0.archived.remove(account.id) }
            })
        else { return }
        if !archived { refresh(soon: account) }
        onChange?()
    }

    func rename(_ account: UsageAccount, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard changeUserPreferences({ $0.aliases[account.id] = trimmed.isEmpty ? nil : trimmed }) else { return }
        onChange?()
    }

    func addDirectory(_ url: URL, service: PopoverService) {
        if !isManagedDirectory(url.path, service: service) {
            guard
                changeUserPreferences({
                if !$0[service].directories.contains(url.path) { $0[service].directories.append(url.path) }
                })
            else { return }
        }
        Task {
            await discoverAndWait()
            refreshIfNeeded(force: true)
        }
    }

    /// 사용자가 추가한 폴더만 목록에서 뺀다. 폴더와 그 안의 로그인은 지우지 않는다.
    func removeDirectory(_ account: UsageAccount) {
        let paths = Set(account.sources.map(\.reference))
        guard changeUserPreferences({ $0[account.service].directories.removeAll { paths.contains($0) } }) else {
            return
        }
        rediscover()
    }

    struct ManagedLoginDeletion {
        let account: UsageAccount
        let name: String
        let folders: [URL]
        fileprivate let revisions: [URL: ManagedLoginRevision]
    }

    enum ManagedLoginDeletionResult: Equatable {
        case deleted
        case changed
        case failed
        case partial(moved: Int, remaining: Int)
        case retained(URL, moved: Int)
    }

    func prepareManagedLoginDeletion(_ account: UsageAccount) -> ManagedLoginDeletion? {
        let folders = managedFolders(of: account)
        guard !isStopped, !folders.isEmpty,
            let provider = provider(for: account.service),
            let current = accounts[account.service]?.first(where: { $0.id == account.id }),
            Set(current.sources) == Set(account.sources)
        else { return nil }

        var revisions: [URL: ManagedLoginRevision] = [:]
        for folder in folders {
            guard let revision = provider.managedLoginRevision(at: folder),
                let owner = current.identity.mergeKey, revision.identity.mergeKey == owner
            else { return nil }
            revisions[folder] = revision
        }
        return ManagedLoginDeletion(
            account: current, name: displayName(for: current), folders: folders, revisions: revisions)
    }

    /// 앱이 만든 로그인 폴더를 휴지통으로 옮긴다. 그 계정의 로그인은 서비스에서 끊기지 않는다.
    func deleteManagedLogin(
        _ request: ManagedLoginDeletion,
        trash: ((URL) throws -> Void)? = nil
    ) -> ManagedLoginDeletionResult {
        let account = request.account
        guard !isStopped, let provider = provider(for: account.service),
            let current = accounts[account.service]?.first(where: { $0.id == account.id }),
            current.identity.mergeKey == account.identity.mergeKey,
            Set(current.sources) == Set(account.sources), managedFolders(of: current) == request.folders,
            request.folders.allSatisfy({ provider.managedLoginRevision(at: $0) == request.revisions[$0] })
        else {
            rediscover()
            return .changed
        }

        var moved: Set<String> = []
        var unavailable: Set<String> = []
        var failure: ManagedLoginDeletionResult = .failed
        folderLoop: for folder in request.folders {
            // A previous move may have given another process time to replace one of the remaining folders.
            guard let expected = request.revisions[folder],
                provider.managedLoginRevision(at: folder) == expected
            else {
                failure = .changed
                break
            }
            let result: ManagedLoginMoveResult
            if let trash {
                do {
                    try trash(folder)
                    result = .moved
                } catch {
                    result = .failed
                }
            } else {
                result = provider.trashManagedLogin(at: folder, expected: expected)
            }
            switch result {
            case .moved: moved.insert(folder.path)
            case .changed:
                failure = .changed
                break folderLoop
            case .failed:
                break folderLoop
            case .retained(let recovery):
                if !(managedLoginRecoveryLocations[account.service] ?? []).contains(recovery) {
                    managedLoginRecoveryLocations[account.service, default: []].append(recovery)
                }
                unavailable.insert(folder.path)
                failure = .retained(recovery, moved: moved.count)
                break folderLoop
            }
        }
        unavailable.formUnion(moved)
        if !unavailable.isEmpty {
            forgetMovedManagedSources(unavailable, in: current, preserveResetCreditHistory: unavailable != moved)
        }
        rediscover()
        if case .retained = failure { return failure }
        if moved.count == request.folders.count { return .deleted }
        return moved.isEmpty ? failure : .partial(moved: moved.count, remaining: request.folders.count - moved.count)
    }

    private func forgetMovedManagedSources(
        _ moved: Set<String>, in account: UsageAccount, preserveResetCreditHistory: Bool
    ) {
        managedLoginDeletionGeneration += 1
        var remaining = account
        remaining.sources.removeAll { $0.role == .directory && moved.contains($0.reference) }
        accounts[account.service] = accounts[account.service]?.compactMap { row in
            guard row.id == account.id else { return row }
            return remaining.sources.isEmpty ? nil : remaining
        }
        let bindingSource = successfulBindings[account.id]?.account.source
        let displaySource = displayObservations[account.id]?.metadata.account?.source
        let runtimeSource = runtimeAccounts[account.service]?.source
        func wasMoved(_ source: UsageAccountSource?) -> Bool {
            guard let source else { return false }
            return source.role == .directory && moved.contains(source.reference)
        }

        if wasMoved(runtimeSource) { runtimeAccounts[account.service] = nil }
        if wasMoved(bindingSource) { successfulBindings[account.id] = nil }
        if wasMoved(displaySource) || remaining.sources.isEmpty { displayObservations[account.id] = nil }
        if wasMoved(displaySource ?? bindingSource) || (displaySource == nil && wasMoved(runtimeSource))
            || remaining.sources.isEmpty
        {
            states[account.id] = nil
            lastAttempts[account.id] = nil
            resetCreditObservations[account.id] = nil
        }
        if remaining.sources.isEmpty && !preserveResetCreditHistory {
            ResetCreditSeenStore.remove(accountKey: account.id, defaults: defaults)
        }
        onChange?()
    }

    func restoreAutomaticClaudeOrganization(reference: String, expectedOrganizationID: String) -> Bool {
        guard let claude = provider(for: .claude) as? ClaudeUsageAccountProvider,
            claude.restoreAutomaticOrganization(for: reference, expectedOrganizationID: expectedOrganizationID)
        else { return false }
        if claude.currentTarget == reference {
            runtimeAccounts[.claude] = nil
            onClaudeDisplaySelection?(nil)
        }
        return true
    }

    func claudeRepresentativeOrganizationID(for reference: String) -> String? {
        let stored = (provider(for: .claude) as? ClaudeUsageAccountProvider)?.storedWebLogins.first {
            $0.id == reference
        }
        return stored?.userSelectedPreferredOrganizationID ?? accounts[.claude]?.first {
            $0.sources.contains(.init(role: .web, reference: reference))
        }?.identity.organizationID ?? stored?.identity.organizationID
    }

    @discardableResult
    func setTrackedClaudeOrganization(_ identity: UsageAccountIdentity, reference: String, enabled: Bool) -> Bool {
        applyClaudeOrganizationSelection(
            reference: reference, adding: enabled ? [identity] : [],
            removing: enabled ? [] : [identity], representative: nil)
    }

    @discardableResult
    func applyClaudeOrganizationSelection(
        reference: String, adding: [UsageAccountIdentity],
        removing: [UsageAccountIdentity], representative: UsageAccountIdentity?
    ) -> Bool {
        guard
            let row = accounts[.claude]?.first(where: { $0.sources.contains(.init(role: .web, reference: reference)) })
        else {
            return false
        }
        let changes = adding + removing
        guard
            changes.allSatisfy({
                $0.mergeKey != nil && (row.identity.accountID == nil || row.identity.accountID == $0.accountID)
            })
        else {
            return false
        }
        guard
            changeUserPreferences({ prefs in
                var tracked = prefs.trackedClaudeOrganizations[reference] ?? [:]
                for identity in removing {
                    if let organization = identity.organizationID { tracked[organization] = nil }
                }
                for identity in adding {
                    guard let organization = identity.organizationID else { continue }
                    tracked[organization] = identity
                    let id = UsageAccount.id(
                        service: .claude, identity: identity, source: .init(role: .web, reference: reference))
                    prefs.hidden.remove(id)
                    prefs.archived.remove(id)
                }
                if !adding.isEmpty {
                    prefs[.claude].isMultiAccountEnabled = true
                    if let representative, representative.mergeKey != nil,
                        representative.organizationID == claudeRepresentativeOrganizationID(for: reference),
                        adding.allSatisfy({ $0.accountID == representative.accountID })
                    {
                        prefs.knownIdentities[reference] = representative
                    }
                }
                prefs.trackedClaudeOrganizations[reference] = tracked.isEmpty ? nil : tracked
            })
        else { return false }
        Task {
            await discoverAndWait()
            refreshIfNeeded()
            onChange?()
        }
        return true
    }

    func removeResetCreditStateForDeletedWebLogin(_ reference: String) {
        storedPreferences = UsageAccountPreferences.load(from: defaults)
        ResetCreditSeenStore.removeWebSession(reference: reference, defaults: defaults)
        for account in accounts[.claude] ?? []
        where !account.sources.isEmpty
            && account.sources.allSatisfy({ $0.role == .web && $0.reference == reference })
        {
            ResetCreditSeenStore.remove(accountKey: account.id, defaults: defaults)
        }
    }

    // MARK: - 기본 로그인 전환

    func canSwitch(to account: UsageAccount) -> Bool {
        provider(for: account.service)?.canSwitch(to: account) ?? false
    }

    func switchPlan(for account: UsageAccount) -> UsageAccountSwitchPlan? {
        provider(for: account.service)?.switchPlan(for: account, name: displayName(for: account))
    }

    /// 성공하면 nil, 실패하면 보여줄 문구를 돌려준다.
    func switchDefault(to account: UsageAccount, plan: UsageAccountSwitchPlan) async -> String? {
        guard let provider = provider(for: account.service) else { return "이 계정은 전환할 수 없습니다." }
        do {
            try await provider.switchDefault(to: account, plan: plan)
        } catch let error as AccountSwitchError {
            await refreshRecoveryNotices()
            return Self.message(for: error, cliName: provider.cliName)
        } catch {
            await refreshRecoveryNotices()
            return "전환을 완료하지 못했습니다. 해당 계정의 로그인 상태를 확인하세요."
        }
        preferences[account.service].expectedDefault = account.identity
        onDefaultLoginSwitched?(account.service)
        await discoverAndWait()
        refreshIfNeeded(force: true)
        return nil
    }

    static func message(for error: AccountSwitchError, cliName: String) -> String {
        switch error {
        case .busy: return "\(cliName)가 로그인을 갱신하는 중입니다. 잠시 뒤 다시 시도하세요."
        case .cancelled: return "전환을 취소했습니다."
        case .verificationFailed: return "전환한 로그인을 확인하지 못해 원래대로 되돌렸습니다."
        case .rollbackFailed: return "전환한 로그인을 확인하지 못했고 되돌리지도 못했습니다. \(cliName)에 다시 로그인하세요."
        case .recoveryPending: return "로그인 상태는 확인했지만 완료 기록의 저장을 확인하지 못했습니다. 다음 실행에서 다시 확인합니다."
        case .runningAppsNotTerminated: return "실행 중인 \(cliName)를 종료하지 못했습니다. 직접 종료한 뒤 다시 시도하세요."
        case .runningAppsStarted: return "그사이 \(cliName)가 실행됐습니다. 다시 시도하세요."
        case .unavailable, .writeFailed: return "전환하지 못했습니다. 로그인은 바뀌지 않았습니다."
        case .ownerUnverified: return "계정을 확인하지 못해 전환하지 않았습니다. 네트워크 연결을 확인한 뒤 다시 시도하세요."
        case .ownerMismatch:
            return "이 폴더의 로그인 토큰이 다른 계정의 것이라 전환하지 않았습니다. 그 폴더에서 \(cliName)에 다시 로그인하세요."
        }
    }

    /// 앱이 바꾼 기본 로그인이 나중에 다른 계정으로 돌아가 있으면 한 번 알린다.
    private func detectRevertedSwitch(in discovered: [PopoverService: [UsageAccount]]) {
        for provider in activeProviders {
            let service = provider.service
            guard let expected = preferences[service].expectedDefault,
                let current = discovered[service]?.first(where: \.isDefaultLogin)?.identity,
                expected.isKnownDifferent(from: current)
            else { continue }
            preferences[service].expectedDefault = nil
            let message =
                "\(service.displayName) 기본 로그인이 \(expected.email ?? "전환한") 계정에서 \(current.email ?? "다른") 계정으로 바뀌었습니다."
            revertedSwitch[service] = message
            notifyAccountChange("기본 로그인이 바뀌었습니다", message)
        }
    }

    func dismissRevertNotice(_ service: PopoverService) { revertedSwitch[service] = nil }
}
