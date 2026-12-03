import Foundation
import os

nonisolated enum ClaudeResetCreditDiagnostics {
    enum Route: String {
        case web, oauth
    }

    enum Query: String {
        case requested, rejected, withoutQueryFallback, creditOnly
    }

    enum Inventory: Equatable {
        case notEvaluated, absent, null, invalidResponse, malformedBlock, knownZero, knownPositive
        case unavailable(ClaudeResetGrants.InventoryIssue)

        var code: String {
            switch self {
            case .notEvaluated: "notEvaluated"
            case .absent: "absent"
            case .null: "null"
            case .invalidResponse: "invalidResponse"
            case .malformedBlock: "malformedBlock"
            case .knownZero: "knownZero"
            case .knownPositive: "knownPositive"
            case .unavailable(let issue): issue.rawValue
            }
        }

        static func classify(_ data: Data, status: Int?, now: Date = Date()) -> Self {
            guard let status, (200...299).contains(status) else { return .notEvaluated }
            guard let field = try? JSONDecoder().decode(ResetCreditField.self, from: data) else {
                return .invalidResponse
            }
            switch field {
            case .absent: return .absent
            case .null: return .null
            case .malformed: return .malformedBlock
            case .grants(let grants):
                switch grants.evaluateInventory(at: now) {
                case .success(let inventory): return inventory.count == 0 ? .knownZero : .knownPositive
                case .failure(let issue): return .unavailable(issue)
                }
            }
        }
    }

    private enum ResetCreditField: Decodable {
        case absent, null, malformed
        case grants(ClaudeResetGrants)

        private enum CodingKeys: String, CodingKey {
            case grants = "cedar_ember"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            if !fields.contains(.grants) {
                self = .absent
            } else if try fields.decodeNil(forKey: .grants) {
                self = .null
            } else if let grants = try? fields.decode(ClaudeResetGrants.self, forKey: .grants) {
                self = .grants(grants)
            } else {
                self = .malformed
            }
        }
    }

    private static let logger = os.Logger(
        subsystem: Bundle.main.bundleIdentifier ?? AppIdentifiers.productionBundleIdentifier,
        category: "operational")

    static func decodeGrants(from data: Data) -> ClaudeResetGrants? {
        guard case .grants(let grants) = try? JSONDecoder().decode(ResetCreditField.self, from: data)
        else { return nil }
        return grants
    }

    static func record(_ data: Data, response: URLResponse, route: Route, query: Query = .requested) {
        let status = (response as? HTTPURLResponse)?.statusCode
        let statusCode = status.flatMap { (100...599).contains($0) ? String($0) : nil } ?? "unknown"
        let inventory = Inventory.classify(data, status: status).code
        logger.info(
            "event=claude.resetCredits.response source=\(route.rawValue, privacy: .public) status=\(statusCode, privacy: .public) query=\(query.rawValue, privacy: .public) inventory=\(inventory, privacy: .public)"
        )
    }

    static func recordOAuthQueryResponse(_ data: Data, response: URLResponse) -> Bool {
        let rejected =
            (response as? HTTPURLResponse).map {
                ClaudeEndpoints.rejectsOptionalUsageQuery(status: $0.statusCode, data: data)
            } ?? false
        record(data, response: response, route: .oauth, query: rejected ? .rejected : .requested)
        return rejected
    }
}
