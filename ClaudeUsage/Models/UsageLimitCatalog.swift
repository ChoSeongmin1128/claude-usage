import Foundation

// Persisted quota IDs embed these lengths; changing a value renames saved selections and alert history.
nonisolated enum UsageWindowLength {
    static let fiveHour = 18_000
    static let weekly = 604_800
}

extension AntigravityQuotaCadence {
    nonisolated var lengthSeconds: Int? {
        switch self {
        case .fiveHour: UsageWindowLength.fiveHour
        case .weekly: UsageWindowLength.weekly
        case .unknown: nil
        }
    }
}

/// Verified quota data before any surface's visibility/order filters. Credit
/// balances and reset-credit counts intentionally have no adapter here.
nonisolated struct UsageLimit: Identifiable, Equatable, Sendable {
    let id: String
    let provider: PopoverService
    let title: String
    let shortTitle: String
    let scope: String
    let periodSeconds: Int?
    let usedPercentage: Double?
    let resetAt: Date?
    let isIdentifiable: Bool
    let legacyKey: String?
    var windowSlot: String? = nil
    var coverage: QuotaCoverage = .isolated

    var isModelScoped: Bool { scope.hasPrefix("model:") || scope.hasPrefix("model-name:") }

    var canNotify: Bool { isIdentifiable && usedPercentage != nil }

    func unavailable() -> Self {
        Self(
            id: id, provider: provider, title: title, shortTitle: shortTitle, scope: scope,
            periodSeconds: periodSeconds,
            usedPercentage: nil, resetAt: resetAt, isIdentifiable: isIdentifiable, legacyKey: legacyKey,
            windowSlot: windowSlot, coverage: coverage)
    }
}

