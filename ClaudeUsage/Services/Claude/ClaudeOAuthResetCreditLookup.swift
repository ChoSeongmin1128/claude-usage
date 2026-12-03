import Foundation

typealias ClaudeOAuthCreditAuthorization = @Sendable () async -> Bool
typealias ClaudeOAuthResetCreditRead =
    @Sendable (ClaudeOAuthCreditAuthorization) async -> ClaudeOAuthResetCreditLookup.Outcome

/// Credit inventory has its own cadence and never blocks publication of usage.
actor ClaudeOAuthResetCreditLookup {
    enum Outcome: Sendable {
        case skipped
        case unavailable
        case verified(ClaudeResetGrants, observedAt: Date)
    }

    struct NotDispatched: Error {}

    static let shared = ClaudeOAuthResetCreditLookup()
    static let minimumInterval: TimeInterval = 3_600
    static let timeout: TimeInterval = 5

    private let cliVersion: @Sendable () async -> String?
    private let clock: @Sendable () -> Date
    private var nextAttempt: [String: Date] = [:]
    private var inFlight: Set<String> = []

    init(
        cliVersion: @escaping @Sendable () async -> String? = { await ClaudeCodeCLI.installedVersion() },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cliVersion = cliVersion
        self.clock = clock
    }

    func read(
        owner: String, accessToken: String,
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> Outcome {
        guard !Task.isCancelled else { return .skipped }
        let now = clock()
        nextAttempt = nextAttempt.filter { $0.value > now }
        guard nextAttempt[owner] == nil, inFlight.insert(owner).inserted else { return .skipped }
        defer { inFlight.remove(owner) }
        guard let version = await cliVersion(), !Task.isCancelled else { return .skipped }

        var request = URLRequest(
            url: ClaudeEndpoints.oauthResetCreditsURL, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeout)
        ClaudeEndpoints.applyOAuthHeaders(to: &request, accessToken: accessToken)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")

        nextAttempt[owner] = clock().addingTimeInterval(Self.minimumInterval)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await send(request)
        } catch is NotDispatched {
            nextAttempt[owner] = nil
            return .skipped
        } catch {
            return Task.isCancelled ? .skipped : .unavailable
        }
        let observedAt = clock()
        ClaudeResetCreditDiagnostics.record(data, response: response, route: .oauth, query: .creditOnly)
        guard let http = response as? HTTPURLResponse else { return .unavailable }
        if http.statusCode == 429 || (http.statusCode == 403 && HTTPResponseClassification.isCloudflareChallenge(data)),
            let retryAfter = HTTPResponseClassification.retryAfterSeconds(http, now: observedAt)
        {
            let deadline = observedAt.addingTimeInterval(TimeInterval(retryAfter))
            nextAttempt[owner] = max(nextAttempt[owner] ?? deadline, deadline)
        }
        guard !Task.isCancelled else { return .skipped }
        guard (200...299).contains(http.statusCode),
            let grants = ClaudeResetCreditDiagnostics.decodeGrants(from: data),
            grants.availableCount(at: observedAt) != nil
        else { return .unavailable }
        return .verified(grants, observedAt: observedAt)
    }
}
