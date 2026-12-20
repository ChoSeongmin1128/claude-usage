import Foundation

/// The set of requests to which a reported quota applies. Display IDs and
/// durations identify measurements and cannot establish this relationship.
nonisolated enum QuotaCoverage: Equatable, Sendable {
    case shared
    case baseGroup
    case group(String)
    case isolated
}

nonisolated enum QuotaIndicator: String, Equatable, Sendable {
    case exhausted, checking
}

/// Evaluates one validated account snapshot before any visibility or layout filters.
nonisolated struct QuotaAvailability: Equatable, Sendable {
    struct Blocker: Equatable, Sendable {
        let limitID: String?
        let title: String
        let resetAt: Date?
        let periodSeconds: Int?
    }

    struct Status: Equatable, Sendable {
        let blockers: [Blocker]
        let awaitingRefresh: Bool
        let canUsePaidCredits: Bool

        var indicator: QuotaIndicator? {
            if awaitingRefresh { return .checking }
            return blockers.isEmpty ? nil : .exhausted
        }

        func blocks(_ limitID: String) -> Bool { blockers.contains { $0.limitID == limitID } }
    }

    struct Row: Equatable, Sendable {
        let status: Status
        let isExhausted: Bool
        var isResetPending: Bool { status.awaitingRefresh }
    }

    private var statuses: [String: Status] = [:]
    private(set) var accountRestriction: String?
    private var limits: [UsageLimit] = []
    static let empty = Self()

    private init() {}

    init(
        limits: [UsageLimit], isCurrent: Bool = true, accountRestriction: String? = nil,
        paidCoverage: QuotaCoverage? = nil, now: Date = Date()
    ) {
        self.limits = limits
        self.accountRestriction = isCurrent ? accountRestriction : nil
        let exhausted =
            isCurrent
            ? limits.filter {
                ($0.usedPercentage ?? -1) >= 100 && ($0.resetAt.map { $0 > now } ?? true)
            } : []
        for target in limits {
            let applicable = exhausted.filter { Self.applies($0.coverage, limitID: $0.id, to: target) }
            var blockers = applicable.map {
                Blocker(limitID: $0.id, title: $0.title, resetAt: $0.resetAt, periodSeconds: $0.periodSeconds)
            }
            let awaitingRefresh = target.usedPercentage != nil && target.resetAt.map { $0 <= now } == true
            if let accountRestriction = self.accountRestriction {
                blockers.insert(
                    Blocker(limitID: nil, title: accountRestriction, resetAt: nil, periodSeconds: nil), at: 0)
            }
            guard !blockers.isEmpty || awaitingRefresh else { continue }
            let paid = paidCoverage.map { Self.applies($0, limitID: nil, to: target) } ?? false
            statuses[target.id] = Status(
                blockers: blockers, awaitingRefresh: awaitingRefresh,
                canUsePaidCredits: paid && self.accountRestriction == nil && !blockers.isEmpty)
        }
    }

    private static func applies(_ coverage: QuotaCoverage, limitID: String?, to target: UsageLimit) -> Bool {
        if limitID == target.id { return true }
        switch coverage {
        case .shared: return true
        case .baseGroup, .group: return coverage == target.coverage
        case .isolated: return false
        }
    }

    subscript(id: String) -> Status? { statuses[id] }

    func nextReset(after now: Date) -> Date? {
        limits.compactMap(\.resetAt).filter { $0 > now }.min()
    }

    func row(for id: String) -> Row? {
        statuses[id].map { Row(status: $0, isExhausted: $0.blocks(id)) }
    }

    func row(legacyKey: String, slot: String? = nil) -> Row? {
        limits.first { $0.legacyKey == legacyKey && (slot == nil || $0.windowSlot == slot) }
            .flatMap { row(for: $0.id) }
    }

    var affectedStatuses: [Status] { limits.compactMap { statuses[$0.id] } }

    func isExhausted(periodSeconds: Int) -> Bool {
        limits.contains { limit in
            limit.periodSeconds == periodSeconds && (limit.coverage == .shared || limit.coverage == .baseGroup)
                && statuses[limit.id]?.blocks(limit.id) == true
        }
    }
}
