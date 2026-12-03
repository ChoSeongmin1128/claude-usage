import Foundation

// MARK: - Context

/// Catalog가 섹션을 만들 때 참조하는 provider-공통 데이터.
/// PopoverViewModel에서 조립해서 넘깁니다.
struct UsageItemContext {
    let density: PopoverDensity
    let settings: AppSettings

    let claudeUsage: ClaudeUsageResponse?
    let claudeOverage: OverageSpendLimitResponse?

    let codexUsage: CodexUsageResponse?
    let codexError: APIError?
    var claudeOverageUpdatedAt: Date? = nil
    var claudeOverageIsStale = false
    var claudeResetCredits: ClaudeResetCreditPresentation = .unknown
    var resetCreditNewness: [PopoverService: Bool] = [:]
    var resetCreditReceipts: [PopoverService: ResetCreditSeenReceipt] = [:]
    var quotaAvailability: QuotaAvailability = .empty

    func resetCreditsSection(id: String, service: PopoverService, summary: ResetCreditSummary?)
        -> PopoverDisplaySection?
    {
        guard let summary else { return nil }
        return PopoverDisplaySection(
            id: id, kind: .resetCredits, importance: .primary,
            payload: .resetCredits(
                PopoverResetCreditsSectionData(
                    summary: summary, isNew: resetCreditNewness[service] ?? false,
                    receipt: resetCreditReceipts[service],
                    availability: quotaAvailability
                )))
    }
}

// MARK: - Catalog protocol

/// Provider별 팝오버 항목 정의.
/// - `providerID`는 `PopoverService.rawValue`와 일치해야 합니다.
/// - `defaultItems`가 "내가 지원하는 항목 ID 전체 + 기본 visibility"를 선언합니다.
/// - `section(for:context:)`가 항목 ID를 화면 섹션으로 변환합니다.
protocol UsageItemCatalog {
    var providerID: String { get }
    var defaultItems: [PopoverItemConfig] { get }
    var defaultHoverItems: [PopoverItemConfig] { get }
    func displayName(for itemID: String) -> String?
    func section(for itemID: String, context: UsageItemContext) -> PopoverDisplaySection?
    func expandedSections(for itemID: String, context: UsageItemContext) -> [PopoverDisplaySection]
    /// 이 provider의 사용량 payload가 context에 실려 있는지 (미로딩/오류 상태 구분용)
    func hasPayload(context: UsageItemContext) -> Bool
}

extension UsageItemCatalog {
    var supportedIDs: [String] { defaultItems.map(\.id) }

    /// 저장된 항목 배열을 지원 ID 기준으로 정규화합니다.
    /// - 미지원 ID 제거
    /// - 중복 제거
    /// - 누락된 지원 ID는 기본 visibility로, 카탈로그 기본 순서상 위치에 삽입
    ///   (끝에 몰아붙이면 새 항목이 생길 때마다 사용자 목록 순서가 어긋난다)
    func normalized(_ items: [PopoverItemConfig]) -> [PopoverItemConfig] {
        let supported = Set(supportedIDs)

        var seen = Set<String>()
        var result: [PopoverItemConfig] = []
        result.reserveCapacity(defaultItems.count)

        for item in items {
            guard supported.contains(item.id), !seen.contains(item.id) else { continue }
            seen.insert(item.id)
            result.append(item)
        }

        for (defaultIndex, config) in defaultItems.enumerated() where !seen.contains(config.id) {
            // 기본 순서상 이 항목보다 앞에 오는 항목들 중, 사용자 목록에 존재하는
            // 마지막 항목 바로 뒤에 삽입한다.
            let precedingIDs = Set(defaultItems[..<defaultIndex].map(\.id))
            let insertIndex = result.lastIndex(where: { precedingIDs.contains($0.id) }).map { $0 + 1 } ?? 0
            result.insert(PopoverItemConfig(id: config.id, visible: config.visible), at: insertIndex)
            seen.insert(config.id)
        }

        return result.isEmpty ? defaultItems : result
    }

