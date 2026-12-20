import Combine
import Foundation

/// 여러 계정 목록과 조회 결과. 메뉴바와 팝오버 큰 카드는 메뉴바 계정 하나를 쓰고, 이 컨트롤러는
/// 나머지 계정을 주기적으로 조회해 팝오버의 계정 줄과 설정의 계정 목록에 준다.
/// 서비스마다 다른 일은 `UsageAccountProvider`가 하고, 여기에는 서비스 분기가 없다.
@MainActor
final class UsageAccountsController: ObservableObject {
    static let refreshInterval: TimeInterval = 300
    private static let comparisonConcurrencyLimit = 2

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

    enum ManagedClaudeLoginStep: Equatable {
        case intro, waiting, verifying, confirm(UsageAccountIdentity), failed(String, offerInstallation: Bool = false)
    }

    @Published private(set) var managedClaudeLoginStep: ManagedClaudeLoginStep?
    @Published private(set) var managedClaudeLoginBusy = false
    private var managedClaudeLoginTask: Task<Void, Never>?
    private var pendingManagedClaudeLogin: UsageAccountFetchBinding?
    private var activeManagedClaudeLoginDirectory: URL?
    private var managedClaudeReconnect: UsageAccount?
    private var disconnectingManagedClaude: Set<String> = []

    var onWebReconnect: ((UsageAccount) -> Void)?
    var onManagedClaudeReconnect: ((UsageAccount) -> Void)?
    var onManagedClaudeConnected: (() -> Void)?
    var onEnterManagedClaudeDisplay: (() -> Void)?
    var onManagedClaudeSelectionChanged: (() -> Void)?
    var onSelectedManagedClaudeUsage: ((ClaudeUsageResponse, RuntimeProviderFetchMetadata) -> Void)?

    func beginManagedClaudeLogin(reconnecting account: UsageAccount? = nil) {
        guard managedClaudeLoginStep == nil, !isStopped else { return }
        managedClaudeReconnect = account
        managedClaudeLoginStep = .intro
    }

    var managedClaudeReconnectIdentity: UsageAccountIdentity? { managedClaudeReconnect?.identity }

    func launchManagedClaudeLogin() {
        guard managedClaudeLoginTask == nil, managedClaudeLoginStep != nil, pendingManagedClaudeLogin == nil,
            let provider = provider(for: .claude) as? ClaudeUsageAccountProvider
        else { return }
        managedClaudeLoginStep = .waiting
        managedClaudeLoginBusy = true
        managedClaudeLoginTask = Task { [weak self] in
            guard let self else { return }
            defer {
                managedClaudeLoginTask = nil
                managedClaudeLoginBusy = false
            }
            let directory: URL
            do {
                directory = try provider.prepareManagedLoginDirectory()
            } catch {
                if managedClaudeLoginStep != nil, !Task.isCancelled {
                    managedClaudeLoginStep = .failed("계정 연결을 시작하지 못했습니다.")
                }
                return
            }
            activeManagedClaudeLoginDirectory = directory
            let outcome = await ClaudeCodeCLI.loginInBrowser(configDirectory: directory) {
                self.registerManagedClaudeLoginAttempt(directory)
            }
            let step: ManagedClaudeLoginStep
            switch outcome {
            case .authenticated(let status):
                do {
                    let binding = try await provider.verifyManagedLogin(at: directory, email: status.email)
                    let candidate = binding.account
                    var updated = preferences
                    updated.retiringManagedClaudeLogins[directory.path] = candidate.identity
                    _ = commitPreferences(updated, intent: .automatic)
                    if let target = managedClaudeReconnect, target.identity.mergeKey != candidate.identity.mergeKey {
                        step = .failed(
                            "다른 계정이나 조직으로 로그인했습니다. \(target.identity.organizationName ?? target.identity.email ?? "기존 계정")으로 다시 로그인하세요."
                        )
                    } else if managedClaudeReconnect == nil,
                        preferences.managedClaudeLogins.values.contains(where: {
                            $0.mergeKey == candidate.identity.mergeKey
                        })
                    {
                        step = .failed("이미 연결된 조직입니다. 브라우저에서 다른 조직이나 계정을 선택하세요.")
                    } else {
                        try Task.checkCancellation()
                        guard managedClaudeLoginStep != nil else { throw CancellationError() }
                        pendingManagedClaudeLogin = binding
                        managedClaudeLoginStep = .confirm(candidate.identity)
                        return
                    }
                } catch UsageAccountFetchError.needsPermission {
                    step = .failed("로그인은 끝났지만 이 Mac에서 계정 정보를 확인하지 못했습니다. 키체인 접근을 확인한 뒤 다시 시도하세요.")
                } catch {
                    step = .failed("로그인한 조직을 확인하지 못했습니다. 브라우저에서 조직을 확인한 뒤 다시 시도하세요.")
                }
            case .executableNotFound:
                step = .failed("계정을 연결하려면 이 Mac에 Claude Code가 필요합니다.", offerInstallation: true)
            case .failed:
                step = .failed("브라우저 로그인을 완료하지 못했습니다. Claude Code를 최신 버전으로 업데이트한 뒤 다시 시도하세요.")
            case .cancelled:
                step = .failed("로그인을 취소했습니다.")
            }
            finishAbandonedManagedClaudeLogin()
            if managedClaudeLoginStep != nil, !Task.isCancelled { managedClaudeLoginStep = step }
        }
    }

    func cancelManagedClaudeLogin() {
        managedClaudeLoginStep = nil
        managedClaudeLoginTask?.cancel()
        managedClaudeReconnect = nil
        if managedClaudeLoginTask == nil { finishAbandonedManagedClaudeLogin() }
    }

    func confirmManagedClaudeLogin() {
        guard managedClaudeLoginTask == nil, let binding = pendingManagedClaudeLogin,
            let provider = provider(for: .claude) as? ClaudeUsageAccountProvider
        else { return }
        managedClaudeLoginStep = .verifying
        managedClaudeLoginBusy = true
        managedClaudeLoginTask = Task { [weak self] in
            guard let self else { return }
            defer {
                managedClaudeLoginTask = nil
                managedClaudeLoginBusy = false
                if Task.isCancelled { finishAbandonedManagedClaudeLogin() }
            }
            do {
                try await provider.validateFetchBinding(binding)
                try Task.checkCancellation()
                guard managedClaudeLoginStep == .verifying else { return }
                commitManagedClaudeLogin(binding.account)
            } catch {
                guard !Task.isCancelled, managedClaudeLoginStep == .verifying else { return }
                finishAbandonedManagedClaudeLogin()
                if managedClaudeLoginStep == .verifying {
                    managedClaudeLoginStep = .failed("확인한 로그인 정보가 바뀌었습니다. 다시 로그인하세요.")
                }
            }
        }
    }

    func commitManagedClaudeLogin(_ candidate: UsageAccountCandidate) {
        guard let owner = candidate.identity.mergeKey else { return }
        let oldLogins = preferences.managedClaudeLogins.filter { $0.value.mergeKey == owner }
        let id = UsageAccount.id(service: .claude, identity: candidate.identity, source: candidate.source)
        let selected = visibleAccounts(for: .claude).first { !isArchived($0) && isMenuBarSelected($0) }
        let shouldSelect = selected == nil || selected?.id == id
        guard !disconnectingManagedClaude.contains(id) else {
            managedClaudeLoginStep = .confirm(candidate.identity)
            return
        }
        guard
            changeUserPreferences({ prefs in
                for (path, identity) in oldLogins {
                    prefs.managedClaudeLogins[path] = nil
                    prefs.retiringManagedClaudeLogins[path] = identity
                }
                prefs.managedClaudeLogins[candidate.source.reference] = candidate.identity
                prefs.retiringManagedClaudeLogins[candidate.source.reference] = nil
                prefs.hidden.remove(id)
                prefs.archived.remove(id)
                prefs[.claude].isMultiAccountEnabled = true
                if shouldSelect {
                    prefs[.claude].menuBarAccountID = id
                    prefs[.claude].isMenuBarAccountChosen = true
                }
            })
        else {
            managedClaudeLoginStep = .confirm(candidate.identity)
            return
        }
        pendingManagedClaudeLogin = nil
        activeManagedClaudeLoginDirectory = nil
        managedClaudeLoginStep = nil
        managedClaudeReconnect = nil
        states[id] = nil
        displayObservations[id] = nil
        claudeDisplayObservations[id] = nil
        successfulBindings[id] = nil
        lastAttempts[id] = nil
        claudeCreditReadings[id] = nil
        ResetCreditSeenStore.replaceClaudeObservationSource(
            accountKey: id, oldReferences: Set(oldLogins.keys), with: candidate.source, defaults: defaults)
        if shouldSelect { claudeSelectionIntentRevision += 1 }
        recordClaudeSelectionChange()
        onManagedClaudeConnected?()
        onChange?()
        Task {
            // Let a started refresh of the replaced slot finish before resetting its retry state or logging out.
            await waitForAccountRefresh(id)
            guard !isStopped, preferences.managedClaudeLogins[candidate.source.reference]?.mergeKey == owner else {
                return
            }
            // Discovery publishes the new binding, so a previous slot's error or throttling cannot follow it.
            await discoverAndWait()
            if managedClaudeSelection?.id == id {
                _ = refreshManagedClaudeSelection(force: true)
            } else if let row = accounts[.claude]?.first(where: { $0.id == id }) {
                refreshManagedClaudeAccount(row)
            }
            await cleanRetiredManagedClaudeLogins()
        }
    }

