import Foundation

nonisolated struct ClaudeWebResetCreditRateLimit: Error {
    let rateLimit: ClaudeWebUsageRateLimit
    let binding: UsageAccountFetchBinding
    let receivedAt: Date
}

/// Claude 계정: 기본 Claude Code 로그인, 다른 폴더(CLAUDE_CONFIG_DIR)의 Claude Code 로그인, 앱에 저장된 웹 로그인.
/// 메뉴바에는 기본 Claude Code 로그인이나 웹 로그인을 올릴 수 있다.
@MainActor
final class ClaudeUsageAccountProvider: UsageAccountProvider, UsageAccountMenuBarPolicy {
    let service = PopoverService.claude
    let cliName = "Claude Code"
    let configDirectoryVariable = "CLAUDE_CONFIG_DIR"
    let addMethods: [UsageAccountAddMethod] = [.claudeCodeLogin, .browserImport, .inAppLogin, .sessionKey, .folder]
    let managedDirectoryRoot: URL? = nil
    var menuBar: (any UsageAccountMenuBarPolicy)? { self }

    private let store: ClaudeAccountStore
    private let keychain: ClaudeCodeKeychain
    private let loadSessionKey: @Sendable (String) throws -> String?
    private let readStoredSessionKey: @Sendable (String) throws -> String?
    private let session: URLSession
    private let cliRefresher: ClaudeCodeCredentialReader.CLIRefresher
    private let tokenOwner: ClaudeCodeFolderKeychain.TokenOwner

    init(
        store: ClaudeAccountStore = .shared, keychain: ClaudeCodeKeychain = .system,
        session: URLSession = .shared,
        cliRefresher: @escaping ClaudeCodeCredentialReader.CLIRefresher = {
            await ClaudeCodeCLI.refreshLogin(configDirectoryValue: $0)
        },
        tokenOwner: ClaudeCodeFolderKeychain.TokenOwner? = nil,
        loadSessionKey: (@Sendable (String) throws -> String?)? = nil
    ) {
        self.store = store
        self.keychain = keychain
        self.session = session
        self.loadSessionKey = loadSessionKey ?? { try KeychainManager.shared.readSessionKey(for: $0) }
        self.readStoredSessionKey =
            loadSessionKey ?? {
                try KeychainManager.shared.readSessionKey(for: $0, bypassCache: true)
            }
        self.cliRefresher = cliRefresher
        self.tokenOwner = tokenOwner ?? ClaudeWebUsageFetcher.cachedOAuthOwner(session: session)
    }

    /// 폴더 로그인의 실제 Keychain 항목을 찾는다. 다른 폴더의 항목은 후보에서 뺀다.
    nonisolated static func folderSlot(
        _ path: String, keychain: ClaudeCodeKeychain, tokenOwner: ClaudeCodeFolderKeychain.TokenOwner
    ) async -> ClaudeCodeLoginSlot {
        let directory = URL(fileURLWithPath: path)
        if isManagedConfigDirectory(path) { return .folderSlot(directory, configDirectoryValue: path) }
        let others = siblingConfigDirectories().filter {
            $0.standardizedFileURL.path != directory.standardizedFileURL.path
        }
        return await ClaudeCodeFolderKeychain.resolve(
            directory, excluding: others, keychain: keychain, tokenOwner: tokenOwner)
    }

    var storedWebLogins: [ClaudeAccount] { store.accounts().filter(\.isWebSession) }

    func restoreAutomaticOrganization(for reference: String, expectedOrganizationID: String) -> Bool {
        store.restoreAutomaticOrganization(for: reference, expectedOrganizationID: expectedOrganizationID)
    }

    func discoveryInput(directories: [String], knownIdentities: [String: UsageAccountIdentity])
        -> UsageAccountDiscoveryInput
    {
        let stored = store.accounts()
        let webLogins = stored.filter { $0.kind == .webSession }.map { account in
            UsageAccountWebLogin(
                id: account.id,
                identity: store.trackedOrganization(account.userSelectedPreferredOrganizationID, for: account.id)
                    ?? knownIdentities[account.id]
                    ?? UsageAccountIdentity(
                        email: account.identity.email, organizationName: account.identity.organizationName))
        }
        return UsageAccountDiscoveryInput(
            directories: directories, webLogins: webLogins,
            hasRegisteredDefaultLogin: stored.contains { $0.kind == .claudeCodeExternal })
    }