nonisolated enum UsageLimitCatalog {
    static func claude(_ usage: ClaudeUsageResponse) -> [UsageLimit] {
        var result: [UsageLimit] = []
        if let fiveHour = usage.fiveHour {
            result.append(
                make(
                    provider: .claude, scope: "five_hour", period: UsageWindowLength.fiveHour,
                    title: "5시간", used: fiveHour.utilization,
                    reset: date(fiveHour.resetsAt), legacy: "fiveHour", coverage: .shared))
        }
        if let weekly = usage.sevenDay {
            result.append(
                make(
                    provider: .claude, scope: "seven_day", period: UsageWindowLength.weekly,
                    title: "주간", used: weekly.utilization, reset: date(weekly.resetsAt), legacy: "weekly",
                    coverage: .shared))
        }
        let models = usage.modelWeeklyWindows
        let names = Dictionary(grouping: models, by: { canonicalModelName($0.modelName) })
        result += models.map { window in
            let name = canonicalModelName(window.modelName)
            // Claude legitimately sends null model IDs. A unique upstream model
            // name within this weekly scope is the fallback, not a translated UI label.
            let scope = window.sourceID.map { "model:\($0)" } ?? "model-name:\(name)"
            return make(
                provider: .claude, scope: scope, period: UsageWindowLength.weekly,
                title: "\(window.modelName) · 주간", shortTitle: window.modelName, used: window.utilization,
                reset: date(window.resetsAt),
                identifiable: window.sourceID != nil || names[name]?.count == 1)
        }
        return checked(result)
    }

    static func codex(_ usage: CodexUsageResponse) -> [UsageLimit] {
        var result = codexWindows(
            usage.rateLimit, scope: "general", title: nil, identifiable: true, legacy: "base", coverage: .baseGroup)
        for limit in usage.additionalRateLimits {
            let sourceID = nonempty(limit.meteredFeature)
            let name = nonempty(limit.limitName) ?? sourceID ?? "추가 한도"
            result += codexWindows(
                limit.rateLimit, scope: "model:\(sourceID ?? name)", title: name,
                identifiable: sourceID != nil, legacy: nil,
                coverage: sourceID.map { .group($0) } ?? .isolated)
        }
        return checked(result)
    }

    static func comparisonFallback(_ usage: UsageAccountUsage, service: PopoverService) -> [UsageLimit] {
        [
            (usage.fiveHour, "fiveHour", "5시간", UsageWindowLength.fiveHour),
            (usage.weekly, "weekly", "주간", UsageWindowLength.weekly),
        ].compactMap { window, key, title, duration in
            guard let window else { return nil }
            return make(
                provider: service, scope: key, period: window.lengthSeconds ?? duration, title: title,
                used: window.usedPercent, reset: window.resetsAt, legacy: key)
        }
    }

    static func antigravity(_ snapshot: AntigravityQuotaSnapshot) -> [UsageLimit] {
        checked(
            snapshot.lanes.map { lane in
                let scope: String
                let coverage: QuotaCoverage
                switch lane.scope {
                case .gemini:
                    scope = "Gemini"
                    coverage = .group("gemini")
                case .thirdPartyModels:
                    scope = "Claude·GPT"
                    coverage = .group("thirdParty")
                case .unknown(let id, let label):
                    scope = label ?? id
                    coverage = .isolated
                }
                let period = lane.cadence.lengthSeconds
                let cadence: String
                switch lane.cadence {
                case .fiveHour: cadence = "5시간"
                case .weekly: cadence = "주간"
                case .unknown(let raw): cadence = raw
                }
                let used: Double? =
                    lane.availability == .available
                    ? lane.remainingFraction.flatMap { $0.isFinite && (0...1).contains($0) ? (1 - $0) * 100 : nil }
                    : nil
                return make(
                    provider: .antigravity, scope: lane.id.rawValue, period: period,
                    title: "\(scope) · \(cadence)", used: used, reset: lane.resetAt,
                    identifiable: lane.id.hasStableDisplayIdentifierShape, legacy: lane.id.rawValue,
                    coverage: period == nil || lane.availability != .available ? .isolated : coverage)
            })
    }

    static func isBasicID(_ id: String, provider: AppProviderKind) -> Bool {
        guard let (scope, window) = storedComponents(id, provider: provider) else { return false }
        switch provider {
        case .claude:
            return (scope == "five_hour" && window == "18000")
                || (scope == "seven_day" && window == "604800")
        case .codex:
            guard scope == "general" else { return false }
            if ["primary", "secondary"].contains(window) { return true }
            guard let period = Int(window), period > 0 else { return false }
            return String(period) == window
        case .antigravity:
            return false
        }
    }

    private static func storedComponents(_ id: String, provider: AppProviderKind) -> (String, String)? {
        let encoded = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard encoded.count == 4 else { return nil }
        let decoded = encoded.compactMap { $0.removingPercentEncoding }
        guard decoded.count == encoded.count, encodedIdentifier(decoded) == id,
            decoded[0] == "quota-v1", decoded[1] == provider.rawValue
        else { return nil }
        return (decoded[2], decoded[3])
    }

    static func unavailableNotificationTarget(_ id: String, service: PopoverService) -> UsageLimit? {
        guard let (scope, window) = storedComponents(id, provider: service.providerKind) else { return nil }
        let period = Int(window).flatMap { $0 > 0 ? $0 : nil }
        let interval = period.map(periodTitle)
        let title: String
        switch scope {
        case "five_hour", "seven_day", "general": title = interval ?? "한도"
        default:
            let label = scope.split(separator: ":", maxSplits: 1).last.map(String.init) ?? scope
            title = [label, interval].compactMap { $0 }.joined(separator: " · ")
        }
        return UsageLimit(
            id: id, provider: service, title: title, shortTitle: title, scope: scope,
            periodSeconds: period, usedPercentage: nil, resetAt: nil, isIdentifiable: true, legacyKey: nil)
    }

    private static func encodedIdentifier(_ components: [String]) -> String {
        components.map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }.joined(separator: "/")
    }

    private static func codexWindows(
        _ limit: CodexRateLimit?, scope: String, title: String?,
        identifiable: Bool, legacy: String?, coverage: QuotaCoverage
    ) -> [UsageLimit] {
        [("primary", limit?.primaryWindow), ("secondary", limit?.secondaryWindow)].compactMap { slot, window in
            guard let window else { return nil }
            let duration = window.limitWindowSeconds.flatMap { $0 > 0 ? $0 : nil }
            let period = duration.map(periodTitle) ?? (slot == "primary" ? "기본 (주기 모름)" : "보조 (주기 모름)")
            return make(
                provider: .codex, scope: scope, period: duration,
                unknownPeriodKey: slot,
                title: [title, period].compactMap { $0 }.joined(separator: " · "),
                used: window.usedPercent, reset: window.resetAt.map(Date.init(timeIntervalSince1970:)),
                identifiable: identifiable && (window.limitWindowSeconds == nil || duration != nil), legacy: legacy,
                slot: slot, coverage: coverage)
        }
    }

    static func periodTitle(_ seconds: Int) -> String {
        if seconds == 604_800 { return "주간" }
        if seconds % 86_400 == 0 { return "\(seconds / 86_400)일" }
        if seconds % 3_600 == 0 { return "\(seconds / 3_600)시간" }
        if seconds % 60 == 0 { return "\(seconds / 60)분" }
        return "\(seconds)초"
    }

    private static func make(
        provider: PopoverService, scope: String, period: Int?, unknownPeriodKey: String = "unknown",
        title: String, shortTitle: String? = nil, used: Double?, reset: Date?, identifiable: Bool = true,
        legacy: String? = nil, slot: String? = nil, coverage: QuotaCoverage = .isolated
    ) -> UsageLimit {
        let id = encodedIdentifier(["quota-v1", provider.rawValue, scope, period.map(String.init) ?? unknownPeriodKey])
        return UsageLimit(
            id: id, provider: provider, title: title, shortTitle: shortTitle ?? title, scope: scope,
            periodSeconds: period,
            usedPercentage: used.flatMap { $0.isFinite && $0 >= 0 ? min(100, $0) : nil },
            resetAt: reset.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil },
            isIdentifiable: identifiable, legacyKey: legacy, windowSlot: slot, coverage: coverage)
    }

    /// Conflicting upstream IDs cannot share a persisted selection or alert history.
    private static func checked(_ limits: [UsageLimit]) -> [UsageLimit] {
        var result: [UsageLimit] = []
        let grouped = Dictionary(grouping: limits, by: \.id)
        var seen: Set<String> = []
        for limit in limits where seen.insert(limit.id).inserted {
            let matches = grouped[limit.id] ?? []
            guard let first = matches.first else { continue }
            if matches.count == 1 {
                result.append(first)
            } else {
                result.append(
                    UsageLimit(
                        id: first.id, provider: first.provider, title: first.title + " · 식별 충돌",
                        shortTitle: first.shortTitle, scope: first.scope, periodSeconds: first.periodSeconds,
                        usedPercentage: nil,
                        resetAt: nil, isIdentifiable: false, legacyKey: nil, windowSlot: first.windowSlot))
            }
        }
        return result
    }

    private static func canonicalModelName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private static func nonempty(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
    private static func date(_ value: String?) -> Date? { value.flatMap(TimeFormatter.parseISO8601) }
}