    /// 프로바이더 데이터는 정상 수신됐는데 표시할 내용이 없는 항목 ID 목록.
    /// 설정 UI가 "지금 플랜/응답에는 이 항목이 없다"는 안내를 붙이는 데 사용한다.
    func unavailableItemIDs(context: UsageItemContext) -> Set<String> {
        guard hasPayload(context: context) else { return [] }
        return Set(supportedIDs.filter { expandedSections(for: $0, context: context).isEmpty })
    }

    /// Visible 항목만 순서대로 섹션으로 변환.
    func sections(from items: [PopoverItemConfig], context: UsageItemContext) -> [PopoverDisplaySection] {
        items
            .filter(\.visible)
            .flatMap { expandedSections(for: $0.id, context: context) }
    }

    func expandedSections(for itemID: String, context: UsageItemContext) -> [PopoverDisplaySection] {
        if let single = section(for: itemID, context: context) {
            return [single]
        }
        return []
    }
}

// MARK: - Registry

enum UsageItemCatalogRegistry {
    static let all: [any UsageItemCatalog] = [
        ClaudeItemCatalog(),
        CodexItemCatalog(),
    ]

    static func catalog(
        for service: PopoverService
    ) -> (any UsageItemCatalog)? {
        switch service {
        case .claude: return ClaudeItemCatalog()
        case .codex: return CodexItemCatalog()
        case .antigravity: return nil
        }
    }

    static func catalog(forProviderID id: String) -> (any UsageItemCatalog)? {
        guard let service = PopoverService(rawValue: id) else { return nil }
        return catalog(for: service)
    }
}

// MARK: - Claude

struct ClaudeItemCatalog: UsageItemCatalog {
    let providerID = PopoverService.claude.rawValue

    func hasPayload(context: UsageItemContext) -> Bool {
        context.claudeUsage != nil
    }

    let defaultItems: [PopoverItemConfig] = [
        PopoverItemConfig(id: "currentSession", visible: true),
        PopoverItemConfig(id: "weeklyLimit", visible: true),
        PopoverItemConfig(id: "modelUsage", visible: true),
        PopoverItemConfig(id: "overageUsage", visible: true),
        PopoverItemConfig(id: "claudeResetCredits", visible: true),
    ]

    var defaultHoverItems: [PopoverItemConfig] {
        defaultItems.map { PopoverItemConfig(id: $0.id, visible: ["currentSession", "weeklyLimit"].contains($0.id)) }
    }

    func displayName(for itemID: String) -> String? {
        switch itemID {
        case "currentSession": return "5시간 한도"
        case "weeklyLimit": return "주간 한도"
        case "modelUsage": return "모델별 주간 한도"
        case "claudeResetCredits": return "초기화권"
        case "overageUsage": return "추가 사용량"
        default: return nil
        }
    }