    nonisolated func candidates(_ input: UsageAccountDiscoveryInput) async -> [UsageAccountCandidate] {
        var result: [UsageAccountCandidate] = []
        let defaultSlot = ClaudeCodeLoginSlot.defaultSlot()
        if let identity = defaultSlot.identity() {
            var isLoggedIn = input.hasRegisteredDefaultLogin
            if !isLoggedIn { isLoggedIn = await ClaudeCodeLoginDetector.hasLogin() }
            if isLoggedIn {
                result.append(
                    .init(
                        source: .init(role: .defaultLogin, reference: defaultSlot.configDirectory.path),
                        identity: identity))
            }
        }
        result += Self.webCandidates(input)
        for (path, identity) in input.managedClaudeLogins.sorted(by: { $0.key < $1.key })
        where Self.isManagedConfigDirectory(path) && identity.mergeKey != nil {
            result.append(.init(source: .init(role: .directory, reference: path), identity: identity))
        }
        let folders = Self.siblingConfigDirectories().map(\.path) + input.directories
        var seen: Set<String> = []
        for path in folders where seen.insert(path).inserted && !Self.isManagedConfigDirectory(path) {
            guard let identity = ClaudeCodeLoginSlot.folderSlot(URL(fileURLWithPath: path)).identity() else { continue }
            result.append(.init(source: .init(role: .directory, reference: path), identity: identity))
        }
        return result
    }

    nonisolated static func webCandidates(_ input: UsageAccountDiscoveryInput) -> [UsageAccountCandidate] {
        var result: [UsageAccountCandidate] = []
        for login in input.webLogins {
            result.append(.init(source: .init(role: .web, reference: login.id), identity: login.identity))
            let tracked = input.trackedClaudeOrganizations[login.id] ?? [:]
            for organization in tracked.keys.sorted() {
                guard let identity = tracked[organization], identity.mergeKey != nil,
                    identity.organizationID == organization,
                    login.identity.accountID == nil || login.identity.accountID == identity.accountID
                else { continue }
                result.append(
                    .init(
                        source: .init(role: .web, reference: login.id, organizationID: organization), identity: identity
                    ))
            }
        }
        return result
    }

