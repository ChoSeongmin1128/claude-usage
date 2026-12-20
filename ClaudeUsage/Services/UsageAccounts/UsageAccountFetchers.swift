import CryptoKit
import Darwin
import Foundation

/// 계정별 로그인 출처를 지정해 사용량을 읽는다. 토큰 갱신은 각 제품의 공식 CLI에 맡긴다.

// MARK: - Claude

nonisolated struct ClaudeWebUsageRateLimit: Error {
    let retryAfter: Int?
    let organizationID: String?
}

nonisolated enum ClaudeWebUsageFetcher {
    struct Result: Sendable {
        let identity: UsageAccountIdentity
        let usage: ClaudeUsageResponse
        var readResetCredits: ClaudeOAuthResetCreditRead? = nil
        var profileMetadata: ClaudeProfileMetadata? = nil
    }

    static func fetch(
        sessionKey: String, organizationID: String?, requiredOwner: UsageAccountIdentity? = nil,
        verifiedSessionOwner: UsageAccountIdentity? = nil, session: URLSession = .shared,
        reportsRateLimitOrganization: Bool = false, allowsOrganizationFallback: Bool = true,
        beforeUsageRequest: (@Sendable (String) async throws -> Void)? = nil
    ) async throws
        -> Result
    {
        let account: ClaudeWebAccountSnapshot
        do {
            account = try await ClaudeWebAccountClient.membershipSnapshot(
                sessionKey: sessionKey, verifiedOwner: verifiedSessionOwner, runner: { try await session.data(for: $0) }
            )
        } catch APIError.invalidSessionKey {
            throw try await rejectedWebCredential(
                sessionKey: sessionKey, session: session, reportsRateLimitOrganization: reportsRateLimitOrganization)
        } catch APIError.rateLimited(let retryAfter), APIError.cloudflareBlocked(let retryAfter) {
            if reportsRateLimitOrganization {
                throw ClaudeWebUsageRateLimit(retryAfter: retryAfter, organizationID: nil)
            }
            throw UsageAccountFetchError.rateLimited(retryAfter: retryAfter)
        }
        if let requiredOwner {
            guard let organizationID, let identity = account.identity(organizationID: organizationID),
                requiredOwner.mergeKey != nil, requiredOwner.mergeKey == identity.mergeKey
            else { throw UsageAccountFetchError.unavailable }
        }
        let organizations = account.organizations
        let chosen =
            organizations.first { $0.id == organizationID }
            ?? ClaudeAutomaticOrganizationSelectionPolicy.selectBest(
                from: organizations.map { .init(organization: $0, overage: nil) })?.organization
            ?? organizations.first
        guard let organization = chosen, allowsOrganizationFallback || organization.id == organizationID else {
            throw UsageAccountFetchError.unavailable
        }
        try await beforeUsageRequest?(organization.id)
        try Task.checkCancellation()
        let usageData: Data
        do {
            let (data, response) = try await session.data(
                for: webRequest(ClaudeEndpoints.webUsageURL(organizationID: organization.id), sessionKey: sessionKey))
            ClaudeResetCreditDiagnostics.record(data, response: response, route: .web)
            try check(data, response)
            usageData = data
        } catch UsageAccountFetchError.loginExpired {
            throw try await rejectedWebCredential(
                sessionKey: sessionKey, session: session, reportsRateLimitOrganization: reportsRateLimitOrganization)
        } catch UsageAccountFetchError.rateLimited(let retryAfter) where reportsRateLimitOrganization {
            throw ClaudeWebUsageRateLimit(retryAfter: retryAfter, organizationID: organization.id)
        }
        guard let usage = try? JSONDecoder().decode(ClaudeUsageResponse.self, from: usageData) else {
            throw UsageAccountFetchError.unavailable
        }
        return Result(
            identity: UsageAccountIdentity(
                accountID: account.accountID, organizationID: organization.id,
                email: account.email, organizationName: organization.name),
            usage: usage)
    }

    private static func rejectedWebCredential(
        sessionKey: String, session: URLSession, reportsRateLimitOrganization: Bool
    ) async throws -> UsageAccountFetchError {
        try Task.checkCancellation()
        do {
            // Organization membership and usage endpoints can reject access while the session is valid.
            _ = try await ClaudeWebAccountClient.fetch(
                sessionKey: sessionKey, runner: { try await session.data(for: $0) })
        } catch APIError.invalidSessionKey {
            return .loginExpired
        } catch APIError.rateLimited(let retryAfter), APIError.cloudflareBlocked(let retryAfter) {
            if reportsRateLimitOrganization {
                throw ClaudeWebUsageRateLimit(retryAfter: retryAfter, organizationID: nil)
            }
            return .rateLimited(retryAfter: retryAfter)
        }
        return .unavailable
    }

    static func fetchOAuthUsage(
        accessToken: String, session: URLSession = .shared
    ) async throws -> (usage: ClaudeUsageResponse, allowsCreditRead: Bool) {
        var request = URLRequest(
            url: ClaudeEndpoints.oauthUsageURL, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: ClaudeEndpoints.requestTimeout)
        ClaudeEndpoints.applyOAuthHeaders(to: &request, accessToken: accessToken)
        var (data, response) = try await session.data(for: request)
        let queryRejected = ClaudeResetCreditDiagnostics.recordOAuthQueryResponse(data, response: response)
        if queryRejected {
            request.url = ClaudeEndpoints.oauthUsageURLWithoutResetCredits
            (data, response) = try await session.data(for: request)
            ClaudeResetCreditDiagnostics.record(data, response: response, route: .oauth, query: .withoutQueryFallback)
        }
        try check(data, response)
        guard let usage = try? JSONDecoder().decode(ClaudeUsageResponse.self, from: data) else {
            throw UsageAccountFetchError.unavailable
        }
        try Task.checkCancellation()
        return (usage, !queryRejected && usage.resetGrants?.availableCount() == nil)
    }

    /// 토큰 주인. 서버가 계정 UUID와 조직 UUID를 주지 않으면 확인하지 못한 것으로 본다.
    static func fetchOAuthOwner(accessToken: String, session: URLSession = .shared) async throws
        -> UsageAccountIdentity
    {
        try await fetchOAuthOwnerProfile(accessToken: accessToken, session: session).identity
    }

    private static func fetchOAuthOwnerProfile(accessToken: String, session: URLSession) async throws
        -> (identity: UsageAccountIdentity, metadata: ClaudeProfileMetadata)
    {
        var request = URLRequest(
            url: ClaudeEndpoints.oauthProfileURL, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: ClaudeEndpoints.requestTimeout)
        ClaudeEndpoints.applyOAuthHeaders(to: &request, accessToken: accessToken)
        let data = try await send(request, session)
        guard let profile = try? JSONDecoder().decode(ClaudeAPIService.ClaudeOAuthProfileResponse.self, from: data),
            let accountID = nonEmpty(profile.account?.uuid),
            let organizationID = nonEmpty(profile.organization?.uuid)
        else { throw UsageAccountFetchError.unavailable }
        let identity = UsageAccountIdentity(
            accountID: accountID, organizationID: organizationID, email: nonEmpty(profile.account?.email),
            organizationName: nonEmpty(profile.organization?.name))
        let metadata = ClaudeProfileMetadata(
            organizationUUID: organizationID,
            subscriptionType: profile.organization?.organizationType,
            rateLimitTier: profile.organization?.rateLimitTier,
            hasExtraUsageEnabled: profile.organization?.hasExtraUsageEnabled,
            billingType: profile.organization?.billingType, lastUpdatedAt: Date())
        return (identity, metadata)
    }

    /// 캐시를 거치는 토큰 주인 조회. 확인하지 못하면 nil이다.
    static func cachedOAuthOwner(session: URLSession = .shared) -> ClaudeCodeFolderKeychain.TokenOwner {
        { accessToken in
            await ClaudeCodeTokenOwnerCache.shared.owner(of: accessToken) {
                try? await fetchOAuthOwner(accessToken: $0, session: session)
            }
        }
    }

    static func fetchOAuthUsageWithOwner(
        accessToken: String, expectedIdentity: UsageAccountIdentity? = nil, session: URLSession = .shared
    ) async throws -> Result {
        let (identity, metadata) = try await fetchOAuthOwnerProfile(accessToken: accessToken, session: session)
        if let expectedIdentity, !UsageAccountFetchBinding.matches(expected: expectedIdentity, observed: identity) {
            throw UsageAccountFetchError.accountChanged
        }
        let result = try await fetchOAuthUsage(accessToken: accessToken, session: session)
        let read: ClaudeOAuthResetCreditRead?
        if result.allowsCreditRead, let owner = identity.mergeKey {
            read = { authorize in
                await ClaudeOAuthResetCreditLookup.shared.read(owner: owner, accessToken: accessToken) {
                    guard await authorize() else { throw ClaudeOAuthResetCreditLookup.NotDispatched() }
                    return try await session.data(for: $0)
                }
            }
        } else {
            read = nil
        }
        return Result(identity: identity, usage: result.usage, readResetCredits: read, profileMetadata: metadata)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private static func webRequest(_ url: URL, sessionKey: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: ClaudeEndpoints.requestTimeout)
        ClaudeEndpoints.applyWebHeaders(to: &request, sessionKey: sessionKey)
        return request
    }

    private static func send(_ request: URLRequest, _ session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        try check(data, response)
        return data
    }

    private static func check(_ data: Data, _ response: URLResponse) throws {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 429 || (status == 403 && HTTPResponseClassification.isCloudflareChallenge(data)) {
            throw UsageAccountFetchError.rateLimited(retryAfter: HTTPResponseClassification.retryAfterSeconds(http))
        }
        if status == 401 { throw UsageAccountFetchError.loginExpired }
        if status == 403,
            case .invalidSessionKey = ClaudeHTTPTransport.classify(statusCode: status, data: data, response: http)
        {
            throw UsageAccountFetchError.loginExpired
        }
        guard (200...299).contains(status) else { throw UsageAccountFetchError.server(status) }
    }
}