    func section(for itemID: String, context: UsageItemContext) -> PopoverDisplaySection? {
        switch itemID {
        case "currentSession":
            guard let fiveHour = context.claudeUsage?.fiveHour else { return nil }
            return PopoverDisplaySection(
                id: "currentSession",
                kind: .usage,
                importance: .primary,
                payload: .usage(
                    PopoverUsageSectionData(
                        title: "5시간 한도",
                        compactLabel: "5시간",
                        percentage: fiveHour.utilization,
                        resetAt: fiveHour.resetsAt,
                        isWeekly: false,
                        timeFormatStyle: context.settings.timeFormat,
                        basis: context.settings.usageValueBasis(for: .claude),
                        pace: UsagePaceWindow(resetAtISO: fiveHour.resetsAt, lengthSeconds: UsageWindowLength.fiveHour),
                        quota: context.quotaAvailability.row(legacyKey: "fiveHour")
                    )
                )
            )

        case "weeklyLimit":
            guard let sevenDay = context.claudeUsage?.sevenDay else { return nil }
            return PopoverDisplaySection(
                id: "weeklyLimit",
                kind: .usage,
                importance: .primary,
                payload: .usage(
                    PopoverUsageSectionData(
                        title: "주간 한도",
                        compactLabel: "주간",
                        percentage: sevenDay.utilization,
                        resetAt: sevenDay.resetsAt,
                        isWeekly: true,
                        timeFormatStyle: context.settings.timeFormat,
                        basis: context.settings.usageValueBasis(for: .claude),
                        pace: UsagePaceWindow(resetAtISO: sevenDay.resetsAt, lengthSeconds: UsageWindowLength.weekly),
                        quota: context.quotaAvailability.row(legacyKey: "weekly")
                    )
                )
            )

        case "modelUsage":
            // 모델 한도는 공통 quota 목록에서 동적으로 확장합니다.
            return nil // expandedSections(...)에서 처리

        case "claudeResetCredits":
            guard context.claudeUsage != nil || context.claudeResetCredits != .unknown else { return nil }
            return context.resetCreditsSection(
                id: itemID, service: .claude, summary: context.claudeResetCredits.currentSummary)
                ?? PopoverDisplaySection(
                    id: itemID, kind: .status, importance: .primary,
                    payload: .status(
                        .init(
                            title: "초기화권", error: nil, statusText: context.claudeResetCredits.statusText,
                            usesMetricRowHeight: true)))

        case "overageUsage":
            guard let overage = context.claudeOverage, overage.isEnabled else { return nil }
            return PopoverDisplaySection(
                id: "overageUsage",
                kind: .overage,
                importance: .primary,
                payload: .overage(
                    PopoverOverageSectionData(
                        overage: overage, updatedAt: context.claudeOverageUpdatedAt,
                        isStale: context.claudeOverageIsStale))
            )

        default:
            return nil
        }
    }

    /// 일부 항목은 1:N으로 확장됩니다 (예: modelUsage → 모델별 주간 한도 N개).
    /// 기본 `section(for:)`로 처리 불가능한 경우 이 함수가 섹션 배열을 생성합니다.
    func expandedSections(for itemID: String, context: UsageItemContext) -> [PopoverDisplaySection] {
        switch itemID {
        case "modelUsage":
            guard let usage = context.claudeUsage else { return [] }
            return UsageLimitCatalog.claude(usage).filter { $0.isModelScoped }.compactMap { limit in
                guard let percentage = limit.usedPercentage else { return nil }
                return PopoverDisplaySection(
                    id: limit.id, kind: .usage, importance: .primary,
                    payload: .usage(
                        PopoverUsageSectionData(
                            title: limit.shortTitle, compactLabel: limit.shortTitle, percentage: percentage,
                            resetAt: limit.resetAt.map { ISO8601DateFormatter().string(from: $0) },
                            isWeekly: true, timeFormatStyle: context.settings.timeFormat,
                            basis: context.settings.usageValueBasis(for: .claude), pace: limit.paceWindow,
                            quota: context.quotaAvailability.row(for: limit.id))))
            }

        default:
            if let single = section(for: itemID, context: context) {
                return [single]
            }
            return []
        }
    }


}

// MARK: - Codex

struct CodexItemCatalog: UsageItemCatalog {
    let providerID = PopoverService.codex.rawValue

    func hasPayload(context: UsageItemContext) -> Bool {
        context.codexUsage != nil
    }

    let defaultItems: [PopoverItemConfig] = [
        PopoverItemConfig(id: "codexPrimary", visible: true),
        PopoverItemConfig(id: "codexSecondary", visible: true),
        PopoverItemConfig(id: "codexModelLimits", visible: true),
        PopoverItemConfig(id: "codexSpendLimit", visible: true),
        PopoverItemConfig(id: "codexCredits", visible: true),
        PopoverItemConfig(id: "codexResetCredits", visible: true),
    ]

