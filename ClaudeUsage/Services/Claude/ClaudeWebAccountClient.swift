import Foundation

nonisolated struct ClaudeWebAccountSnapshot: Sendable {
    let accountID: String?
    let email: String?
    let organizations: [ClaudeAPIService.OrganizationSummary]

    private(set) var membershipsComplete = true

    init(accountID: String?, email: String?, organizations: [ClaudeAPIService.OrganizationSummary]) {
        self.accountID = accountID
        self.email = email
        self.organizations = organizations
    }

    init(data: Data) throws {
        guard let account = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.parseError
        }
        func text(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized.isEmpty ? nil : normalized
        }
        accountID = text(account["uuid"])
        email = text(account["email_address"])
        let memberships = account["memberships"] as? [[String: Any]]
        organizations = (memberships ?? [])
            .compactMap { $0["organization"] as? [String: Any] }
            .compactMap(ClaudeAPIService.OrganizationSummary.init(json:))
        membershipsComplete = !organizations.isEmpty && organizations.count == memberships?.count
    }

    func identity(organizationID: String) -> UsageAccountIdentity? {
        guard let organization = organizations.first(where: { $0.id == organizationID }) else { return nil }
        return UsageAccountIdentity(
            accountID: accountID, organizationID: organization.id,
            email: email, organizationName: organization.name)
    }
}

nonisolated enum ClaudeWebAccountClient {
    static func fetch(sessionKey: String, runner: @escaping ClaudeAPIService.HTTPRunner) async throws
        -> ClaudeWebAccountSnapshot
    {
        let data = try await get(ClaudeEndpoints.accountURL, stage: "account", sessionKey: sessionKey, runner: runner)
        do { return try ClaudeWebAccountSnapshot(data: data) } catch {
            Logger.warning("Claude web account: invalid response shape"); throw APIError.parseError
        }
    }

    /// Some account payloads omit memberships or the UUID. Only the verified owner of this exact
    /// credential can supply a missing UUID, and only when the current server email also matches.
    static func membershipSnapshot(
        sessionKey: String, verifiedOwner: UsageAccountIdentity? = nil, runner: @escaping ClaudeAPIService.HTTPRunner
    ) async throws -> ClaudeWebAccountSnapshot {
        let profile = try await fetch(sessionKey: sessionKey, runner: runner)
        let owner: String?
        if let uuid = profile.accountID {
            if let expected = verifiedOwner?.accountID, expected != uuid { throw UsageAccountFetchError.accountChanged }
            owner = uuid
        } else if let current = profile.email, let previous = verifiedOwner?.email,
            current.caseInsensitiveCompare(previous) == .orderedSame
        {
            owner = verifiedOwner?.accountID
        } else {
            owner = nil
        }
        guard owner != nil else { return profile }
        let organizations =
            profile.membershipsComplete
            ? profile.organizations
            : try await fetchOrganizations(sessionKey: sessionKey, runner: runner)
        return .init(accountID: owner, email: profile.email, organizations: organizations)
    }

    static func fetchOrganizations(sessionKey: String, runner: @escaping ClaudeAPIService.HTTPRunner) async throws
        -> [ClaudeAPIService.OrganizationSummary]
    {
        let data = try await get(
            ClaudeEndpoints.organizationsURL, stage: "organizations", sessionKey: sessionKey, runner: runner)
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            Logger.warning("Claude web organizations: invalid response shape")
            throw APIError.parseError
        }
        let organizations = rows.compactMap(ClaudeAPIService.OrganizationSummary.init(json:))
        if !rows.isEmpty && organizations.isEmpty {
            Logger.warning("Claude web organizations: missing organization identifiers")
            throw APIError.parseError
        }
        return organizations
    }

    private static func get(
        _ url: URL, stage: String, sessionKey: String, runner: @escaping ClaudeAPIService.HTTPRunner
    ) async throws -> Data {
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: ClaudeEndpoints.requestTimeout)
        ClaudeEndpoints.applyWebHeaders(to: &request, sessionKey: sessionKey)
        let (data, response) = try await ClaudeHTTPTransport(runner: runner, timeout: ClaudeEndpoints.requestTimeout)
            .send(request)
        let http = response as? HTTPURLResponse
        guard let status = http?.statusCode, (200...299).contains(status) else {
            Logger.warning("Claude web \(stage): HTTP \(http?.statusCode ?? 0)")
            throw ClaudeHTTPTransport.classify(statusCode: http?.statusCode ?? 0, data: data, response: http)
        }
        return data
    }
}