// MARK: - Codex

/// CODEX_HOME 폴더 하나의 로그인
nonisolated enum CodexHomeAccount {
    /// app-server 조회 한 번에 쓰는 시간
    static let fetchTimeout: TimeInterval = 20

    static func authFile(in home: URL) -> URL { home.appendingPathComponent("auth.json") }

    /// `~/.codex-이름`처럼 둔 CODEX_HOME 폴더와 앱이 만든 폴더. auth.json이 있는 것만 본다.
    static func discoverHomes(home: URL = FileManager.default.realHomeDirectory, managedRoot: URL) -> [URL] {
        let siblings = ((try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(".codex-") || $0.lastPathComponent.hasPrefix(".codex_") }
        let managed =
            (try? FileManager.default.contentsOfDirectory(at: managedRoot, includingPropertiesForKeys: nil)) ?? []
        return (siblings.sorted { $0.path < $1.path } + managed.sorted { $0.path < $1.path }).filter {
            FileManager.default.fileExists(atPath: authFile(in: $0).path)
        }
    }

    /// 표시용으로만 id_token의 이메일을 읽는다. 서명 확인은 하지 않는다.
    /// 같은 이메일이 여러 워크스페이스에 있으므로 워크스페이스(account_id)까지 합쳐 계정을 가린다.
    static func identity(home: URL) -> UsageAccountIdentity? {
        guard let data = try? Data(contentsOf: authFile(in: home)) else { return nil }
        return CodexAuthJSONStore(data)?.discoveryIdentity
    }

    /// Pins both filesystem objects and the exact credential bytes without retaining the credential.
    static func managedLoginRevision(home: URL, root: URL) -> ManagedLoginRevision? {
        guard isDirectChild(home, of: root), let rootFD = openDirectory(root) else { return nil }
        defer { close(rootFD) }
        return managedLoginRevision(name: home.lastPathComponent, parentFD: rootFD, rootFD: rootFD)
    }

    static func trashManagedLogin(
        home: URL, root: URL, expected: ManagedLoginRevision,
        beforeCapture: () throws -> Void = {},
        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) -> ManagedLoginMoveResult {
        let name = home.lastPathComponent
        guard isDirectChild(home, of: root), let rootFD = openDirectory(root) else { return .changed }
        defer { close(rootFD) }
        guard managedLoginRevision(name: name, parentFD: rootFD, rootFD: rootFD) == expected else { return .changed }

        let stagingName = stagingPrefix + UUID().uuidString
        guard mkdirat(rootFD, stagingName, 0o700) == 0 else { return .failed }
        let stagingFD = openat(rootFD, stagingName, directoryFlags)
        guard stagingFD >= 0 else { return .failed }
        defer {
            // Leave an unreturned login intact, including its staging directory.
            if matchesEntry(stagingName, at: rootFD, descriptor: stagingFD) {
                _ = unlinkat(rootFD, stagingName, AT_REMOVEDIR)
            }
            close(stagingFD)
        }
        let originalName = Data(name.utf8)
        guard
            originalName.withUnsafeBytes({
                fsetxattr(stagingFD, restoreNameAttribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }) == 0
        else { return .failed }
        let staged = root.appendingPathComponent(stagingName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)

        do { try beforeCapture() } catch { return .failed }
        guard renameatx_np(rootFD, name, stagingFD, name, UInt32(RENAME_EXCL)) == 0 else {
            return errno == ENOENT ? .changed : .failed
        }

        func restore(or failure: ManagedLoginMoveResult) -> ManagedLoginMoveResult {
            guard renameatx_np(stagingFD, name, rootFD, name, UInt32(RENAME_EXCL)) == 0 else {
                let parent = currentDirectoryPath(stagingFD) ?? staged.deletingLastPathComponent()
                return .retained(parent.appendingPathComponent(name, isDirectory: true))
            }
            return failure
        }

        // Atomically capture the current path entry first. A replacement must
        // go back to its original slot without overwriting a newer login.
        let parent = staged.deletingLastPathComponent()
        guard let currentStagingFD = openDirectory(parent) else { return restore(or: .changed) }
        defer { close(currentStagingFD) }
        guard let stagingID = fileFingerprint(stagingFD),
            fileFingerprint(currentStagingFD) == stagingID,
            managedLoginRevision(name: name, parentFD: currentStagingFD, rootFD: rootFD) == expected
        else { return restore(or: .changed) }

        do {
            try trash(staged)
            return .moved
        } catch {
            return restore(or: .failed)
        }
    }

    /// Recover a move interrupted before Trash committed. Recovery never sends data to Trash.
    static func recoverManagedLoginMoves(root: URL) -> [URL] {
        guard let rootFD = openDirectory(root) else { return [] }
        defer { close(rootFD) }
        let candidates = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return candidates.sorted().compactMap { candidate in
            guard candidate.hasPrefix(stagingPrefix),
                UUID(uuidString: String(candidate.dropFirst(stagingPrefix.count))) != nil
            else { return nil }
            let stagingFD = openat(rootFD, candidate, directoryFlags)
            guard stagingFD >= 0 else { return nil }
            defer { close(stagingFD) }
            guard let name = originalLoginName(stagingFD) else { return nil }
            var staged = stat()
            if fstatat(stagingFD, name, &staged, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT, matchesEntry(candidate, at: rootFD, descriptor: stagingFD) {
                    _ = unlinkat(rootFD, candidate, AT_REMOVEDIR)
                }
                return nil
            }
            if staged.st_mode & S_IFMT == S_IFDIR,
                renameatx_np(stagingFD, name, rootFD, name, UInt32(RENAME_EXCL)) == 0
            {
                if matchesEntry(candidate, at: rootFD, descriptor: stagingFD) {
                    _ = unlinkat(rootFD, candidate, AT_REMOVEDIR)
                }
                return nil
            }
            // Reveal the containing directory for an unrecognized entry so Finder does not follow it.
            let parent = currentDirectoryPath(stagingFD) ?? root.appendingPathComponent(candidate, isDirectory: true)
            return staged.st_mode & S_IFMT == S_IFDIR
                ? parent.appendingPathComponent(name, isDirectory: true) : parent
        }
    }

    private static var stagingPrefix: String { ".pending-trash-" }
    private static var restoreNameAttribute: String { "com.claudeusage.managed-login-original-name" }

    private static func originalLoginName(_ fd: Int32) -> String? {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == geteuid(),
            metadata.st_mode & 0o777 == 0o700
        else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(NAME_MAX))
        let capacity = bytes.count
        let count = fgetxattr(fd, restoreNameAttribute, &bytes, capacity, 0, 0)
        guard count > 0, let name = String(bytes: bytes.prefix(count), encoding: .utf8),
            name != ".", name != "..", !name.hasPrefix(stagingPrefix),
            !name.contains("/"), !name.utf8.contains(0)
        else { return nil }
        return name
    }

    private static var directoryFlags: Int32 { O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC }

    private static func isDirectChild(_ child: URL, of parent: URL) -> Bool {
        child.deletingLastPathComponent().path == parent.path
            && !child.lastPathComponent.isEmpty && child.lastPathComponent != "." && child.lastPathComponent != ".."
            && !child.lastPathComponent.hasPrefix(stagingPrefix) && !child.lastPathComponent.utf8.contains(0)
    }

    private static func openDirectory(_ url: URL) -> Int32? {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { return nil }
        var fd = open("/", directoryFlags)
        guard fd >= 0 else { return nil }
        for component in url.path.split(separator: "/") {
            guard component != ".", component != ".." else { close(fd); return nil }
            let next = openat(fd, String(component), directoryFlags)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }

    private static func currentDirectoryPath(_ fd: Int32) -> URL? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
        return path.withUnsafeBufferPointer { buffer in
            guard let address = buffer.baseAddress else { return nil }
            return URL(fileURLWithFileSystemRepresentation: address, isDirectory: true, relativeTo: nil)
        }
    }

    private static func managedLoginRevision(name: String, parentFD: Int32, rootFD: Int32) -> ManagedLoginRevision? {
        let homeFD = openat(parentFD, name, directoryFlags)
        guard homeFD >= 0 else { return nil }
        defer { close(homeFD) }
        let authFD = openat(homeFD, "auth.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard authFD >= 0 else { return nil }
        let auth = FileHandle(fileDescriptor: authFD, closeOnDealloc: true)
        defer { try? auth.close() }
        guard let root = fileFingerprint(rootFD), let home = fileFingerprint(homeFD),
            let credential = fileFingerprint(authFD, regular: true),
            let data = try? auth.readToEnd(), let identity = CodexAuthJSONStore(data)?.discoveryIdentity,
            credential == fileFingerprint(authFD, regular: true),
            matchesEntry(name, at: parentFD, descriptor: homeFD),
            matchesEntry("auth.json", at: homeFD, descriptor: authFD)
        else { return nil }
        return ManagedLoginRevision(
            identity: identity, revision: "\(root):\(home):\(credential):\(SHA256.hash(data: data))")
    }

    private static func fileFingerprint(_ fd: Int32, regular: Bool = false) -> String? {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0,
            metadata.st_mode & S_IFMT == (regular ? S_IFREG : S_IFDIR)
        else { return nil }
        let created = metadata.st_birthtimespec
        let object = "\(metadata.st_dev):\(metadata.st_ino):\(created.tv_sec):\(created.tv_nsec)"
        guard regular else { return object }
        let updated = metadata.st_mtimespec
        return "\(object):\(updated.tv_sec):\(updated.tv_nsec):\(metadata.st_size)"
    }

    private static func matchesEntry(_ name: String, at parentFD: Int32, descriptor: Int32) -> Bool {
        var entry = stat()
        var opened = stat()
        return fstatat(parentFD, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 && fstat(descriptor, &opened) == 0
            && entry.st_dev == opened.st_dev && entry.st_ino == opened.st_ino
    }

    /// 폴더마다 공식 app-server로 사용량을 읽는다. 토큰 갱신도 app-server가 한다.
    static func fetchUsage(home: URL, owner: CodexOwnerCLI = CodexOwnerCLI()) async throws -> CodexUsageResponse {
        let expected = identity(home: home)?.organizationID ?? ""
        do {
            let snapshot = try await owner.readRateLimits(
                sourceURL: authFile(in: home), expectedAccountID: expected,
                budget: CodexRequestBudget(timeout: fetchTimeout))
            return try usageResponse(fromAppServer: snapshot)
        } catch CodexOwnerError.rejected {
            throw UsageAccountFetchError.loginExpired
        } catch CodexOwnerError.unavailable {
            throw UsageAccountFetchError.unavailable
        }
    }

    struct OwnedUsage: Sendable {
        let usage: CodexUsageResponse
        let identity: UsageAccountIdentity
        let credentialRevision: String
    }

    static func fetchOwnedUsage(
        home: URL, expectedIdentity: UsageAccountIdentity,
        owner: any CodexOwnedRateLimitsReading = CodexOwnerCLI()
    ) async throws -> OwnedUsage {
        let manager = await Task.detached(priority: .utility) {
            CodexAuthManager(authJsonPath: authFile(in: home).path)
        }.value
        let initial = try await manager.loadSnapshot()
        let identity = credentialIdentity(from: initial)
        guard let email = identity.email, !email.isEmpty,
            let workspace = identity.organizationID, !workspace.isEmpty
        else { throw UsageAccountFetchError.unavailable }
        guard UsageAccountFetchBinding.matches(expected: expectedIdentity, observed: identity) else {
            throw UsageAccountFetchError.accountChanged
        }
        let quota: CodexOwnedRateLimits
        do {
            quota = try await owner.readOwnedRateLimits(
                sourceURL: initial.sourceURL, expectedAccountID: workspace,
                budget: CodexRequestBudget(timeout: fetchTimeout))
        } catch CodexOwnerError.rejected {
            throw UsageAccountFetchError.loginExpired
        } catch CodexOwnerError.unavailable {
            throw UsageAccountFetchError.unavailable
        } catch CodexOwnerError.accountMismatch {
            throw UsageAccountFetchError.accountChanged
        }
        let current = try await manager.loadSnapshot()
        let currentIdentity = credentialIdentity(from: current)
        guard quota.accountID == workspace, quota.email.caseInsensitiveCompare(email) == .orderedSame,
            currentIdentity.mergeKey == identity.mergeKey
        else { throw UsageAccountFetchError.accountChanged }
        try await manager.validate(current)
        try Task.checkCancellation()
        return OwnedUsage(
            usage: try usageResponse(fromAppServer: quota.quota.value), identity: currentIdentity,
            credentialRevision: try UsageAccountCredentialRevision.codex(current))
    }

    static func currentCredentialRevision(home: URL) async throws -> String {
        let manager = await Task.detached(priority: .utility) {
            CodexAuthManager(authJsonPath: authFile(in: home).path)
        }.value
        let snapshot = try await manager.loadSnapshot()
        guard !snapshot.token.isExpired else { throw UsageAccountFetchError.loginExpired }
        return try UsageAccountCredentialRevision.codex(snapshot)
    }

    private static func credentialIdentity(from snapshot: CodexCredentialSnapshot) -> UsageAccountIdentity {
        let email = snapshot.token.idToken.flatMap(JWTClaims.decode)?["email"] as? String
        return UsageAccountIdentity(accountID: email, organizationID: snapshot.token.accountID, email: email)
    }

    /// app-server 응답을 웹 사용량 응답 모양으로 옮겨 기존 해석을 그대로 쓴다.
    static func usageResponse(fromAppServer quota: [String: Any]) throws -> CodexUsageResponse {
        let limits = CodexOwnerCLI.codexRateLimits(in: quota) ?? [:]
        func window(_ raw: Any?) -> Any {
            guard let value = raw as? [String: Any], let used = value["usedPercent"] else { return NSNull() }
            var result: [String: Any] = ["used_percent": used]
            if let duration = value["windowDurationMins"], !(duration is NSNull) {
                guard let seconds = CodexWindowDuration.seconds(fromMinutes: duration) else {
                    // Reject this malformed window without losing the other valid window or credits.
                    return ["used_percent": NSNull()]
                }
                result["limit_window_seconds"] = seconds
            }
            if let reset = value["resetsAt"] { result["reset_at"] = reset }
            return result
        }
        var body: [String: Any] = [
            "account_id": quota["accountId"] ?? NSNull(),
            "rate_limit": [
                "primary_window": window(limits["primary"]), "secondary_window": window(limits["secondary"]),
            ]
        ]
        if let buckets = quota["rateLimitsByLimitId"] as? [String: [String: Any]] {
            body["additional_rate_limits"] = buckets.keys.sorted().compactMap { id -> [String: Any]? in
                guard id != "codex", id != limits["limitId"] as? String, let bucket = buckets[id] else { return nil }
                return [
                    "limit_name": bucket["limitName"] as? String ?? id, "metered_feature": id,
                    "rate_limit": [
                        "primary_window": window(bucket["primary"]), "secondary_window": window(bucket["secondary"]),
                    ],
                ]
            }
        }
        if let reason = limits["rateLimitReachedType"] as? String { body["rate_limit_reached_type"] = ["type": reason] }
        var spend: [String: Any] = [:]
        if let reached = limits["spendControlReached"] as? NSNumber, CFGetTypeID(reached) == CFBooleanGetTypeID() {
            spend["reached"] = reached.boolValue
        }
        if let seat = limits["individualLimit"] as? [String: Any] {
            var individual: [String: Any] = [:]
            individual["limit"] = seat["limit"]
            individual["used"] = seat["used"]
            individual["reset_at"] = seat["resetsAt"]
            if let remaining = CodexOwnerCLI.number(seat["remainingPercent"]), (0...100).contains(remaining) {
                individual["used_percent"] = 100 - remaining
            }
            spend["individual_limit"] = individual
        }
        if !spend.isEmpty { body["spend_control"] = spend }
        if let plan = limits["planType"] { body["plan_type"] = plan }
        if let credits = limits["credits"] as? [String: Any] {
            body["credits"] = [
                "has_credits": credits["hasCredits"] ?? false, "unlimited": credits["unlimited"] ?? false,
                "balance": credits["balance"] ?? NSNull(),
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        var usage = try JSONDecoder().decode(CodexUsageResponse.self, from: data)
        usage.resetCredits = CodexOwnerCLI.resetCredits(from: quota["rateLimitResetCredits"])
        return usage
    }
}

nonisolated enum UsageAccountCredentialRevision {
    static func claude(_ credential: ClaudeCodeOAuthCredential) throws -> String {
        let source: String
        switch credential.source {
        case .file(let url): source = "file:" + url.path
        case .keychain(let service): source = "keychain:" + service
        case .appManagedVault: source = "appManagedVault"
        case .unversionedVaultMirror: source = "unversionedVaultMirror"
        case .refreshed: source = "refreshed"
        }
        return try hash([
            source, credential.accessToken, credential.refreshToken ?? "",
            credential.expiresAt.map { String($0.timeIntervalSince1970) } ?? "",
        ])
    }

    static func codex(_ credential: CodexCredentialSnapshot) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return digest(try encoder.encode(credential.token) + Data(credential.sourceURL.path.utf8))
    }

    static func web(sessionKey: String, organizationID: String?) throws -> String {
        try hash([sessionKey, organizationID ?? ""])
    }

    private static func hash(_ values: [String]) throws -> String {
        digest(try JSONEncoder().encode(values))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