    func displayName(for itemID: String) -> String? {
        switch itemID {
        case "codexPrimary": return "5시간 한도"
        case "codexSecondary": return "주간 한도"
        case "codexSpendLimit": return "월 사용 한도"
        case "codexModelLimits": return "모델별 한도"
        case "codexResetCredits": return "초기화권"
        case "codexCredits": return "크레딧 잔액"
        default: return nil
        }
    }

    var defaultHoverItems: [PopoverItemConfig] {
        defaultItems.map { PopoverItemConfig(id: $0.id, visible: ["codexPrimary", "codexSecondary"].contains($0.id)) }
    }

    /// Project the current account's supported settings without rewriting saved preferences.
    func settingsItems(from items: [PopoverItemConfig], usage: CodexUsageResponse?) -> [PopoverItemConfig] {
        guard let usage else { return items.filter { $0.id != "codexSpendLimit" } }
        return items.filter { item in
            switch item.id {
            case "codexPrimary": return usage.sessionWindow != nil
            case "codexSecondary": return usage.weeklyWindow != nil
            case "codexModelLimits":
                return UsageLimitCatalog.codex(usage).contains { $0.isModelScoped && $0.usedPercentage != nil }
            case "codexSpendLimit":
                return usage.supportsMonthlyLimit
            case "codexCredits": return usage.credits != nil
            case "codexResetCredits": return usage.resetCredits != nil
            default: return false
            }
        }
    }

    /// codexModelLimits 는 additional_rate_limits 항목 수만큼 1:N 확장됩니다.
    func expandedSections(for itemID: String, context: UsageItemContext) -> [PopoverDisplaySection] {
        switch itemID {
        case "codexModelLimits":
            guard let usage = context.codexUsage else { return [] }
            return UsageLimitCatalog.codex(usage).filter { $0.isModelScoped }.compactMap { limit in
                guard let percentage = limit.usedPercentage else { return nil }
                return PopoverDisplaySection(
                    id: limit.id, kind: .usage, importance: .primary,
                    payload: .usage(
                        PopoverUsageSectionData(
                            title: limit.title, compactLabel: limit.title, percentage: percentage,
                            resetAt: limit.resetAt.map { ISO8601DateFormatter().string(from: $0) },
                            isWeekly: (limit.periodSeconds ?? 0) >= 86_400,
                            timeFormatStyle: context.settings.codexTimeFormat,
                            basis: context.settings.usageValueBasis(for: .codex), pace: limit.paceWindow,
                            quota: context.quotaAvailability.row(for: limit.id))))
            }

        default:
            if let single = section(for: itemID, context: context) {
                return [single]
            }
            return []
        }
    }