    /// `~/.claude-이름`처럼 기본 폴더 옆에 둔 CLAUDE_CONFIG_DIR 폴더
    nonisolated static func siblingConfigDirectories(home: URL = FileManager.default.realHomeDirectory) -> [URL] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(
                at: home, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
        return entries.filter { url in
            let name = url.lastPathComponent
            return (name.hasPrefix(".claude-") || name.hasPrefix(".claude_"))
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        .sorted { $0.path < $1.path }
    }

    func badgeHelp(for role: UsageAccountSource.Role) -> String {
        switch role {
        case .defaultLogin: return "기본 Claude Code 로그인"
        case .directory: return "다른 폴더의 Claude Code 로그인"
        case .web: return "앱에 저장된 웹 로그인"
        }
    }

    func isRuntime(_ account: UsageAccount) -> Bool {
        guard let current = store.activeAccount() else { return false }
        if current.kind == .claudeCodeExternal { return account.isDefaultLogin }
        guard account.sources.contains(where: { $0.role == .web && $0.reference == current.id }) else { return false }
        if let selected = store.trackedOrganization(current.userSelectedPreferredOrganizationID, for: current.id) {
            return account.identity.mergeKey == selected.mergeKey
        }
        return account.sources.contains(.init(role: .web, reference: current.id))
    }

    nonisolated static func webRecoveryReference(in account: UsageAccount, activeAccountID: String?) -> String? {
        if activeAccountID == ClaudeAccountStore.claudeCodeExternalAccountID, account.isDefaultLogin { return nil }
        let sources = account.sources.filter { $0.role == .web }
        return sources.first(where: { $0.reference == activeAccountID })?.reference ?? sources.first?.reference
    }

    nonisolated static func runtimeAccount(
        provenance: ClaudeFetchProvenance, validatedIdentity: UsageAccountIdentity?,
        resolvedOrganizationID: String?, knownIdentities: [String: UsageAccountIdentity]
    ) -> UsageAccountCandidate? {
        switch provenance.source {
        case .oauth, .messagesHeaderFallback:
            return UsageAccountCandidate(
                source: .init(role: .defaultLogin, reference: ClaudeCodeLoginSlot.defaultSlot().configDirectory.path),
                identity: validatedIdentity ?? UsageAccountIdentity())
        case .webSession:
            guard let reference = provenance.accountID else { return nil }
            let identity: UsageAccountIdentity
            if let validatedIdentity, validatedIdentity.mergeKey != nil,
                validatedIdentity.organizationID == resolvedOrganizationID
            {
                identity = validatedIdentity
            } else if let known = knownIdentities[reference], let organization = resolvedOrganizationID,
                known.organizationID == organization
            {
                identity = known
            } else {
                identity = UsageAccountIdentity(
                    organizationID: resolvedOrganizationID, organizationName: validatedIdentity?.organizationName)
            }
            return UsageAccountCandidate(source: .init(role: .web, reference: reference), identity: identity)
        }
    }

    func runtimeUsage(from snapshot: RuntimeProviderSnapshot) -> UsageAccountUsage? {
        snapshot.claudeUsage.map(UsageAccountUsage.init(claude:))
    }

    func availableOrganizations(for reference: String) async throws -> [UsageAccountIdentity] {
        guard store.accounts().contains(where: { $0.id == reference && $0.isWebSession }) else {
            throw UsageAccountFetchError.accountChanged
        }
        let readKey = readStoredSessionKey
        let storedKey = await Task.detached(priority: .userInitiated) { try? readKey(reference) }.value
        try Task.checkCancellation()
        guard let key = storedKey, !key.isEmpty,
            ClaudeAccountStore.webSessionAccountID(fingerprint: ClaudeAccountStore.fingerprint(for: key)) == reference
        else {
            Logger.warning("Claude web organizations: stored credential unavailable")
            throw ClaudeOrganizationListIssue.credentialUnavailable
        }
        let snapshot = try await ClaudeWebAccountClient.membershipSnapshot(
            sessionKey: key, verifiedOwner: store.verifiedWebIdentity(for: reference, sessionKey: key),
            runner: { [session] in try await session.data(for: $0) })
        let currentKey = await Task.detached(priority: .userInitiated) { try? readKey(reference) }.value
        try Task.checkCancellation()
        guard store.accounts().contains(where: { $0.id == reference && $0.isWebSession }),
            currentKey == key
        else { throw UsageAccountFetchError.accountChanged }
        guard snapshot.accountID != nil else {
            Logger.warning("Claude web organizations: account identifier unavailable")
            throw ClaudeOrganizationListIssue.ownerUnavailable
        }
        var seen: Set<String> = []
        return snapshot.organizations.compactMap { org in
            seen.insert(org.id).inserted ? snapshot.identity(organizationID: org.id) : nil
        }
    }

    func explicitUsageOrganization(for source: UsageAccountSource) -> String? {
        source.organizationID
            ?? store.accounts().first { $0.id == source.reference }?.userSelectedPreferredOrganizationID
    }

    private func usageOrganization(for source: UsageAccountSource) -> String? {
        explicitUsageOrganization(for: source)
            ?? store.accounts().first { $0.id == source.reference }?.identity.organizationID
    }

    func webResetCreditSource(for account: UsageAccount) -> UsageAccountSource? {
        guard let organization = account.identity.organizationID else { return nil }
        return account.sources.first { $0.role == .web && usageOrganization(for: $0) == organization }
    }

    func fetchWebResetCredits(
        for account: UsageAccount, source: UsageAccountSource,
        beforeUsageRequest: @escaping @MainActor @Sendable () throws -> Void
    ) async throws -> (binding: UsageAccountFetchBinding, usage: ClaudeUsageResponse)? {
        guard source.role == .web, account.sources.contains(source),
            let organization = account.identity.organizationID, account.identity.mergeKey != nil,
            usageOrganization(for: source) == organization, let key = try? readStoredSessionKey(source.reference),
            let verified = store.verifiedWebIdentity(for: source.reference, sessionKey: key),
            verified.accountID == account.identity.accountID
        else { return nil }
        let revision = try UsageAccountCredentialRevision.web(sessionKey: key, organizationID: organization)
        let binding = UsageAccountFetchBinding(
            account: .init(source: source, identity: account.identity), credentialRevision: revision)
        let result: ClaudeWebUsageFetcher.Result
        do {
            result = try await ClaudeWebUsageFetcher.fetch(
                sessionKey: key, organizationID: organization, requiredOwner: account.identity,
                verifiedSessionOwner: verified, session: session, reportsRateLimitOrganization: true,
                allowsOrganizationFallback: false,
                beforeUsageRequest: { [weak self] _ in
                    guard let self else { throw CancellationError() }
                    try await self.authorizeWebResetCredits(binding, beforeUsageRequest: beforeUsageRequest)
                })
        } catch let limited as ClaudeWebUsageRateLimit {
            throw ClaudeWebResetCreditRateLimit(rateLimit: limited, binding: binding, receivedAt: Date())
        }
        guard result.identity.mergeKey == account.identity.mergeKey, isCurrentWebResetCreditBinding(binding) else {
            return nil
        }
        return (binding, result.usage)
    }

    private func authorizeWebResetCredits(
        _ binding: UsageAccountFetchBinding, beforeUsageRequest: @MainActor @Sendable () throws -> Void
    ) throws {
        try Task.checkCancellation()
        guard isCurrentWebResetCreditBinding(binding) else { throw UsageAccountFetchError.accountChanged }
        try beforeUsageRequest()
    }

    func isCurrentWebResetCreditBinding(_ binding: UsageAccountFetchBinding) -> Bool {
        let source = binding.account.source
        let identity = binding.account.identity
        guard source.role == .web, identity.mergeKey != nil, let organization = identity.organizationID,
            usageOrganization(for: source) == organization,
            let key = try? readStoredSessionKey(source.reference),
            store.verifiedWebIdentity(for: source.reference, sessionKey: key)?.accountID == identity.accountID,
            let revision = try? UsageAccountCredentialRevision.web(sessionKey: key, organizationID: organization)
        else { return false }
        return binding.credentialRevision == revision
    }

    func fetchUsage(for account: UsageAccount, interactive: Bool) async throws -> UsageAccountFetchResult {
        try await fetchUsage(for: account, interactive: interactive, beforeWebUsageRequest: { _ in })
    }

    func fetchUsage(
        for account: UsageAccount, interactive: Bool,
        beforeWebUsageRequest: @escaping @MainActor @Sendable (String) throws -> Void
    ) async throws -> UsageAccountFetchResult {
        if let web = account.source(.web) {
            guard let sessionKey = try loadSessionKey(web.reference) else {
                throw UsageAccountFetchError.loginExpired
            }
            let organization = usageOrganization(for: web)
            let explicitOrganization = explicitUsageOrganization(for: web)
            if let explicitOrganization, let capturedOrganization = account.identity.organizationID,
                explicitOrganization != capturedOrganization
            {
                throw UsageAccountFetchError.accountChanged
            }
            let stored = store.accounts().first { $0.id == web.reference }
            let requiredOwner =
                web.organizationID == nil
                ? store.trackedOrganization(stored?.userSelectedPreferredOrganizationID, for: web.reference)
                : account.identity
            let result: ClaudeWebUsageFetcher.Result
            do {
                result = try await ClaudeWebUsageFetcher.fetch(
                    sessionKey: sessionKey, organizationID: organization, requiredOwner: requiredOwner,
                    verifiedSessionOwner: store.verifiedWebIdentity(for: web.reference, sessionKey: sessionKey),
                    session: session, reportsRateLimitOrganization: true,
                    allowsOrganizationFallback: explicitOrganization == nil,
                    beforeUsageRequest: { [weak self] resolvedOrganization in
                        guard let self else { throw CancellationError() }
                        try await self.authorizeWebUsage(
                            for: web, sessionKey: sessionKey, organization: organization,
                            explicitOrganization: explicitOrganization, resolvedOrganization: resolvedOrganization,
                            authorize: beforeWebUsageRequest)
                    })
            } catch UsageAccountFetchError.loginExpired {
                try Task.checkCancellation()
                if let currentKey = try readStoredSessionKey(web.reference), currentKey != sessionKey {
                    throw UsageAccountFetchError.accountChanged
                }
                throw UsageAccountFetchError.loginExpired
            }
            let binding = UsageAccountFetchBinding(
                account: .init(source: web, identity: result.identity),
                credentialRevision: try UsageAccountCredentialRevision.web(
                    sessionKey: sessionKey, organizationID: organization))
            guard explicitUsageOrganization(for: web) == explicitOrganization else {
                throw UsageAccountFetchError.accountChanged
            }
            try await validateFetchBinding(binding)
            return UsageAccountFetchResult(
                usage: UsageAccountUsage(claude: result.usage), binding: binding, displayPayload: .claude(result.usage),
                learnedIdentity: web.organizationID == nil ? (web.reference, result.identity) : nil)
        }
        let source: UsageAccountSource
        let folder: String?
        if let directory = account.source(.directory) {
            source = directory
            folder = directory.reference
        } else if let defaultLogin = account.source(.defaultLogin) {
            source = defaultLogin
            folder = nil
        } else {
            throw UsageAccountFetchError.unavailable
        }
        if let folder, Self.isManagedConfigDirectory(folder),
            !Self.ownsManagedConfigDirectory(URL(fileURLWithPath: folder))
        {
            throw UsageAccountFetchError.accountChanged
        }
        let keychain = self.keychain
        let session = self.session
        let refresher = cliRefresher
        let tokenOwner = self.tokenOwner
        let task = Task.detached(priority: .utility) {
            let slot: ClaudeCodeLoginSlot =
                if let folder {
                    await Self.folderSlot(folder, keychain: keychain, tokenOwner: tokenOwner)
                } else {
                    .defaultSlot()
                }
            return try await Self.fetchOwnedClaudeCodeUsage(
                slot: slot, interactive: interactive, expectedIdentity: account.identity,
                keychain: keychain, session: session, cliRefresher: refresher,
                appManaged: folder.map { Self.isManagedConfigDirectory($0) } ?? false)
        }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        return UsageAccountFetchResult(
            usage: UsageAccountUsage(claude: result.usage),
            binding: .init(
                account: .init(source: source, identity: result.identity),
                credentialRevision: result.credentialRevision), displayPayload: .claude(result.usage),
            readClaudeOAuthResetCredits: result.readResetCredits, claudeProfileMetadata: result.profileMetadata)
    }

    private func authorizeWebUsage(
        for source: UsageAccountSource, sessionKey: String, organization: String?, explicitOrganization: String?,
        resolvedOrganization: String, authorize: @MainActor @Sendable (String) throws -> Void
    ) throws {
        try Task.checkCancellation()
        guard store.accounts().contains(where: { $0.id == source.reference }),
            try loadSessionKey(source.reference) == sessionKey,
            usageOrganization(for: source) == organization,
            explicitUsageOrganization(for: source) == explicitOrganization
        else { throw UsageAccountFetchError.accountChanged }
        try authorize(resolvedOrganization)
    }

    func validateFetchBinding(_ binding: UsageAccountFetchBinding) async throws {
        try Task.checkCancellation()
        let source = binding.account.source
        let revision: String
        if source.role == .web {
            guard let stored = store.accounts().first(where: { $0.id == source.reference }),
                let sessionKey = try loadSessionKey(source.reference)
            else { throw UsageAccountFetchError.accountChanged }
            revision = try UsageAccountCredentialRevision.web(
                sessionKey: sessionKey,
                organizationID: source.organizationID ?? stored.userSelectedPreferredOrganizationID
                    ?? stored.identity.organizationID)
        } else {
            let keychain = self.keychain
            let tokenOwner = self.tokenOwner
            let isDefault = source.role == .defaultLogin
            let reference = source.reference
            let appManaged = !isDefault && Self.isManagedConfigDirectory(reference)
            if appManaged, !Self.ownsManagedConfigDirectory(URL(fileURLWithPath: reference)) {
                throw UsageAccountFetchError.accountChanged
            }
            revision = try await Task.detached(priority: .utility) {
                let slot =
                    isDefault
                    ? ClaudeCodeLoginSlot.defaultSlot()
                    : await Self.folderSlot(reference, keychain: keychain, tokenOwner: tokenOwner)
                guard
                    case .credential(let credential) = await slot.currentCredential(
                        interactive: false, keychain: keychain)
                else { throw UsageAccountFetchError.accountChanged }
                let currentRevision =
                    try binding.credentialRevision?.hasPrefix("oauth-access:") == true
                    ? "oauth-access:" + ClaudeAccountStore.fingerprint(for: credential.accessToken)
                    : UsageAccountCredentialRevision.claude(credential)
                if credential.isExpired {
                    guard currentRevision == binding.credentialRevision else {
                        throw UsageAccountFetchError.accountChanged
                    }
                    throw appManaged ? UsageAccountFetchError.manualRefreshRequired : .loginExpired
                }
                return currentRevision
            }.value
        }
        try Task.checkCancellation()
        guard binding.credentialRevision == revision else { throw UsageAccountFetchError.accountChanged }
    }

    nonisolated struct CredentialUsage: Sendable {
        let usage: ClaudeUsageResponse
        let identity: UsageAccountIdentity
        let credentialRevision: String
        var readResetCredits: ClaudeOAuthResetCreditRead? = nil
        var profileMetadata: ClaudeProfileMetadata? = nil
    }

    nonisolated static func fetchOwnedClaudeCodeUsage(
        slot: ClaudeCodeLoginSlot, interactive: Bool, expectedIdentity: UsageAccountIdentity = .init(),
        keychain: ClaudeCodeKeychain = .system, session: URLSession = .shared,
        cliRefresher: ClaudeCodeCredentialReader.CLIRefresher = {
            await ClaudeCodeCLI.refreshLogin(configDirectoryValue: $0)
        }, recoveryCoordinator: CredentialRecoveryCoordinator? = nil, appManaged: Bool = false
    ) async throws -> CredentialUsage {
        var credential = try Self.credential(
            from: await slot.currentCredential(interactive: interactive, keychain: keychain))
        try Task.checkCancellation()
        let originalAccessToken = credential.accessToken
        var didRefresh = false
        if credential.isExpired {
            // Unattended CLI runs can open a Keychain prompt; keep the old reading until an explicit refresh.
            guard !appManaged || interactive else { throw UsageAccountFetchError.manualRefreshRequired }
            credential = try await refreshClaudeCodeCredential(
                credential, slot: slot, keychain: keychain, cliRefresher: cliRefresher,
                recoveryCoordinator: recoveryCoordinator, appManaged: appManaged)
            didRefresh = true
        }

        let result: ClaudeWebUsageFetcher.Result
        do {
            result = try await ClaudeWebUsageFetcher.fetchOAuthUsageWithOwner(
                accessToken: credential.accessToken, expectedIdentity: expectedIdentity, session: session)
        } catch UsageAccountFetchError.loginExpired where appManaged {
            // A rejected short-lived access credential alone does not establish that sign-in expired.
            if didRefresh {
                throw credential.accessToken != originalAccessToken
                    ? UsageAccountFetchError.loginExpired : .manualRefreshRequired
            }
            guard interactive else { throw UsageAccountFetchError.manualRefreshRequired }
            let replacement = try await refreshClaudeCodeCredential(
                credential, slot: slot, keychain: keychain, cliRefresher: cliRefresher,
                recoveryCoordinator: recoveryCoordinator, appManaged: true)
            guard replacement.accessToken != credential.accessToken else {
                throw UsageAccountFetchError.manualRefreshRequired
            }
            credential = replacement
            result = try await ClaudeWebUsageFetcher.fetchOAuthUsageWithOwner(
                accessToken: credential.accessToken, expectedIdentity: expectedIdentity, session: session)
        }
        let revision = try UsageAccountCredentialRevision.claude(credential)
        guard case .credential(let current) = await slot.currentCredential(interactive: false, keychain: keychain),
            try UsageAccountCredentialRevision.claude(current) == revision
        else { throw UsageAccountFetchError.accountChanged }
        try Task.checkCancellation()
        return CredentialUsage(
            usage: result.usage, identity: result.identity, credentialRevision: revision,
            readResetCredits: result.readResetCredits, profileMetadata: result.profileMetadata)
    }

    private nonisolated static func credential(from read: ClaudeCodeLoginSlot.CredentialRead) throws
        -> ClaudeCodeOAuthCredential
    {
        switch read {
        case .credential(let value): return value
        case .needsPermission: throw UsageAccountFetchError.needsPermission
        case .missing: throw UsageAccountFetchError.loginExpired
        }
    }

    private nonisolated static func refreshClaudeCodeCredential(
        _ previous: ClaudeCodeOAuthCredential, slot: ClaudeCodeLoginSlot, keychain: ClaudeCodeKeychain,
        cliRefresher: ClaudeCodeCredentialReader.CLIRefresher,
        recoveryCoordinator: CredentialRecoveryCoordinator?, appManaged: Bool
    ) async throws -> ClaudeCodeOAuthCredential {
        let unavailable = appManaged ? UsageAccountFetchError.manualRefreshRequired : .unavailable
        guard slot.canRunCLI else { throw unavailable }
        let recovery = recoveryCoordinator ?? CredentialRecoveryCoordinator.operationDefault(keychain: keychain)
        guard await recovery.canRefreshCLIGeneration(previous) else { throw UsageAccountFetchError.loginExpired }
        try Task.checkCancellation()
        switch await cliRefresher(slot.cliConfigDirectoryValue) {
        case .refreshed:
            let current = try credential(from: await slot.currentCredential(interactive: false, keychain: keychain))
            guard !current.isExpired else { throw unavailable }
            return current
        case .notLoggedIn: throw UsageAccountFetchError.loginExpired
        case .executableNotFound: throw UsageAccountFetchError.executableNotFound
        case .unavailable: throw unavailable
        }
    }

    /// 바꾼 뒤 Claude Code로 이메일을 확인하므로 이메일과 Claude Code가 모두 있어야 한다.
    func canSwitch(to account: UsageAccount) -> Bool {
        !account.isDefaultLogin
            && account.source(.directory).map { !Self.isManagedConfigDirectory($0.reference) } == true
            && account.identity.email != nil
            && ClaudeCodeCLI.executable() != nil
    }

    func switchPlan(for account: UsageAccount, name: String) -> UsageAccountSwitchPlan {
        UsageAccountSwitchPlan(
            message: "\(name) 계정으로 기본 Claude Code 로그인을 전환합니다. 지금 로그인은 그 계정이 있던 폴더로 옮깁니다.",
            confirmTitle: "전환", terminatesRunningApps: false)
    }

    func switchDefault(to account: UsageAccount, plan: UsageAccountSwitchPlan) async throws {
        guard let directory = account.source(.directory) else { throw AccountSwitchError.unavailable }
        let reference = directory.reference
        let expectedIdentity = account.identity
        let keychain = self.keychain
        let refresher = cliRefresher
        let tokenOwner = self.tokenOwner
        // 잠금을 기다리는 동안 main을 막지 않는다.
        try await Task.detached(priority: .userInitiated) {
            let folder = await Self.folderSlot(reference, keychain: keychain, tokenOwner: tokenOwner)
            try await ClaudeAccountSwitcher.switchDefault(
                to: folder, expectedIdentity: expectedIdentity, keychain: keychain, refresher: refresher,
                tokenOwner: tokenOwner)
        }.value
    }

    // MARK: - 메뉴바

    var currentTarget: String? { store.state().activeAccountID }

    func target(for account: UsageAccount) -> String? {
        let ids = targets(of: account)
        if let current = currentTarget, ids.contains(current) { return current }
        return ids.first(where: isClaudeAppLogin) ?? ids.first
    }

    func show(_ target: String) {
        if let separator = target.firstIndex(of: "#") {
            store.activateTrackedOrganization(
                String(target[target.index(after: separator)...]), for: String(target[..<separator]))
        } else {
            if target == ClaudeAccountStore.claudeCodeExternalAccountID,
                !store.accounts().contains(where: { $0.id == target })
            {
                guard store.canUseAccountID(target) else { return }
                store.upsertClaudeCodeExternalAccount(setActiveIfMissing: false)
            }
            store.setActiveAccountID(target)
        }
    }

    /// Claude 앱 로그인을 먼저 메뉴바에 두고, 기본 Claude Code 로그인이 다른 계정이면 한 번 묻는다.
    func defaultChoice(among visible: [UsageAccount]) -> UsageAccountMenuBarDefault? {
        guard let claudeApp = visible.first(where: { targets(of: $0).contains(where: isClaudeAppLogin) }) else {
            return nil
        }
        let claudeCode = visible.first { $0.id != claudeApp.id && $0.isDefaultLogin }
        return UsageAccountMenuBarDefault(
            preferred: .init(account: claudeApp, origin: "Claude 앱"),
            alternative: claudeCode.map { .init(account: $0, origin: "Claude Code") })
    }

    /// Claude 앱 로그인, 기본 Claude Code 로그인, 나머지 웹 로그인 순
    func replacement(among visible: [UsageAccount]) -> UsageAccount? {
        let eligible = visible.filter { !isRuntime($0) && target(for: $0) != nil }
        return eligible.first { targets(of: $0).contains(where: isClaudeAppLogin) }
            ?? eligible.first(where: \.isDefaultLogin)
            ?? eligible.first
    }

    private func targets(of account: UsageAccount) -> [String] {
        account.sources.compactMap { source in
            switch source.role {
            case .defaultLogin: return ClaudeAccountStore.claudeCodeExternalAccountID
            case .web:
                // Runtime routing only. Stored session references are the existing web-<fingerprint> IDs.
                if let organization = source.organizationID { return source.reference + "#" + organization }
                if let organization = account.identity.organizationID,
                    let stored = store.accounts().first(where: { $0.id == source.reference }),
                    let preferred = stored.userSelectedPreferredOrganizationID, preferred != organization,
                    store.trackedOrganization(organization, for: source.reference)?.mergeKey
                        == account.identity.mergeKey,
                    account.identity.mergeKey != nil
                {
                    // The store has switched, but discovery may still have the former representative row.
                    return source.reference + "#" + organization
                }
                return source.reference
            case .directory: return nil
            }
        }
    }

    private func isClaudeAppLogin(_ target: String) -> Bool {
        store.accounts().contains {
            $0.id == target && $0.kind == .webSession && $0.browserFamily == .claudeApp
        }
    }
}

extension ClaudeUsageAccountProvider {
    nonisolated static func isManagedConfigDirectory(
        _ path: String, root: URL = AppStoragePaths.claudeAccountsDirectory()
    ) -> Bool {
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        return directory.path == path && directory.deletingLastPathComponent().path == root.standardizedFileURL.path
            && UUID(uuidString: directory.lastPathComponent) != nil
    }

