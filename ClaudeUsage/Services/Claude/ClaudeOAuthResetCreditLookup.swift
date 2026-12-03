import CryptoKit
import Foundation

/// An optional read for credit inventory. Its outcome cannot replace usage windows or change login state.
actor ClaudeOAuthResetCreditLookup {
    static let shared = ClaudeOAuthResetCreditLookup()
    private static let minimumInterval: TimeInterval = 3_600
    static let timeout: TimeInterval = 5

    private let cliVersion: @Sendable () async -> String?
    private var nextAttempt: [SHA256.Digest: Date] = [:]

    init(cliVersion: @escaping @Sendable () async -> String? = { await ClaudeCodeCLI.installedVersion() }) {
        self.cliVersion = cliVersion
    }

    func supplement(
        _ usage: ClaudeUsageResponse, accessToken: String, now: Date = Date(),
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> ClaudeUsageResponse {
        guard usage.resetGrants?.availableCount(at: now) == nil, !Task.isCancelled else { return usage }
        let key = SHA256.hash(data: Data(accessToken.utf8))
        nextAttempt = nextAttempt.filter { $0.value > now }
        guard nextAttempt[key] == nil else { return usage }
        nextAttempt[key] = now.addingTimeInterval(Self.minimumInterval)
        guard let version = await cliVersion(), !Task.isCancelled else { return usage }

        var request = URLRequest(
            url: ClaudeEndpoints.oauthResetCreditsURL, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeout)
        ClaudeEndpoints.applyOAuthHeaders(to: &request, accessToken: accessToken)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await send(request), !Task.isCancelled else { return usage }
        ClaudeResetCreditDiagnostics.record(data, response: response, route: .oauth, query: .creditOnly)
        guard let http = response as? HTTPURLResponse else { return usage }
        if let retryAfter = HTTPResponseClassification.retryAfterSeconds(http), http.statusCode == 429 {
            let delay = max(Self.minimumInterval, TimeInterval(retryAfter))
            nextAttempt[key] = now.addingTimeInterval(delay)
        }
        guard (200...299).contains(http.statusCode),
            let grants = ClaudeResetCreditDiagnostics.decodeGrants(from: data),
            grants.availableCount(at: now) != nil
        else { return usage }
        var result = usage
        result.resetGrants = grants
        return result
    }
}