    @discardableResult
    private static func retireManagedClaudeDirectory(
        _ directory: URL, expectedIdentity: UsageAccountIdentity
    ) async -> Bool {
        guard ClaudeUsageAccountProvider.ownsManagedConfigDirectory(directory) else { return false }
        guard FileManager.default.fileExists(atPath: directory.path) else { return true }
        guard let fingerprint = managedClaudeDirectoryFingerprint(directory) else { return false }
        let slot = ClaudeCodeLoginSlot.folderSlot(directory, configDirectoryValue: directory.path)
        let hasAttemptMarker = hasManagedClaudeAttemptMarker(directory, fingerprint: fingerprint)
        guard expectedIdentity.mergeKey != nil || hasAttemptMarker,
            await ClaudeCodeCLI.logoutManaged(
                configDirectory: directory,
                validateSlot: { status in
                    guard managedClaudeDirectoryFingerprint(directory) == fingerprint else { return false }
                    if let owner = expectedIdentity.mergeKey {
                        let actual = slot.identity()
                        if status.isEmpty(in: directory.path) { return hasAttemptMarker || actual?.mergeKey == owner }
                        guard let actual, actual.mergeKey == owner else { return false }
                        return UsageAccountFetchBinding.matches(expected: .init(email: status.email), observed: actual)
                    }
                    return hasManagedClaudeAttemptMarker(directory, fingerprint: fingerprint)
                }),
            managedClaudeDirectoryFingerprint(directory) == fingerprint
        else { return false }
        do {
            try FileManager.default.trashItem(at: directory, resultingItemURL: nil)
            return true
        } catch { return false }
    }

    private static let managedClaudeAttemptMarkerName = ".claudeusage-login-attempt"

    private static func managedClaudeDirectoryFingerprint(_ directory: URL) -> String? {
        guard ClaudeUsageAccountProvider.ownsManagedConfigDirectory(directory),
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
            attributes[.type] as? FileAttributeType == .typeDirectory,
            let device = attributes[.systemNumber] as? NSNumber,
            let inode = attributes[.systemFileNumber] as? NSNumber
        else { return nil }
        return "\(device)-\(inode)"
    }

