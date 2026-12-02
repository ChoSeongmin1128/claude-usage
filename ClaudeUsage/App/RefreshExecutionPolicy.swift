import Foundation

enum InFlightRefreshDecision {
    case start
    case skip
    case recoverStale(elapsed: Int)
}

enum RefreshExecutionPolicy {
    static let inFlightStaleAfter: TimeInterval = 90
    nonisolated static func serverRetryAfterSeconds(for error: APIError) -> Int? {
        switch error {
        case .rateLimited(let retryAfter), .cloudflareBlocked(let retryAfter):
            return retryAfter
        default:
            return nil
        }
    }

    static func remainingBackoffSeconds(until allowedAt: Date?) -> Int? {
        guard let allowedAt else { return nil }
        let remaining = Int(ceil(allowedAt.timeIntervalSinceNow))
        return remaining > 0 ? remaining : nil
    }

    static func inFlightDecision(
        isLoading: Bool,
        startedAt: Date?,
        staleAfter: TimeInterval = inFlightStaleAfter
    ) -> InFlightRefreshDecision {
        guard isLoading else { return .start }
        guard let startedAt else { return .skip }

        let elapsed = Date().timeIntervalSince(startedAt)
        if elapsed >= staleAfter {
            return .recoverStale(elapsed: Int(elapsed))
        }
        return .skip
    }

    static func nextBackoffDate(
        for error: APIError,
        minimumInterval: TimeInterval,
        existingAllowedAt: Date?
    ) -> (candidate: Date?, seconds: Int?) {
        guard error.isTemporaryFailure else {
            return (nil, nil)
        }

        let retryAfterSeconds: Int = {
            switch error {
            case .rateLimited(let retryAfter), .cloudflareBlocked(let retryAfter):
                return retryAfter ?? 0
            case .networkError:
                return 10
            case .codexTokenRefreshTemporary:
                return 20
            case .serverError(let statusCode):
                return statusCode >= 500 ? 20 : 10
            case .invalidSessionKey, .codexReauthRequired, .claudeCodeCredentialUnavailable,
                .claudeCodeReauthenticationRequired, .claudeCodeReconnectRequired, .claudeCodeExecutableNotFound,
                .permissionDenied, .parseError, .unknownError:
                return 0
            }
        }()

        let floor = Int(max(15, minimumInterval))
        let backoffSeconds = max(floor, retryAfterSeconds)
        let candidate = Date().addingTimeInterval(TimeInterval(backoffSeconds))

        if let existingAllowedAt, existingAllowedAt > candidate {
            return (existingAllowedAt, nil)
        }

        return (candidate, backoffSeconds)
    }
}

nonisolated struct ClaudeWebUsageDeferred: Error {
    let deadline: Date
    let scope: ServerRetryScope
}

nonisolated struct ServerRetryScope: Hashable, Sendable {
    let service: PopoverService
    let owner: String
    let source: String

    var claudeWebLoginFallback: Self? {
        guard service == .claude, source.hasPrefix("web:") else { return nil }
        return Self(service: .claude, owner: "", source: source)
    }

    static func claudeWeb(account: ClaudeAccount) -> Self {
        claudeWeb(reference: account.id, organization: account.userSelectedPreferredOrganizationID)
    }

    func admitsClaudeWebUsage(at resolved: Self) -> Bool {
        self == resolved || self == resolved.claudeWebLoginFallback
    }

    static func claudeWeb(reference: String, organization: String?) -> Self {
        Self(service: .claude, owner: organization ?? "", source: "web:" + reference)
    }

    static func claudeCode(source: String, identity: UsageAccountIdentity) -> Self? {
        guard let owner = identity.mergeKey else { return nil }
        return Self(
            service: .claude, owner: owner, source: URL(fileURLWithPath: source).standardizedFileURL.path)
    }

    static func codex(credential: CodexCredentialSnapshot) -> Self? {
        let email = credential.token.idToken.flatMap(JWTClaims.decode)?["email"] as? String
        return .codex(
            account: .init(
                source: .init(role: .defaultLogin, reference: credential.sourceURL.deletingLastPathComponent().path),
                identity: .init(accountID: email, organizationID: credential.token.accountID, email: email)))
    }

    static func codex(account: UsageAccountCandidate) -> Self? {
        guard account.source.role != .web,
            let workspace = account.identity.organizationID, !workspace.isEmpty,
            let email = account.identity.email ?? account.identity.accountID, !email.isEmpty
        else { return nil }
        return .init(
            service: .codex, owner: workspace + "|" + email.lowercased(),
            source: URL(fileURLWithPath: account.source.reference).standardizedFileURL.path)
    }
}

nonisolated struct ServerRetryDeadlines {
    private var deadlines: [ServerRetryScope: Date] = [:]

    mutating func record(_ seconds: Int, for scope: ServerRetryScope, now: Date = Date()) {
        guard seconds > 0 else { return }
        deadlines = deadlines.filter { $0.value > now }
        let deadline = now.addingTimeInterval(TimeInterval(seconds))
        deadlines[scope] = max(deadlines[scope] ?? deadline, deadline)
    }

    func deadline(for scope: ServerRetryScope, now: Date = Date()) -> Date? {
        guard let deadline = deadlines[scope], deadline > now else { return nil }
        return deadline
    }
}