    nonisolated static func ownsManagedConfigDirectory(_ directory: URL) -> Bool {
        guard isManagedConfigDirectory(directory.path) else { return false }
        let root = directory.deletingLastPathComponent()
        return root.resolvingSymlinksInPath().path == root.path
            && directory.resolvingSymlinksInPath().path == directory.path
    }

    func prepareManagedLoginDirectory() throws -> URL {
        let root = AppStoragePaths.claudeAccountsDirectory().standardizedFileURL
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw UsageAccountFetchError.unavailable
        }
        return root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func verifyManagedLogin(at directory: URL, email: String?) async throws -> UsageAccountFetchBinding {
        guard Self.ownsManagedConfigDirectory(directory) else { throw UsageAccountFetchError.accountChanged }
        let slot = ClaudeCodeLoginSlot.folderSlot(directory, configDirectoryValue: directory.path)
        guard case .credential(let credential) = await slot.currentCredential(interactive: true, keychain: keychain),
            !credential.isExpired
        else { throw UsageAccountFetchError.needsPermission }
        let identity = try await ClaudeWebUsageFetcher.fetchOAuthOwner(
            accessToken: credential.accessToken, session: session)
        try Task.checkCancellation()
        guard identity.mergeKey != nil, identity.email?.isEmpty == false, identity.organizationName?.isEmpty == false,
            UsageAccountFetchBinding.matches(expected: .init(email: email), observed: identity),
            case .credential(let current) = await slot.currentCredential(interactive: false, keychain: keychain),
            current == credential
        else { throw UsageAccountFetchError.accountChanged }
        return .init(
            account: .init(source: .init(role: .directory, reference: directory.path), identity: identity),
            credentialRevision: try UsageAccountCredentialRevision.claude(credential))
    }
}
