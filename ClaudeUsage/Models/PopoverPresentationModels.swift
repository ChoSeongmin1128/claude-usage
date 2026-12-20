import SwiftUI

enum PopoverDensity: Equatable {
    case compact
    case standard

    var isCompact: Bool {
        self == .compact
    }
}

enum PopoverContentPhase {
    case authRequired
    case loading
    case error
    case empty
    case content
}

enum PopoverSectionImportance: Equatable {
    case primary
    case secondary
}

enum PopoverDisplaySectionKind: Equatable {
    case usage
    case credits
    case resetCredits
    case overage
    case account
    case status
    case accountGroup
}

enum PopoverAccountMenuBarSelection {
    case unavailable
    case available
    case selected
}

/// 여러 계정 화면의 한 계정 줄. 숫자는 게이지에만, 줄에는 상태와 시간만 쓴다.
struct PopoverAccountRowData: Identifiable {
    let id: String
    let service: PopoverService
    let name: String
    let status: UsageAccountState.Status
    let usage: UsageAccountUsage?
    let fetchedAt: Date?
    let isRuntime: Bool
    let basis: UsageValueBasis
    var menuBarSelection: PopoverAccountMenuBarSelection = .unavailable
    var email: String?
    var scopeName: String?
    var resetCreditSummary: ResetCreditSummary?
    var previousResetCreditText: String?
    var resetCreditIsNew = false
    var resetCreditReceipt: ResetCreditSeenReceipt?
    var comparisonExpiresAt: Date?
    var canRefreshComparison = false
    var isCheckingUsage = false
    var usageRetryAt: Date?
    var displayPayload: RuntimeProviderPayload?
    var claudeOverage: OverageSpendLimitResponse?
    var claudeOverageUpdatedAt: Date?
    var claudeOverageIsStale = false
    var quotaAvailability: QuotaAvailability = .empty
    var codexSessionSlot: String?
    var codexWeeklySlot: String?

    func comparisonRefreshAvailable(at now: Date) -> Bool {
        canRefreshComparison && !isCheckingUsage
            && AdaptiveRefreshPolicy.manualRefreshBlockedUntil(
                lastCompletedAt: fetchedAt, retryAllowedAt: usageRetryAt, now: now) == nil
    }

    func quota(weekly: Bool) -> QuotaAvailability.Row? {
        guard service != .antigravity else { return nil }
        if service == .codex, displayPayload != nil {
            guard let slot = weekly ? codexWeeklySlot : codexSessionSlot else { return nil }
            return quotaAvailability.row(legacyKey: "base", slot: slot)
        }
        return quotaAvailability.row(legacyKey: weekly ? "weekly" : "fiveHour")
    }
}

/// 여러 계정을 켜고 계정이 2개 이상일 때 팝오버에 넘기는 계정 목록.
struct MultiAccountPresentation {
    let service: PopoverService
    let rows: [PopoverAccountRowData]

    var titledRows: [(row: PopoverAccountRowData, title: String)] {
        let names = Dictionary(grouping: rows, by: { $0.scopeName ?? $0.name })
        return rows.map { row in
            let title = row.scopeName ?? row.name
            if (names[title]?.count ?? 0) > 1, let email = row.email {
                return (row, title + " / " + email)
            }
            return (row, title)
        }
    }
}

struct PopoverAccountGroup {
    let row: PopoverAccountRowData
    let title: String
    let sections: [PopoverDisplaySection]

    var displayRowCount: Int { 1 + sections.reduce(0) { $0 + $1.displayRowCount } }
}

struct PopoverUsageSectionData {
    let title: String
    let compactLabel: String
    let percentage: Double
    let resetAt: String?
    let isWeekly: Bool
    let timeFormatStyle: TimeFormatStyle
    var basis: UsageValueBasis = .used
    var pace: UsagePaceWindow? = nil
    var quota: QuotaAvailability.Row? = nil
}

struct PopoverCreditsSectionData {
    let credits: CodexCredits
    var rateCardURL: URL? = nil
}

enum ClaudeResetCreditPresentation: Equatable {
    case unknown
    case current(ResetCreditSummary)
    case lastConfirmed(count: Int, at: Date)

    var currentSummary: ResetCreditSummary? {
        guard case .current(let summary) = self else { return nil }
        return summary
    }

    var statusText: String {
        guard case .lastConfirmed(let count, let date) = self else { return "미확인" }
        return "마지막 확인 \(count)개 / \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}

struct PopoverResetCreditsSectionData {
    let summary: ResetCreditSummary
    let isNew: Bool
    let receipt: ResetCreditSeenReceipt?
    let rows: [ResetCreditRows.Row]

    init(
        summary: ResetCreditSummary, isNew: Bool, receipt: ResetCreditSeenReceipt? = nil,
        availability: QuotaAvailability = .empty
    ) {
        self.summary = summary
        self.isNew = isNew
        self.receipt = receipt
        rows = ResetCreditRows.make(summary: summary, availability: availability)
    }
}

struct PopoverOverageSectionData {
    let overage: OverageSpendLimitResponse
    var updatedAt: Date? = nil
    var isStale = false
}

struct PopoverAccountSectionData {
    let title: String
    let email: String?
    let plan: String?
    let systemIcon: String
}

struct PopoverStatusSectionData {
    let title: String
    let error: APIError?

    /// Optional explicit state text for non-error statuses. When nil, the view
    /// falls back to the provider's generic empty/error copy.
    let statusText: String?
    let message: String?
    let usesMetricRowHeight: Bool

    init(
        title: String,
        error: APIError?,
        statusText: String? = nil,
        message: String? = nil,
        usesMetricRowHeight: Bool = false
    ) {
        self.title = title
        self.error = error
        self.statusText = statusText
        self.message = message
        self.usesMetricRowHeight = usesMetricRowHeight
    }
}

enum PopoverDisplayPayload {
    case usage(PopoverUsageSectionData)
    case credits(PopoverCreditsSectionData)
    case resetCredits(PopoverResetCreditsSectionData)
    case overage(PopoverOverageSectionData)
    case account(PopoverAccountSectionData)
    case status(PopoverStatusSectionData)
    case accountGroup(PopoverAccountGroup)
}

struct PopoverDisplaySection: Identifiable {
    var displayRowCount: Int {
        if case .accountGroup(let group) = payload { return group.displayRowCount }
        if case .resetCredits(let data) = payload { return data.rows.count }
        return 1
    }

    let id: String
    let kind: PopoverDisplaySectionKind
    let importance: PopoverSectionImportance
    let payload: PopoverDisplayPayload
}

struct PopoverLayoutSpec: Equatable {
    let density: PopoverDensity
    let phase: PopoverContentPhase
    let size: CGSize
    let bodyContentHeight: CGFloat
    let bodyViewportHeight: CGFloat
    /// Scroll policy belongs to the final layout, not the animated native viewport.
    let scrollsBody: Bool
    let bodyInsets: EdgeInsets
    let contentBottomSpacing: CGFloat
    let sectionSpacing: CGFloat
    var compactIdentityHeight: CGFloat = 0
    var designIntroductionHeight: CGFloat = 0
    var hasAccountGroups = false

    var isCompact: Bool {
        density.isCompact
    }
}