    func section(for itemID: String, context: UsageItemContext) -> PopoverDisplaySection? {
        switch itemID {
        case "codexPrimary":
            // 위치(primary/secondary)가 아니라 창 길이로 분류한다 —
            // 2026-07 개편으로 주간 창이 primary 자리에 오기 때문.
            if let measurement = context.codexUsage?.sessionWindowWithSourceSlot {
                let window = measurement.window
                return PopoverDisplaySection(
                    id: "codexPrimary",
                    kind: .usage,
                    importance: .primary,
                    payload: .usage(
                        PopoverUsageSectionData(
                            title: window.adaptiveTitle(expectedSeconds: 5 * 3600, fallback: "5시간 한도"),
                            compactLabel: window.adaptiveCompactLabel(expectedSeconds: 5 * 3600, fallback: "5시간"),
                            percentage: window.utilization,
                            resetAt: window.resetAtISO,
                            isWeekly: false,
                            timeFormatStyle: context.settings.codexTimeFormat,
                            basis: context.settings.usageValueBasis(for: .codex),
                            pace: window.paceWindow,
                            quota: context.quotaAvailability.row(legacyKey: "base", slot: measurement.slot)
                        )
                    )
                )
            } else if context.codexUsage != nil {
                // 사용량 응답은 정상인데 세션 성격 창이 없는 경우(주간 전용 개편) — 행을 숨긴다.
                return nil
            } else {
                return PopoverDisplaySection(
                    id: "codexPrimary-status",
                    kind: .status,
                    importance: .primary,
                    payload: .status(PopoverStatusSectionData(title: "5시간 한도", error: context.codexError))
                )
            }

        case "codexSecondary":
            if let measurement = context.codexUsage?.weeklyWindowWithSourceSlot {
                let window = measurement.window
                return PopoverDisplaySection(
                    id: "codexSecondary",
                    kind: .usage,
                    importance: .primary,
                    payload: .usage(
                        PopoverUsageSectionData(
                            title: window.adaptiveTitle(expectedSeconds: 7 * 24 * 3600, fallback: "주간 한도"),
                            compactLabel: window.adaptiveCompactLabel(expectedSeconds: 7 * 24 * 3600, fallback: "주간"),
                            percentage: window.utilization,
                            resetAt: window.resetAtISO,
                            isWeekly: true,
                            timeFormatStyle: context.settings.codexTimeFormat,
                            basis: context.settings.usageValueBasis(for: .codex),
                            pace: window.paceWindow,
                            quota: context.quotaAvailability.row(legacyKey: "base", slot: measurement.slot)
                        )
                    )
                )
            } else if context.codexUsage != nil {
                // 주간 성격 창 자체가 없는 응답 — 오류가 아니라 미제공이므로 행을 숨긴다.
                return nil
            } else {
                return PopoverDisplaySection(
                    id: "codexSecondary-status",
                    kind: .status,
                    importance: .primary,
                    payload: .status(PopoverStatusSectionData(title: "주간 한도", error: context.codexError))
                )
            }

        case "codexSpendLimit":
            guard let usage = context.codexUsage, usage.supportsMonthlyLimit,
                let limit = usage.spendControl?.individualLimit,
                let percentage = limit.usedPercent
            else { return nil }
            let reached = usage.spendControl?.reached == true
            return PopoverDisplaySection(
                id: "codexSpendLimit",
                kind: .usage,
                importance: .primary,
                payload: .usage(
                    PopoverUsageSectionData(
                        title: reached ? "월 사용 한도 · 도달" : "월 사용 한도",
                        compactLabel: "월 한도",
                        percentage: percentage,
                        resetAt: limit.resetAtISO,
                        isWeekly: true,
                        timeFormatStyle: context.settings.codexTimeFormat,
                        basis: context.settings.usageValueBasis(for: .codex)
                    )
                )
            )

        case "codexResetCredits":
            return context.resetCreditsSection(
                id: itemID, service: .codex, summary: ResetCreditSummary.codex(context.codexUsage))

        case "codexCredits":
            if let credits = context.codexUsage?.credits {
                // 크레딧을 실제로 쓰는 계정에서만 표시 — has_credits=false, 잔액 0 이면
                // "$0.00" 은 정보가 아니라 노이즈다. (실계정 응답 기준)
                let balance = credits.balance ?? 0
                guard credits.unlimited || credits.hasCredits || balance > 0 else { return nil }
                return PopoverDisplaySection(
                    id: "codexCredits",
                    kind: .credits,
                    importance: .primary,
                    payload: .credits(
                        PopoverCreditsSectionData(
                            credits: credits, rateCardURL: context.codexUsage?.workspaceRateCardURL))
                )
            } else if context.codexUsage != nil {
                // 사용량 응답에 크레딧 필드 자체가 없으면 미제공 — 행을 숨긴다.
                return nil
            } else {
                return PopoverDisplaySection(
                    id: "codexCredits-status",
                    kind: .status,
                    importance: .primary,
                    payload: .status(PopoverStatusSectionData(title: "크레딧 잔액", error: context.codexError))
                )
            }

        default:
            return nil
        }
    }
}