nonisolated enum ClaudeOrganizationListIssue: Error, Equatable {
    case credentialUnavailable, expired, ownerUnavailable, changed, verificationPage, forbidden, malformed, network
    case rateLimited(Int?)
    case server(Int)

    init(_ error: Error) {
        if let issue = error as? Self { self = issue; return }
        if error as? UsageAccountFetchError == .accountChanged { self = .changed; return }
        switch error as? APIError {
        case .invalidSessionKey: self = .expired
        case .rateLimited(let delay): self = .rateLimited(delay)
        case .cloudflareBlocked: self = .verificationPage
        case .permissionDenied: self = .forbidden
        case .networkError: self = .network
        case .serverError(let status): self = .server(status)
        default: self = .malformed
        }
    }

    var canReconnect: Bool {
        switch self {
        case .credentialUnavailable, .expired, .ownerUnavailable: true
        default: false
        }
    }

    var message: String {
        switch self {
        case .credentialUnavailable: "이 로그인의 저장된 세션을 읽지 못했습니다. 웹 로그인을 다시 연결하세요."
        case .expired: "Claude가 이 웹 세션을 거부했습니다. 웹 로그인을 다시 연결하세요."
        case .ownerUnavailable: "Claude 응답에서 이 로그인의 계정 ID를 확인하지 못했습니다. 웹 로그인을 다시 연결하세요."
        case .changed: "조회하는 동안 로그인 정보가 바뀌었습니다. 계정 목록에서 로그인을 다시 선택하세요."
        case .verificationPage: "Claude가 브라우저 확인을 요청했습니다. claude.ai에서 확인을 마친 뒤 다시 시도하세요."
        case .forbidden: "Claude가 이 웹 로그인의 접근을 거부했습니다 (HTTP 403). 브라우저에서 해당 조직의 접근 권한을 확인하세요."
        case .malformed: "Claude의 조직 목록 응답 형식을 읽지 못했습니다."
        case .network: "Claude에 연결하지 못했습니다. 네트워크 연결을 확인한 뒤 다시 시도하세요."
        case .rateLimited(let delay):
            if let delay, delay > 0 {
                "Claude의 요청 제한에 걸렸습니다. \(delay)초 뒤 다시 시도하세요."
            } else {
                "Claude의 요청 제한에 걸렸습니다. 잠시 뒤 다시 시도하세요."
            }
        case .server(let status): "Claude의 조직 목록 요청이 실패했습니다 (HTTP \(status))."
        }
    }
}

nonisolated struct ClaudeValidatedWebSession: Sendable {
    let usage: ClaudeUsageResponse
    let identity: UsageAccountIdentity

    func requireEmail(_ expected: String) throws {
        guard identity.email?.caseInsensitiveCompare(expected) == .orderedSame else {
            throw ClaudeAccountAdditionIssue.differentEmail(expected: expected, observed: identity.email)
        }
    }
}

nonisolated enum ClaudeAccountAdditionIssue: LocalizedError, Equatable {
    case differentEmail(expected: String, observed: String?)
    case alreadyConnected(email: String)

    var errorDescription: String? {
        switch self {
        case .differentEmail(let expected, let observed):
            if let observed {
                return "현재 Claude에는 \(observed)로 로그인되어 있습니다. \(expected)로 로그인한 뒤 다시 확인하세요."
            }
            return "Claude 계정 이메일을 확인하지 못했습니다. \(expected)로 로그인한 뒤 다시 확인하세요."
        case .alreadyConnected(let email):
            return "\(email)은 이미 연결되어 있습니다. 회사나 개인 조직을 추가하려면 표시할 조직을 선택하세요."
        }
    }
}
