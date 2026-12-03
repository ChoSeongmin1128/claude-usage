import Foundation
import os

nonisolated enum ClaudeResetCreditDiagnostics {
    enum Route: String {
        case web, oauth
    }

    enum Query: String {
        case requested, rejected, withoutQueryFallback
    }

    enum Inventory: String {
        case notEvaluated, absent, null, unrecognized, knownZero, knownPositive

        static func classify(_ data: Data, status: Int?, now: Date = Date()) -> Self {
            guard let status, (200...299).contains(status) else { return .notEvaluated }
            guard let field = try? JSONDecoder().decode(ResetCreditField.self, from: data) else { return .unrecognized }
            switch field {
            case .absent: return .absent
            case .null: return .null
            case .unrecognized: return .unrecognized
            case .grants(let grants):
                guard let count = grants.availableCount(at: now) else { return .unrecognized }
                return count == 0 ? .knownZero : .knownPositive
            }
        }
    }

    private enum ResetCreditField: Decodable {
        case absent, null, unrecognized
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
                self = .unrecognized
            }
        }
    }

    private static let logger = os.Logger(
        subsystem: Bundle.main.bundleIdentifier ?? AppIdentifiers.productionBundleIdentifier,
        category: "operational")

    static func record(_ data: Data, response: URLResponse, route: Route, query: Query = .requested) {
        let status = (response as? HTTPURLResponse)?.statusCode
        let statusCode = status.flatMap { (100...599).contains($0) ? String($0) : nil } ?? "unknown"
        let inventory = Inventory.classify(data, status: status).rawValue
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
