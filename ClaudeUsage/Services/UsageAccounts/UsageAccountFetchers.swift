import CryptoKit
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
    }

    static func fetch(
        sessionKey: String, organizationID: String?, requiredOwner: UsageAccountIdentity? = nil,
        verifiedSessionOwner: UsageAccountIdentity? = nil, session: URLSession = .shared,
        reportsRateLimitOrganization: Bool = false
    ) async throws
        -> Result
    {
        let account: ClaudeWebAccountSnapshot
        do {
            account = try await ClaudeWebAccountClient.membershipSnapshot(
                sessionKey: sessionKey, verifiedOwner: verifiedSessionOwner, runner: { try await session.data(for: $0) }
            )
        } catch APIError.invalidSessionKey { throw UsageAccountFetchError.loginExpired } catch APIError.rateLimited(
            let retryAfter), APIError.cloudflareBlocked(let retryAfter)
        {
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
        guard let organization = chosen else { throw UsageAccountFetchError.unavailable }
        let usageData: Data
        do {
            usageData = try await send(
                webRequest(ClaudeEndpoints.webUsageURL(organizationID: organization.id), sessionKey: sessionKey),
                session)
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

    static func fetchOAuthUsage(accessToken: String, session: URLSession = .shared) async throws
        -> ClaudeUsageResponse
    {
        var request = URLRequest(
            url: ClaudeEndpoints.oauthUsageURL, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: ClaudeEndpoints.requestTimeout)
        ClaudeEndpoints.applyOAuthHeaders(to: &request, accessToken: accessToken)
        var (data, response) = try await session.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode,
            ClaudeEndpoints.rejectsOptionalUsageQuery(status: status, data: data)
        {
            request.url = ClaudeEndpoints.oauthUsageURLWithoutResetCredits
            (data, response) = try await session.data(for: request)
        }
        try check(data, response)
        guard let usage = try? JSONDecoder().decode(ClaudeUsageResponse.self, from: data) else {
            throw UsageAccountFetchError.unavailable
        }
        return usage
    }

    /// 토큰 주인. 서버가 계정 UUID와 조직 UUID를 주지 않으면 확인하지 못한 것으로 본다.
    static func fetchOAuthOwner(accessToken: String, session: URLSession = .shared) async throws
        -> UsageAccountIdentity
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
        return UsageAccountIdentity(
            accountID: accountID, organizationID: organizationID, email: nonEmpty(profile.account?.email),
            organizationName: nonEmpty(profile.organization?.name))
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
        let identity = try await fetchOAuthOwner(accessToken: accessToken, session: session)
        if let expectedIdentity, !UsageAccountFetchBinding.matches(expected: expectedIdentity, observed: identity) {
            throw UsageAccountFetchError.accountChanged
        }
        let usage = try await fetchOAuthUsage(accessToken: accessToken, session: session)
        return Result(identity: identity, usage: usage)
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