    private static func hasManagedClaudeAttemptMarker(_ directory: URL, fingerprint: String) -> Bool {
        let marker = directory.appendingPathComponent(managedClaudeAttemptMarkerName)
        guard
            (try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
                .map({ $0.isRegularFile == true && $0.isSymbolicLink == false }) == true
        else { return false }
        return (try? Data(contentsOf: marker)) == Data(fingerprint.utf8)
    }

    private func registerManagedClaudeLoginAttempt(_ directory: URL) -> Bool {
        guard !isStopped, !Task.isCancelled, managedClaudeLoginStep == .waiting,
            activeManagedClaudeLoginDirectory == directory, preferences.managedClaudeLogins[directory.path] == nil,
            let fingerprint = Self.managedClaudeDirectoryFingerprint(directory)
        else { return false }
        let marker = directory.appendingPathComponent(Self.managedClaudeAttemptMarkerName)
        do {
            try Data(fingerprint.utf8).write(to: marker, options: .withoutOverwriting)
        } catch { return false }
        var updated = preferences
        updated.retiringManagedClaudeLogins[directory.path] = .init()
        return commitPreferences(updated, intent: .automatic).accepted
    }

    private func finishAbandonedManagedClaudeLogin() {
        guard activeManagedClaudeLoginDirectory != nil else { return }
        pendingManagedClaudeLogin = nil
        activeManagedClaudeLoginDirectory = nil
        Task { await cleanRetiredManagedClaudeLogins() }
    }

    private var isCleaningRetiredClaudeLogins = false
    private var needsRetiredClaudeCleanup = false
    private var didScheduleRetiredClaudeLoginRecovery = false

    private func cleanRetiredManagedClaudeLogins() async {
        guard !isStopped else { return }
        guard !isCleaningRetiredClaudeLogins else {
            needsRetiredClaudeCleanup = true
            return
        }
        isCleaningRetiredClaudeLogins = true
        defer { isCleaningRetiredClaudeLogins = false }
        repeat {
            needsRetiredClaudeCleanup = false
            for (path, identity) in preferences.retiringManagedClaudeLogins {
                guard !isStopped, preferences.managedClaudeLogins[path] == nil,
                    activeManagedClaudeLoginDirectory?.path != path
                else { continue }
                if identity.mergeKey != nil {
                    let id = UsageAccount.id(
                        service: .claude, identity: identity, source: .init(role: .directory, reference: path))
                    await waitForAccountRefresh(id)
                }
                guard !isStopped, preferences.managedClaudeLogins[path] == nil,
                    preferences.retiringManagedClaudeLogins[path] == identity
                else { continue }
                if await Self.retireManagedClaudeDirectory(URL(fileURLWithPath: path), expectedIdentity: identity) {
                    var updated = preferences
                    updated.retiringManagedClaudeLogins[path] = nil
                    _ = commitPreferences(updated, intent: .automatic)
                } else {
                    Logger.warning("Claude: an old managed login could not be cleaned")
                }
            }
        } while needsRetiredClaudeCleanup && !isStopped
    }

    func isAppManagedClaude(_ account: UsageAccount) -> Bool { managedClaudeSource(for: account) != nil }

    private func managedClaudeSource(for account: UsageAccount) -> UsageAccountSource? {
        guard account.service == .claude, let owner = account.identity.mergeKey else { return nil }
        return account.sources.first {
            $0.role == .directory && preferences.managedClaudeLogins[$0.reference]?.mergeKey == owner
                && ClaudeUsageAccountProvider.isManagedConfigDirectory($0.reference)
        }
    }

    func disconnectManagedClaude(_ account: UsageAccount) async -> Bool {
        guard let source = managedClaudeSource(for: account), disconnectingManagedClaude.insert(account.id).inserted
        else { return false }
        defer { disconnectingManagedClaude.remove(account.id) }
        let wasSelected = isMenuBarSelected(account)
        let replacement = wasSelected ? replacementForMenuBar(excluding: account) : nil
        let replacementID = replacement.flatMap { self.isAppManagedClaude($0) ? $0.id : nil }
        guard
            changeUserPreferences({ prefs in
                prefs.retiringManagedClaudeLogins[source.reference] = prefs.managedClaudeLogins.removeValue(
                    forKey: source.reference)
                if prefs[.claude].menuBarAccountID == account.id { prefs[.claude].menuBarAccountID = replacementID }
            })
        else { return false }
        claudeCreditReadings[account.id] = nil
        recordClaudeSelectionChange()
        let selectionRevision = claudeSelectionIntentRevision
        await discoverAndWait()
        if wasSelected, claudeSelectionIntentRevision == selectionRevision {
            if let replacement, replacementID == nil,
                let current = accounts[.claude]?.first(where: { $0.id == replacement.id })
            {
                showInMenuBar(current)
            } else if replacement == nil {
                onClaudeDisplaySelection?(nil)
            }
            _ = refreshManagedClaudeSelection(force: false)
        }
        // The app link is already removed. No error in process cleanup may restore it.
        await waitForAccountRefresh(account.id)
        await cleanRetiredManagedClaudeLogins()
        return true
    }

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
        guard let target = reconnectTarget, target.service == .claude else { return }
        if target.identity.mergeKey != nil, isAppManagedClaude(target) || target.isDefaultLogin {
            onManagedClaudeReconnect?(target)
        } else if target.source(.web) != nil {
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
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    private let isAutomaticRefreshEnabled: () -> Bool
    private let now: () -> Date
    private var comparisonTimer: Timer?
    private var scheduledComparisonAt: Date?
    private var comparisonTimerGeneration = 0
    private var isStopped = false
    private var managedLoginDeletionGeneration = 0
    private var managedLoginRecoveryChecked: Set<PopoverService> = []
    private var activeComparisons: [String: (service: PopoverService, source: UsageAccountSource?)] = [:]
    private var requestedComparisons: [String: Bool] = [:]  // Whether the request may confirm the local Claude login.
    private var refreshWaitersByAccount: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var explicitRefreshTasks: [String: Task<Void, Never>] = [:]
    private var interactiveExplicitRefreshes: Set<String> = []
    private var runningExplicitRefreshes: Set<String> = []
    private var selectedClaudeRefreshTasks: [Int: Task<Void, Never>] = [:]
    private var lastAttempts: [String: Date] = [:]
    /// 서버가 기다리라고 한 계정은 이 시각 전에는 다시 조회하지 않는다.
    private var retryNotBefore: [String: Date] = [:]
    private var scopedRetryDeadlines = ServerRetryDeadlines()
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
    // A row may combine multiple login sources. Preserve each verified reading for the display path.
    private var claudeDisplayObservations: [String: [UsageAccountSource: DisplayObservation]] = [:]

    private func saveDisplayObservation(_ observation: DisplayObservation, for account: UsageAccount) {
        displayObservations[account.id] = observation
        if account.service == .claude, let source = observation.metadata.account?.source {
            claudeDisplayObservations[account.id, default: [:]][source] = observation
        }
    }

    private func matchesClaudeObservation(_ observation: DisplayObservation, account: UsageAccount) -> Bool {
        guard let binding = observation.metadata.account, let owner = account.identity.mergeKey else { return false }
        return binding.identity.mergeKey == owner && matchesClaudeCreditSource(binding.source, account: account)
    }

    private func claudeDisplayObservation(
        for account: UsageAccount, preferredSource: UsageAccountSource?, allowOtherSources: Bool,
        now: Date
    ) -> DisplayObservation? {
        let readings = (claudeDisplayObservations[account.id] ?? [:]).values.filter {
            $0.fetchedAt <= now && matchesClaudeObservation($0, account: account)
        }
        if let preferredSource,
            let exact = readings.filter({
                $0.metadata.account?.source == preferredSource
            }).max(by: { $0.fetchedAt < $1.fetchedAt })
        {
            return exact
        }
        guard allowOtherSources else { return nil }
        return readings.max(by: { $0.fetchedAt < $1.fetchedAt })
    }

    private func claudeDisplayState(
        _ observation: DisplayObservation, account: UsageAccount, now: Date, historical: Bool
    ) -> RuntimeProviderState {
        let state = states[account.id]
        var preview = RuntimeProviderState(
            payload: observation.payload, lastUpdated: observation.fetchedAt,
            lastSuccessfulMetadata: observation.metadata)
        let recent =
            state?.fetchedAt == observation.fetchedAt && state?.issue == nil
            && state?.consecutiveFailures == 0 && state?.isExpired(at: now, maxAge: Self.refreshInterval) == false
        preview.cachedAccountObservation = !historical && recent ? .recent : .stale
        return preview
    }
    private var resetCreditObservations: [String: (fetchedAt: Date, summary: ResetCreditSummary?)] = [:]
    private struct ClaudeCreditReading {
        let source: UsageAccountSource
        let date: Date
        let usage: ClaudeUsageResponse?
        let primary: (source: UsageAccountSource, date: Date)?
        let credentialRevision: String?
        let validFor: TimeInterval
    }
    private var claudeCreditReadings: [String: ClaudeCreditReading] = [:]
    private var nextClaudeWebCreditAttempt: [ServerRetryScope: Date] = [:]

    private func matchesClaudeCreditSource(_ source: UsageAccountSource, account: UsageAccount) -> Bool {
        account.identity.mergeKey != nil
            && account.sources.contains {
                $0.role == source.role && $0.reference == source.reference
                    && ($0.organizationID ?? account.identity.organizationID)
                        == (source.organizationID ?? account.identity.organizationID)
            }
    }

    func recordClaudeCreditReading(
        _ candidate: UsageAccountCandidate, payload: RuntimeProviderPayload?, now: Date,
        supplementing primary: (source: UsageAccountSource, date: Date)? = nil, credentialRevision: String? = nil,
        validFor: TimeInterval = UsageAccountsController.refreshInterval, preserveSupplement: Bool = true
    ) {
        guard let owner = candidate.identity.mergeKey,
            let account = accounts[.claude]?.first(where: {
                $0.identity.mergeKey == owner && matchesClaudeCreditSource(candidate.source, account: $0)
            }),
            claudeCreditReadings[account.id].map({ $0.date <= now }) ?? true
        else { return }
        let summary = ResetCreditSummary.observed(payload, now: now)
        // A usage poll without inventory leaves an independently confirmed count and its timestamp intact.
        if preserveSupplement, summary == nil, primary == nil, let credentialRevision,
            let previous = claudeCreditReadings[account.id], previous.primary?.source == candidate.source,
            previous.credentialRevision == credentialRevision
        {
            return
        }
        let usage: ClaudeUsageResponse?
        if summary != nil, case .claude(let response) = payload { usage = response } else { usage = nil }
        claudeCreditReadings[account.id] = .init(
            source: candidate.source, date: now, usage: usage, primary: primary,
            credentialRevision: credentialRevision, validFor: validFor)
        observeResetCredits(
            payload: payload, accountKey: account.id, fetchedAt: now,
            claudeObservation: summary.map {
                .init(source: candidate.source, observedAt: now, count: $0.availableCount)
            })
    }

    func claudeCreditReading(for account: UsageAccount, now: Date)
        -> (current: ResetCreditSummary?, historical: ResetCreditSeenStore.ClaudeObservation?)
    {
        if let reading = claudeCreditReadings[account.id], reading.date <= now,
            now.timeIntervalSince(reading.date) <= reading.validFor,
            matchesClaudeCreditSource(reading.source, account: account),
            isCurrentClaudeCreditPrimary(reading, for: account),
            let current = ResetCreditSummary.claude(reading.usage, now: now)
        {
            return (current, nil)
        }
        return (nil, lastClaudeCreditObservation(for: account, now: now))
    }

    func lastClaudeCreditObservation(for account: UsageAccount, now: Date)
        -> ResetCreditSeenStore.ClaudeObservation?
    {
        guard let observed = ResetCreditSeenStore.lastClaudeObservation(accountKey: account.id, defaults: defaults),
            observed.observedAt <= now, matchesClaudeCreditSource(observed.source, account: account)
        else { return nil }
        return observed
    }

    func claudeCreditReceipt(for account: UsageAccount, summary: ResetCreditSummary?) -> ResetCreditSeenReceipt? {
        guard let summary, summary.availableCount > 0,
            ResetCreditSeenStore.isNew(accountKey: account.id, defaults: defaults)
        else { return nil }
        return ResetCreditSeenStore.receipt(service: .claude, accountKey: account.id, defaults: defaults)
    }

    func freshClaudeCredits(_ candidate: UsageAccountCandidate?, fetchedAt: Date?, now: Date = Date())
        -> (account: UsageAccount, summary: ResetCreditSummary)?
    {
        guard let candidate, let fetchedAt,
            let account = accounts[.claude]?.first(where: {
                $0.identity.mergeKey == candidate.identity.mergeKey
                    && matchesClaudeCreditSource(candidate.source, account: $0)
            }),
            let reading = claudeCreditReadings[account.id],
            let summary = ResetCreditSummary.claude(reading.usage, now: now),
            reading.date <= now, now.timeIntervalSince(reading.date) <= reading.validFor,
            matchesClaudeCreditSource(reading.source, account: account)
        else { return nil }
        let primary = reading.primary ?? (reading.source, reading.date)
        guard primary.source.role == candidate.source.role, primary.source.reference == candidate.source.reference,
            (primary.source.organizationID ?? account.identity.organizationID)
                == (candidate.source.organizationID ?? account.identity.organizationID),
            reading.primary == nil ? primary.date == fetchedAt : primary.date <= fetchedAt,
            isCurrentClaudeCreditPrimary(reading, for: account)
        else { return nil }
        return (account, summary)
    }

    private func isCurrentClaudeCreditPrimary(_ reading: ClaudeCreditReading, for account: UsageAccount) -> Bool {
        guard let primary = reading.primary else { return true }
        guard let accepted = successfulBindings[account.id] else { return false }
        return accepted.account.source == primary.source && accepted.credentialRevision == reading.credentialRevision
            && account.matches(accepted.account) && states[account.id]?.issue == nil
    }

    @discardableResult
    func scheduleClaudeCreditRead(
        usage: ClaudeUsageResponse, binding: UsageAccountFetchBinding, fetchedAt: Date,
        read: ClaudeOAuthResetCreditRead?, isLegacyCurrent: (@MainActor @Sendable () -> Bool)? = nil
    ) -> Task<Void, Never>? {
        guard usage.resetGrants?.availableCount(at: fetchedAt) == nil,
            let account = accounts[.claude]?.first(where: { $0.matches(binding.account) })
        else { return nil }
        let provider = provider(for: .claude) as? ClaudeUsageAccountProvider
        let webSource = isAppManagedClaude(account) ? provider?.webResetCreditSource(for: account) : nil
        guard read != nil || webSource != nil else { return nil }
        return enqueueRefresh { controller in
            let isCurrent: @MainActor @Sendable () -> Bool = {
                guard isLegacyCurrent?() != false else { return false }
                return controller.matchesCurrentClaudeCreditBinding(
                    binding, accountID: account.id, legacy: isLegacyCurrent != nil)
            }
            guard isCurrent() else { return }
            if let read {
                let outcome = await read {
                    guard await isCurrent(), !Task.isCancelled else { return false }
                    if isLegacyCurrent == nil, let provider {
                        do { try await provider.validateFetchBinding(binding) } catch { return false }
                    }
                    return await isCurrent() && !Task.isCancelled
                }
                switch outcome {
                case .skipped:
                    // A queued, throttled or unsent attempt is not a new observation.
                    if controller.claudeCreditReading(for: account, now: Date()).current != nil { return }
                case .unavailable:
                    guard isCurrent(), !Task.isCancelled else { return }
                    if let previous = controller.claudeCreditReadings[account.id], previous.date <= fetchedAt,
                        previous.primary?.source == binding.account.source,
                        previous.credentialRevision == binding.credentialRevision
                    {
                        controller.claudeCreditReadings[account.id] = nil
                        controller.onChange?()
                    }
                case .verified(let grants, let observedAt):
                    if isLegacyCurrent == nil, let provider {
                        do { try await provider.validateFetchBinding(binding) } catch { return }
                    }
                    guard isCurrent(), !Task.isCancelled,
                        controller.claudeCreditReadings[account.id].map({ $0.usage == nil || $0.date <= fetchedAt })
                            ?? true
                    else { return }
                    var enriched = usage
                    enriched.resetGrants = grants
                    controller.recordClaudeCreditReading(
                        binding.account, payload: .claude(enriched), now: observedAt,
                        supplementing: (binding.account.source, fetchedAt),
                        credentialRevision: binding.credentialRevision,
                        validFor: ClaudeOAuthResetCreditLookup.minimumInterval)
                    controller.onChange?()
                    return
                }
            }
            if isCurrent(), let provider, let webSource {
                await controller.refreshManagedClaudeWebCredits(
                    for: account, oauthBinding: binding, webSource: webSource, oauthFetchedAt: fetchedAt,
                    provider: provider)
            }
        }
    }

    private func matchesCurrentClaudeCreditBinding(
        _ binding: UsageAccountFetchBinding, accountID: String, legacy: Bool = false
    ) -> Bool {
        guard !isStopped, !Task.isCancelled, isServiceEnabled(.claude),
            let account = accounts[.claude]?.first(where: { $0.id == accountID && $0.matches(binding.account) }),
            !isArchived(account), !preferences.hidden.contains(accountID),
            let accepted = successfulBindings[accountID], accepted.account.source == binding.account.source,
            accepted.account.identity.mergeKey == binding.account.identity.mergeKey,
            accepted.credentialRevision == binding.credentialRevision, states[accountID]?.issue == nil
        else { return false }
        return legacy || canRefresh(account)
    }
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
        now: @escaping () -> Date = Date.init,
        isServiceEnabled: @escaping (PopoverService) -> Bool
    ) {
        self.providers = providers
        self.defaults = defaults
        self.recoveryCoordinator = recoveryCoordinator
        self.isServiceEnabled = isServiceEnabled
        self.isAutomaticRefreshEnabled = isAutomaticRefreshEnabled
        self.now = now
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
        // A managed Claude selection is refreshed by this controller, along with other visible accounts.
        if account.service == .claude, hasManagedClaudeSelection { return false }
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
        if service == .claude { recordClaudeSelectionChange() }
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
        // Separate CLI and web observations if a managed profile shares the same displayed organization.
        if let managed = managedClaudeSource(for: row), managed != account.source { return }
        // Keep quota and its display payload together for the verified owner.
        states[row.id] = UsageAccountState(usage: usage, fetchedAt: now, attemptedAt: now)
        if service == .claude {
            successfulBindings[row.id] = .init(account: account, credentialRevision: credentialRevision)
        }
        if let payload {
            saveDisplayObservation(
                .init(
                    payload: payload, metadata: metadata ?? .init(account: account), fetchedAt: now,
                    credentialRevision: credentialRevision),
                for: row)
        } else {
            displayObservations[row.id] = nil
        }
    }

    func observeResetCredits(
        payload: RuntimeProviderPayload?, accountKey: String?, fetchedAt: Date?,
        claudeObservation: ResetCreditSeenStore.ClaudeObservation? = nil
    ) {
        guard let accountKey, let fetchedAt,
            resetCreditObservations[accountKey].map({ $0.fetchedAt <= fetchedAt }) ?? true
        else { return }
        let summary = ResetCreditSummary.observed(payload, now: fetchedAt)
        ResetCreditSeenStore.observe(
            summary: summary, count: summary?.availableCount, accountKey: accountKey,
            claudeObservation: claudeObservation, defaults: defaults)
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
        if service == .claude { return await verifiedClaudeDisplay(preview) }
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

    private func verifiedClaudeDisplay(_ preview: RuntimeProviderState?) async -> RuntimeProviderState? {
        guard let candidate = preview?.lastSuccessfulMetadata?.account,
            let row = accounts[.claude]?.first(where: { $0.matches(candidate) }),
            let provider = provider(for: .claude),
            let observation = claudeDisplayObservations[row.id]?[candidate.source],
            let revision = observation.credentialRevision, observation.fetchedAt == preview?.lastSuccessfulAt,
            isMenuBarSelected(row)
        else { return nil }
        do {
            try await provider.validateFetchBinding(.init(account: candidate, credentialRevision: revision))
        } catch {
            // A changed credential makes the old reading historical, without discarding the confirmed owner's history.
            return nil
        }
        guard !Task.isCancelled, let current = accounts[.claude]?.first(where: { $0.matches(candidate) }),
            let rechecked = cachedClaudeDisplayState(for: current),
            rechecked.lastSuccessfulAt == observation.fetchedAt, rechecked.lastSuccessfulMetadata?.account == candidate
        else { return nil }
        return rechecked
    }

    func hasCompleteCachedDisplay(_ preview: RuntimeProviderState) -> Bool {
        guard preview.cachedAccountObservation == .recent, let payload = preview.lastSuccessfulPayload else {
            return false
        }
        let instant = now()
        guard !payload.usageLimits.contains(where: { $0.resetAt.map { $0 <= instant } == true }) else { return false }
        switch payload {
        case .claude(let usage):
            return usage.extraUsage != nil && !usage.hasMalformedExtraUsage && !usage.hasMalformedSessionWindow
                && preview.lastSuccessfulMetadata?.claudeProfileMetadata != nil
        case .codex(let usage):
            guard let credits = usage.resetCredits, let count = credits.availableCountField else { return false }
            return count == 0 || credits.hasCompleteDetails
        }
    }

    func forgetDisplayObservation(for service: PopoverService) {
        guard let selected = accounts[service]?.first(where: isMenuBarSelected) else { return }
        displayObservations[selected.id] = nil
        if service == .claude {
            // Preserve the old reading as history while preventing a rejected login from restoring it as current.
            states[selected.id]?.issue = .loginExpired
        }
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
        let now = Date()
        guard isMenuBarSelected(row), let source,
            let observation = claudeDisplayObservation(
                for: row, preferredSource: source, allowOtherSources: false, now: now)
        else { return nil }
        return claudeDisplayState(observation, account: row, now: now, historical: false)
    }

    func historicalClaudeDisplayState(for row: UsageAccount) -> RuntimeProviderState? {
        let now = Date()
        guard row.service == .claude, isMenuBarSelected(row),
            let observation = claudeDisplayObservation(
                for: row, preferredSource: nil, allowOtherSources: true, now: now)
        else { return nil }
        return claudeDisplayState(observation, account: row, now: now, historical: true)
    }

    /// Publish the quota already read during connection once its saved login and row agree.
    func adoptValidatedClaudeWebUsage(
        reference: String, validation: ClaudeValidatedWebSession, sessionKey: String, observedAt: Date
    ) async {
        guard let organization = validation.identity.organizationID, validation.identity.mergeKey != nil,
            let provider = provider(for: .claude),
            let revision = try? UsageAccountCredentialRevision.web(sessionKey: sessionKey, organizationID: organization)
        else { return }
        await discoverAndWait()
        let candidate = UsageAccountCandidate(
            source: .init(role: .web, reference: reference), identity: validation.identity)
        let binding = UsageAccountFetchBinding(account: candidate, credentialRevision: revision)
        do {
            try await provider.validateFetchBinding(binding)
        } catch {
            return
        }
        guard !isStopped, !Task.isCancelled, isServiceEnabled(.claude),
            let row = accounts[.claude]?.first(where: { $0.matches(candidate) }),
            !preferences.hidden.contains(row.id), !isArchived(row), activeComparisons[row.id] == nil,
            explicitRefreshTasks[row.id] == nil, !runningExplicitRefreshes.contains(row.id),
            [states[row.id]?.attemptedAt, states[row.id]?.fetchedAt, lastAttempts[row.id]]
                .compactMap({ $0 }).allSatisfy({ $0 <= observedAt })
        else { return }
        let payload = RuntimeProviderPayload.claude(validation.usage)
        rememberRuntimeUsage(
            UsageAccountUsage(claude: validation.usage), account: candidate, for: .claude,
            now: observedAt, payload: payload, metadata: .init(accountID: reference, account: candidate),
            credentialRevision: revision)
        successfulBindings[row.id] = binding
        recordClaudeCreditReading(candidate, payload: payload, now: observedAt)
        onChange?()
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
                    await controller.waitForAccountRefresh(account.id)
                guard !Task.isCancelled else { return }
                    controller.lastAttempts[account.id] = nil
                    await controller.refresh(account, preferredWebReference: newReference, requiresExactSource: true)
            }
                controller.scheduleComparisonRefresh()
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
                if isAppManagedClaude(row) { return row.id }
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
            if let self, hasManagedClaudeSelection, managedClaudeSelection == nil {
                onChange?()
            }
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
            if service == .claude { input.managedClaudeLogins = preferences.managedClaudeLogins }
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
        recordClaudeSelectionChange()
        if isAutomaticRefreshEnabled(), let selected = managedClaudeSelection, states[selected.id]?.attemptedAt == nil {
            _ = refreshManagedClaudeSelection(force: false)
        }
        if !didScheduleRetiredClaudeLoginRecovery, provider(for: .claude) is ClaudeUsageAccountProvider {
            didScheduleRetiredClaudeLoginRecovery = true
            if !preferences.retiringManagedClaudeLogins.isEmpty { Task { await cleanRetiredManagedClaudeLogins() } }
        }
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
            if service == .claude {
                claudeDisplayObservations = Dictionary(
                    uniqueKeysWithValues: rows.compactMap { row in
                        guard let prior = claudeDisplayObservations[row.id] else { return nil }
                        return (row.id, prior.filter { matchesClaudeObservation($0.value, account: row) })
                    })
            }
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

    var hasManagedClaudeSelection: Bool { preferences[.claude].menuBarAccountID != nil }

    private struct ClaudeSelection: Equatable {
        let accountID: String?
        let managed: Bool
        let reference: String?
    }

    private var claudeSelection: ClaudeSelection?
    private var claudeSelectionRevision = 0
    private var claudeSelectionIntentRevision = 0
    private var claudeAccountSelectionRevisions: [String: Int] = [:]

    private func recordClaudeSelectionChange() {
        let next: ClaudeSelection
        if let id = preferences[.claude].menuBarAccountID {
            let reference = preferences.managedClaudeLogins.first { path, identity in
                UsageAccount.id(
                    service: .claude, identity: identity, source: .init(role: .directory, reference: path)) == id
            }?.key
            next = .init(accountID: id, managed: true, reference: reference)
        } else {
            let provider = provider(for: .claude)
            let row = accounts[.claude]?.first { provider?.isRuntime($0) == true }
            next = .init(accountID: row?.id, managed: false, reference: provider?.menuBar?.currentTarget)
        }
        guard claudeSelection != next else { return }
        let previous = claudeSelection
        claudeSelection = next
        claudeSelectionRevision += 1
        for id in [previous?.accountID, next.accountID].compactMap({ $0 }) {
            claudeAccountSelectionRevisions[id] = claudeSelectionRevision
        }
        if next.managed, previous?.managed != true { onEnterManagedClaudeDisplay?() }
        if next.managed || previous?.managed == true { onManagedClaudeSelectionChanged?() }
    }

    var managedClaudeSelection: UsageAccount? {
        guard let id = preferences[.claude].menuBarAccountID else { return nil }
        return accounts[.claude]?.first { $0.id == id && isAppManagedClaude($0) }
    }

    func managedClaudeSnapshot() -> RuntimeProviderSnapshot? {
        guard hasManagedClaudeSelection else { return nil }
        let account = managedClaudeSelection
        let state = account.flatMap { states[$0.id] }
        let isLoading = account.map { isManagedClaudeRefreshPending(for: $0.id) } ?? (discoveryTask != nil)
        let now = Date()
        let selectedSource = account.flatMap(managedClaudeSource)
        let cached = account.flatMap { row -> RuntimeProviderState? in
            guard
                let observation = claudeDisplayObservation(
                    for: row, preferredSource: selectedSource, allowOtherSources: true, now: now)
            else { return nil }
            return claudeDisplayState(
                observation, account: row, now: now,
                historical: observation.metadata.account?.source != selectedSource)
        }
        let issue: APIError? =
            switch state?.issue {
            case .loginExpired: .claudeCodeReauthenticationRequired
            case .manualRefreshRequired: .networkError("이 계정의 사용량을 다시 확인하세요.")
            case .needsPermission: .permissionDenied("해당 계정의 키체인 접근을 확인하세요.")
            case .executableNotFound: .claudeCodeExecutableNotFound
            case nil:
                if account == nil && discoveryTask == nil {
                    .claudeCodeCredentialUnavailable
                } else if state.map({ $0.consecutiveFailures > 0 }) == true {
                    .networkError("사용량을 다시 확인하는 중입니다.")
                } else {
                    nil
                }
            }
        let nextAllowed = account.flatMap { row in
            [serverRetryDeadline(for: retryScope(for: row)), retryNotBefore[row.id]].compactMap { $0 }.max()
        }
        let overage = cached?.claudeUsage?.extraUsage
        return RuntimeProviderSnapshot(
            service: .claude, payload: cached?.lastSuccessfulPayload, error: issue, isLoading: isLoading,
            lastUpdated: cached?.lastSuccessfulAt, nextRefreshAllowedAt: nextAllowed,
            credentialState: state?.issue == .loginExpired ? .refreshable : .usable,
            isDetected: true, canAttemptRefresh: true, hasAuthError: state?.issue == .loginExpired,
            lastSuccessfulMetadata: cached?.lastSuccessfulMetadata,
            claudeOverage: overage, claudeOverageUpdatedAt: overage == nil ? nil : cached?.lastSuccessfulAt,
            claudeOverageIsStale: cached?.cachedAccountObservation == .stale,
            consecutiveFailures: state?.consecutiveFailures ?? 0,
            cachedAccountObservation: cached?.cachedAccountObservation,
            isClaudeDisplayPreviewUnverified: cached != nil
                && cached?.lastSuccessfulMetadata?.account?.source != selectedSource)
    }

    private func isManagedClaudeRefreshPending(for id: String) -> Bool {
        selectedClaudeRefreshTasks[claudeSelectionRevision] != nil || explicitRefreshTasks[id] != nil
            || runningExplicitRefreshes.contains(id)
    }

    @discardableResult
    func refreshManagedClaudeSelection(force: Bool, interactive: Bool = false, userInitiated: Bool = false)
        -> Task<Void, Never>?
    {
        guard !isStopped, let account = managedClaudeSelection else { return nil }
        if userInitiated || interactive { return refreshManagedClaudeAccount(account, interactive: interactive) }
        let now = Date()
        guard canRefresh(account), isRetryAllowed(account, now: now),
            force
                || (states[account.id]?.issue != .loginExpired
                    && (lastAttempts[account.id].map {
                        now.timeIntervalSince($0) >= AdaptiveRefreshPolicy.minimumInterval - 1
                    } ?? true)),
            selectedClaudeRefreshTasks[claudeSelectionRevision] == nil
        else { return nil }
        let revision = claudeSelectionRevision
        let task = enqueueRefresh { controller in
            defer {
                controller.selectedClaudeRefreshTasks[revision] = nil
                controller.scheduleComparisonRefresh()
                if controller.claudeSelectionRevision == revision { controller.onChange?() }
            }
            await controller.waitForAccountRefresh(account.id)
            guard !Task.isCancelled, controller.claudeSelectionRevision == revision,
                controller.explicitRefreshTasks[account.id] == nil
            else { return }
            await controller.refresh(account, selectedClaudeRevision: revision)
        }
        selectedClaudeRefreshTasks[revision] = task
        onChange?()
        return task
    }

    @discardableResult
    func refreshManagedClaudeAccount(_ account: UsageAccount, interactive: Bool = false) -> Task<Void, Never>? {
        guard isAppManagedClaude(account) else { return nil }
        return enqueueExplicitRefresh(account, interactive: interactive)
    }

    func isMenuBarSelected(_ account: UsageAccount) -> Bool {
        if account.service == .claude, let id = preferences[.claude].menuBarAccountID { return account.id == id }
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
        if isAppManagedClaude(account) { return managedClaudeSelection?.id != account.id }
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
        if isAppManagedClaude(account) {
            guard
                changeUserPreferences({
                    $0[.claude].menuBarAccountID = account.id
                    $0[.claude].isMenuBarAccountChosen = true
                    $0.hidden.remove(account.id)
                    $0.archived.remove(account.id)
                })
            else { return }
            claudeSelectionIntentRevision += 1
            recordClaudeSelectionChange()
            let hasCurrentReading = managedClaudeSnapshot()?.cachedAccountObservation == .recent
            if refreshManagedClaudeSelection(force: !hasCurrentReading) == nil { onChange?() }
            return
        }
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
        guard let destination = accounts[account.service]?.first(where: { $0.id == account.id }),
            let provider = provider(for: account.service), let policy = provider.menuBar,
            let target = policy.target(for: destination)
        else { return }
        let wasManaged = account.service == .claude && hasManagedClaudeSelection
        let saveSelection: (inout UsageAccountPreferences) -> Void = {
            $0[account.service].isMenuBarAccountChosen = true
            if account.service == .claude { $0[.claude].menuBarAccountID = nil }
            $0.hidden.remove(account.id)
            $0.archived.remove(account.id)
        }
        if !wasManaged, !changeUserPreferences(saveSelection) { return }
        // The provider's login route also includes the Claude organization. Verify it while the managed
        // selection can still serve its last verified reading if activation is rejected.
        let changesLegacyTarget = !provider.isRuntime(destination)
        if changesLegacyTarget {
            scheduledMenuBarTarget[account.service] = target
            policy.show(target)
            guard provider.isRuntime(destination) else {
                if !wasManaged { recordClaudeSelectionChange() }
                scheduledMenuBarTarget[account.service] = nil
                preferenceSaveError = "메뉴바에 표시할 계정을 바꾸지 못했습니다."
                rediscover()
                return
            }
        }
        if wasManaged, !changeUserPreferences(saveSelection) { return }
        if changesLegacyTarget { runtimeAccounts[.claude] = nil }
        if account.service == .claude {
            claudeSelectionIntentRevision += 1
            recordClaudeSelectionChange()
        }
        if changesLegacyTarget || wasManaged { onClaudeDisplaySelection?(destination) }
        onChange?()
    }

    /// 메뉴바 계정을 숨기면 다음 계정이 메뉴바로 온다. 대신할 계정이 없으면 숨길 수 없다.
    func canHide(_ account: UsageAccount) -> Bool {
        guard isRuntime(account) || isMenuBarSelected(account) else { return true }
        return replacementForMenuBar(excluding: account) != nil
    }

    private func replacementForMenuBar(excluding account: UsageAccount) -> UsageAccount? {
        if account.service == .codex {
            return visibleAccounts(for: .codex).first { $0.id != account.id && canShowInMenuBar($0) }
        }
        let visible = visibleAccounts(for: account.service).filter { $0.id != account.id }
        return visible.first(where: { isAppManagedClaude($0) && !isArchived($0) })
            ?? provider(for: account.service)?.menuBar?.replacement(among: visible)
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
        comparisonTimer?.invalidate()
        comparisonTimer = nil
        scheduledComparisonAt = nil
        comparisonTimerGeneration += 1
        cancelManagedClaudeLogin()
        refreshTasks.values.forEach { $0.cancel() }
        discoveryTask?.cancel()
        activeComparisons.removeAll()
        requestedComparisons.removeAll()
        explicitRefreshTasks.removeAll()
        interactiveExplicitRefreshes.removeAll()
        runningExplicitRefreshes.removeAll()
        selectedClaudeRefreshTasks.removeAll()
    }

    func refreshIfNeeded(force: Bool = false, service: PopoverService? = nil) {
        guard !isStopped else { return }
        let instant = now()
        if force {
            for account in comparisonCandidates where service == nil || account.service == service {
                if !isComparisonPending(account), isRetryAllowed(account, now: instant) {
                    if service != nil, let fetchedAt = states[account.id]?.fetchedAt,
                        instant.timeIntervalSince(fetchedAt) < AdaptiveRefreshPolicy.manualRefreshQuietPeriod
                    {
                        continue
                    }
                    requestedComparisons[account.id] =
                        service != nil && isAppManagedClaude(account)
                        && states[account.id]?.issue == .manualRefreshRequired
                }
            }
        }
        let requestedIDs = Set(requestedComparisons.keys)
        let due = readyComparisonCandidates(at: instant).filter { $0.date <= instant }.sorted { lhs, rhs in
            let lhsRequested = requestedIDs.contains(lhs.account.id)
            let rhsRequested = requestedIDs.contains(rhs.account.id)
            return lhsRequested == rhsRequested ? lhs.date < rhs.date : lhsRequested
        }
        for (account, _) in due {
            guard activeComparisons.count < Self.comparisonConcurrencyLimit else { break }
            guard !sharesActiveComparisonSource(account) else { continue }
            let interactive = requestedComparisons.removeValue(forKey: account.id)
            activeComparisons[account.id] = (account.service, comparisonSource(for: account))
            enqueueRefresh { controller in
                defer {
                    controller.activeComparisons[account.id] = nil
                    controller.scheduleComparisonRefresh()
                    controller.onChange?()
                }
                guard let current = controller.accounts[account.service]?.first(where: { $0.id == account.id }),
                    current.sources == account.sources, controller.canRefreshComparison(current),
                    interactive != nil || controller.isAutomaticRefreshEnabled()
                else { return }
                await controller.refresh(current, interactive: interactive == true, requiresExactSource: true)
            }
        }
        scheduleComparisonRefresh()
        if force || !due.isEmpty { onChange?() }
    }

    func scheduleComparisonRefresh() {
        let eligible =
            isStopped || activeComparisons.count >= Self.comparisonConcurrencyLimit
            ? [] : readyComparisonCandidates(at: now())
        let next = eligible.map(\.date).min()
        guard next != scheduledComparisonAt else { return }
        comparisonTimer?.invalidate()
        comparisonTimer = nil
        scheduledComparisonAt = next
        comparisonTimerGeneration += 1
        guard let next else { return }
        let generation = comparisonTimerGeneration
        let timer = Timer(fire: max(next, now()), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.comparisonTimerGeneration == generation else { return }
                self.comparisonTimer = nil
                self.scheduledComparisonAt = nil
                self.refreshIfNeeded()
            }
        }
        comparisonTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var comparisonCandidates: [UsageAccount] {
        activeProviders.flatMap { accounts[$0.service] ?? [] }.filter(canRefreshComparison)
    }

    func canRefreshComparison(_ account: UsageAccount) -> Bool {
        canRefresh(account) && !isMenuBarSelected(account)
    }

    func isComparisonPending(_ account: UsageAccount) -> Bool {
        activeComparisons[account.id] != nil || requestedComparisons[account.id] != nil
            || explicitRefreshTasks[account.id] != nil || refreshWaitersByAccount[account.id] != nil
    }

    private func comparisonSource(for account: UsageAccount) -> UsageAccountSource? {
        if account.service == .codex { return account.source(.defaultLogin) ?? account.source(.directory) }
        return managedClaudeSource(for: account) ?? account.source(.web) ?? account.source(.directory)
            ?? account.source(.defaultLogin)
    }

    private func sharesActiveComparisonSource(_ account: UsageAccount) -> Bool {
        guard let source = comparisonSource(for: account) else { return false }
        return activeComparisons.values.contains { active in
            active.service == account.service && active.source?.reference == source.reference
                && (active.source?.role == .web) == (source.role == .web)
        }
    }

    private func readyComparisonCandidates(at instant: Date) -> [(account: UsageAccount, date: Date)] {
        let candidates = comparisonCandidates
        let ids = Set(candidates.map(\.id))
        requestedComparisons = requestedComparisons.filter { ids.contains($0.key) }
        return candidates.compactMap { account in
            let requested = requestedComparisons[account.id] != nil
            guard (requested || isAutomaticRefreshEnabled()), activeComparisons[account.id] == nil,
                explicitRefreshTasks[account.id] == nil, refreshWaitersByAccount[account.id] == nil,
                !sharesActiveComparisonSource(account)
            else { return nil }
            let state = states[account.id]
            let lastAttempt = [lastAttempts[account.id], state?.attemptedAt].compactMap { $0 }.max()
            let latest = [lastAttempt, state?.fetchedAt].compactMap { $0 }.max()
            let periodic = latest?.addingTimeInterval(Self.refreshInterval) ?? .distantPast
            let resetDates =
                cachedComparisonPayload(for: account)?.usageLimits.compactMap(\.resetAt)
                ?? state?.usage?.resetDates ?? []
            // A request starting after the grace period consumes that reset even if the server echoes it.
            let reset = AdaptiveRefreshPolicy.nextResetFollowUp(
                resetDates: resetDates, now: lastAttempt ?? state?.fetchedAt ?? .distantPast)
            let due = requested ? Date.distantPast : min(periodic, reset ?? .distantFuture)
            return (account, max(due, comparisonRetryAt(for: account, now: instant) ?? .distantPast))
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
            if let source = managedClaudeSource(for: account) {
                return .claudeCode(source: source.reference, identity: account.identity)
            }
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

    func comparisonRetryAt(for account: UsageAccount, now: Date) -> Date? {
        if let scope = retryScope(for: account) {
            return [scope, scope.claudeWebLoginFallback].compactMap { $0 }
                .compactMap { scopedRetryDeadlines.deadline(for: $0, now: now) }.max()
        }
        return retryNotBefore[account.id].flatMap { $0 > now ? $0 : nil }
    }

    private func isRetryAllowed(_ account: UsageAccount, now: Date) -> Bool {
        comparisonRetryAt(for: account, now: now) == nil
    }

    func grantPermission(for account: UsageAccount) {
        enqueueExplicitRefresh(account, interactive: true)
    }

    func refresh(soon account: UsageAccount) {
        if managedClaudeSelection?.id == account.id {
            _ = refreshManagedClaudeSelection(force: true)
            return
        }
        guard !isStopped, canRefreshComparison(account), !isComparisonPending(account),
            isRetryAllowed(account, now: now())
        else { return }
        requestedComparisons[account.id] = false
        refreshIfNeeded()
    }

    /// 설정에서 다시 확인한 CLI 로그인 한 행만 조회한다.
    func recheckCLILogin(_ account: UsageAccount) {
        enqueueExplicitRefresh(account, isCLIRecheck: true)
    }

    @discardableResult
    private func enqueueExplicitRefresh(_ account: UsageAccount, interactive: Bool = false, isCLIRecheck: Bool = false)
        -> Task<Void, Never>?
    {
        guard !isStopped, canRefresh(account, isCLIRecheck: isCLIRecheck), isRetryAllowed(account, now: now())
        else { return nil }
        if let pending = explicitRefreshTasks[account.id] {
            if interactive, !runningExplicitRefreshes.contains(account.id) {
                interactiveExplicitRefreshes.insert(account.id)
            }
            return pending
        }
        if interactive { interactiveExplicitRefreshes.insert(account.id) }
        let selectedRevision = managedClaudeSelection?.id == account.id ? claudeSelectionRevision : nil
        let expectedManagedSource = managedClaudeSource(for: account)
        let task = enqueueRefresh { controller in
            defer {
                controller.explicitRefreshTasks[account.id] = nil
                controller.interactiveExplicitRefreshes.remove(account.id)
                controller.runningExplicitRefreshes.remove(account.id)
                controller.scheduleComparisonRefresh()
                controller.onChange?()
            }
            await controller.waitForAccountRefresh(account.id)
            guard !Task.isCancelled else { return }
            controller.runningExplicitRefreshes.insert(account.id)
            let interactive = controller.interactiveExplicitRefreshes.remove(account.id) != nil
            let currentSelectionRevision =
                selectedRevision == controller.claudeSelectionRevision ? selectedRevision : nil
            await controller.refresh(
                account, isCLIRecheck: isCLIRecheck, interactive: interactive,
                selectedClaudeRevision: currentSelectionRevision, requiresExactSource: true,
                expectedManagedSource: expectedManagedSource)
        }
        explicitRefreshTasks[account.id] = task
        onChange?()
        return task
    }

    private func waitForAccountRefresh(_ id: String) async {
        while refreshWaitersByAccount[id] != nil, !Task.isCancelled {
            await withCheckedContinuation { refreshWaitersByAccount[id]?.append($0) }
        }
    }

    @discardableResult
    private func enqueueRefresh(_ operation: @escaping @MainActor (UsageAccountsController) async -> Void)
        -> Task<Void, Never>?
    {
        guard !isStopped else { return nil }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.refreshTasks[id] = nil }
            guard !self.isStopped, !Task.isCancelled else { return }
            await operation(self)
        }
        refreshTasks[id] = task
        return task
    }

    private func refresh(
        _ queuedAccount: UsageAccount, preferredWebReference: String? = nil, isCLIRecheck: Bool = false,
        interactive: Bool = false, selectedClaudeRevision: Int? = nil, requiresExactSource: Bool = false,
        expectedManagedSource: UsageAccountSource? = nil
    ) async {
        guard !isStopped, !Task.isCancelled,
            let provider = provider(for: queuedAccount.service),
            let account = accounts[queuedAccount.service]?.first(where: { $0.id == queuedAccount.id }),
            canRefresh(account, isCLIRecheck: isCLIRecheck),
            !isCLIRecheck || account == queuedAccount,
            !requiresExactSource
                || (expectedManagedSource.map { managedClaudeSource(for: account) == $0 }
                    ?? (account.sources == queuedAccount.sources)),
            refreshWaitersByAccount[account.id] == nil
        else { return }
        refreshWaitersByAccount[account.id] = []
        defer { refreshWaitersByAccount.removeValue(forKey: account.id)?.forEach { $0.resume() } }
        var queryAccount = account
        let managedSource = preferredWebReference == nil ? managedClaudeSource(for: account) : nil
        if let managedSource { queryAccount.sources = [managedSource] }
        if let preferredWebReference,
            let preferred = account.sources.first(where: {
                $0.role == .web && $0.reference == preferredWebReference
            })
        {
            queryAccount.sources = [preferred] + account.sources.filter { $0 != preferred }
        }
        guard isRetryAllowed(queryAccount, now: now()) else { return }
        let queriedClaudeSource =
            account.service == .claude
            ? queryAccount.source(.web) ?? queryAccount.source(.directory) ?? queryAccount.source(.defaultLogin)
            : nil
        let previousFetchedAt = states[account.id]?.fetchedAt
        let selectionRevision = claudeAccountSelectionRevisions[account.id]
        func mayPublish() -> Bool {
            guard !Task.isCancelled else { return false }
            if account.service == .claude, claudeAccountSelectionRevisions[account.id] != selectionRevision {
                return false
            }
            return states[account.id]?.fetchedAt == previousFetchedAt
        }
        var state = states[account.id] ?? UsageAccountState()
        state.attemptedAt = now()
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
            guard mayPublish() else { return }
            if let managedSource, managedClaudeSource(for: account) != managedSource { return }
            guard account.sources.contains(result.binding.account.source) else {
                invalidateObservation(
                    for: account.id, previouslyFetchedAt: previousFetchedAt, claudeSource: queriedClaudeSource)
                rediscover()
                return
            }
            try await provider.validateFetchBinding(result.binding)
            guard mayPublish() else { return }
            guard let current = currentAccount(for: account, binding: result.binding) else {
                invalidateObservation(
                    for: account.id, previouslyFetchedAt: previousFetchedAt, claudeSource: queriedClaudeSource)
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
                invalidateObservation(
                    for: account.id, previouslyFetchedAt: previousFetchedAt, claudeSource: queriedClaudeSource)
                rememberLearnedIdentity(result)
                rediscover()
                return
            }
            let destination =
                current.identity.mergeKey == nil
                ? adoptObservedAccount(result.binding.account, replacing: current) : current
            guard canRefresh(destination, isCLIRecheck: isCLIRecheck) else { return }
            state.usage = result.usage
            let fetchedAt = now()
            state.fetchedAt = fetchedAt
            let candidate = result.binding.account
            let accountID =
                candidate.source.role == .web ? candidate.source.reference : candidate.identity.organizationID
            let metadata = RuntimeProviderFetchMetadata(accountID: accountID, account: candidate)
                .withClaudeProfileMetadata(result.claudeProfileMetadata)
            if let payload = result.displayPayload, result.binding.account.identity.mergeKey != nil {
                saveDisplayObservation(
                    .init(
                        payload: payload, metadata: metadata,
                        fetchedAt: fetchedAt,
                        credentialRevision: result.binding.credentialRevision),
                    for: destination)
            } else {
                displayObservations[destination.id] = nil
            }
            if result.binding.account.identity.mergeKey != nil {
                if account.service == .claude {
                    recordClaudeCreditReading(
                        result.binding.account, payload: result.displayPayload, now: fetchedAt,
                        credentialRevision: result.binding.credentialRevision)
                } else {
                    observeResetCredits(
                        payload: result.displayPayload, accountKey: destination.id, fetchedAt: fetchedAt)
                }
            }
            state.consecutiveFailures = 0
            state.issue = nil
            successfulBindings[destination.id] = result.binding
            states[destination.id] = state
            if let selectedClaudeRevision, selectedClaudeRevision == claudeSelectionRevision,
                managedClaudeSelection?.id == destination.id, result.binding.account.source == managedSource,
                case .claude(let usage) = result.displayPayload
            {
                onSelectedManagedClaudeUsage?(usage, metadata)
            }
            let learned = rememberLearnedIdentity(result)
            onChange?()
            if learned { rediscover() }
            if case .claude(let usage) = result.displayPayload, result.binding.account.source.role != .web {
                scheduleClaudeCreditRead(
                    usage: usage, binding: result.binding, fetchedAt: fetchedAt,
                    read: result.readClaudeOAuthResetCredits)
            }
            return
        } catch UsageAccountFetchError.accountChanged {
            guard mayPublish(), managedSource == nil || managedClaudeSource(for: account) == managedSource else {
                return
            }
            invalidateObservation(
                for: account.id, previouslyFetchedAt: previousFetchedAt, claudeSource: queriedClaudeSource)
            rediscover()
            return
        } catch is ClaudeWebUsageDeferred {
            return
        } catch UsageAccountFetchError.loginExpired {
            state.issue = .loginExpired
        } catch UsageAccountFetchError.manualRefreshRequired {
            state.issue = .manualRefreshRequired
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
            if let retryAfter, !Task.isCancelled { recordRetryAfter(retryAfter, for: queryAccount, now: now()) }
        } catch is CancellationError {
            return
        } catch {
            state.consecutiveFailures += 1
            state.issue = nil
        }
        guard mayPublish(), let current = accounts[account.service]?.first(where: { $0.id == account.id }),
            current.identity == account.identity, current.sources == account.sources,
            canRefresh(current, isCLIRecheck: isCLIRecheck)
        else { return }
        if let managedSource, managedClaudeSource(for: account) != managedSource { return }
        if state.issue == nil, states[account.id]?.issue == .loginExpired {
            state.issue = .loginExpired
        }
        if account.service == .claude,
            let source = queryAccount.source(.web) ?? queryAccount.source(.directory)
                ?? queryAccount.source(.defaultLogin), let attemptedAt = state.attemptedAt
        {
            recordClaudeCreditReading(.init(source: source, identity: current.identity), payload: nil, now: attemptedAt)
        }
        if state.issue != nil, !isAppManagedClaude(account) { displayObservations[account.id] = nil }
        states[account.id] = state
        onChange?()
    }

    func refreshManagedClaudeWebCredits(
        for account: UsageAccount, oauthBinding: UsageAccountFetchBinding, webSource: UsageAccountSource,
        oauthFetchedAt: Date, provider: ClaudeUsageAccountProvider
    ) async {
        guard let organization = account.identity.organizationID, let oauthProvider = self.provider(for: .claude),
            let owner = account.identity.mergeKey, oauthBinding.account.identity.mergeKey == owner
        else { return }
        let scope = ServerRetryScope.claudeWeb(reference: webSource.reference, organization: organization)
        let isCurrent: @MainActor @Sendable () -> Bool = { [self] in
            guard self.matchesCurrentClaudeCreditBinding(oauthBinding, accountID: account.id),
                let current = self.accounts[.claude]?.first(where: { $0.id == account.id }),
                current.identity.mergeKey == owner, current.sources.contains(webSource),
                self.managedClaudeSource(for: current) == oauthBinding.account.source,
                self.claudeCreditReadings[account.id].map({ $0.usage == nil || $0.date <= oauthFetchedAt }) ?? true
            else { return false }
            return true
        }
        let now = Date()
        nextClaudeWebCreditAttempt = nextClaudeWebCreditAttempt.filter { $0.value > now }
        guard isCurrent(), serverRetryDeadline(for: scope) == nil, nextClaudeWebCreditAttempt[scope] == nil else {
            return
        }
        nextClaudeWebCreditAttempt[scope] = now.addingTimeInterval(3 * Self.refreshInterval)
        do {
            guard
                let web = try await provider.fetchWebResetCredits(
                    for: account, source: webSource,
                    beforeUsageRequest: {
                        guard isCurrent() else { throw CancellationError() }
                        if let deadline = self.serverRetryDeadline(for: scope) {
                            throw ClaudeWebUsageDeferred(deadline: deadline, scope: scope)
                        }
                    })
            else { return }
            let payload = RuntimeProviderPayload.claude(web.usage)
            let observedAt = Date()
            guard ResetCreditSummary.observed(payload, now: observedAt) != nil else { return }
            try await oauthProvider.validateFetchBinding(oauthBinding)
            guard isCurrent(), provider.isCurrentWebResetCreditBinding(web.binding) else { return }
            recordClaudeCreditReading(
                web.binding.account, payload: payload, now: observedAt,
                supplementing: (oauthBinding.account.source, oauthFetchedAt),
                credentialRevision: oauthBinding.credentialRevision, validFor: 3 * Self.refreshInterval)
            onChange?()
        } catch let rejected as ClaudeWebResetCreditRateLimit {
            if !isStopped, let retryAfter = rejected.rateLimit.retryAfter,
                provider.isCurrentWebResetCreditBinding(rejected.binding)
            {
                recordServerRetry(
                    retryAfter,
                    for: .claudeWeb(reference: webSource.reference, organization: rejected.rateLimit.organizationID),
                    now: rejected.receivedAt)
            }
        } catch {
            // The OAuth quota and previous credit history survive an optional web failure.
        }
    }

    private func canRefresh(_ account: UsageAccount, isCLIRecheck: Bool = false) -> Bool {
        let isEnabled =
            isCLIRecheck
            ? !account.sources.isEmpty && account.sources.allSatisfy { $0.role != .web }
            : preferences[account.service].isMultiAccountEnabled || isAppManagedClaude(account)
                || (account.service == .claude && hasManagedClaudeSelection)
        return isEnabled && isServiceEnabled(account.service) && !disconnectingManagedClaude.contains(account.id)
            && !preferences.hidden.contains(account.id) && !preferences.archived.contains(account.id)
            && !isRuntime(account)
    }

    private func invalidateObservation(
        for id: String, previouslyFetchedAt: Date?, claudeSource: UsageAccountSource? = nil
    ) {
        // The selected-account path can publish a newer observation while the comparison read is suspended.
        guard states[id]?.fetchedAt == previouslyFetchedAt else { return }
        states[id] = nil
        successfulBindings[id] = nil
        displayObservations[id] = nil
        if let claudeSource {
            claudeDisplayObservations[id]?[claudeSource] = nil
            claudeCreditReadings[id] = nil
        }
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
        if hidden, isRuntime(account) || isMenuBarSelected(account) {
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
        if archived, isAppManagedClaude(account), isMenuBarSelected(account) {
            if let replacement = replacementForMenuBar(excluding: account) {
                showInMenuBar(replacement)
            } else {
                _ = changeUserPreferences { $0[.claude].menuBarAccountID = nil }
            }
        }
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
