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
    case accountQuotaGroup
    case accountResetCredits
}

/// 여러 계정 화면의 한 계정 줄. 숫자는 게이지에만, 줄에는 상태와 시간만 쓴다.
struct PopoverAccountRowData: Identifiable, Equatable {
    let id: String
    let service: PopoverService
    let name: String
    let status: UsageAccountState.Status
    let usage: UsageAccountUsage?
    let fetchedAt: Date?
    let isRuntime: Bool
    let basis: UsageValueBasis
    var email: String?
    var scopeName: String?
    var resetCreditSummary: ResetCreditSummary?
    var resetCreditIsNew = false
    var resetCreditReceipt: ResetCreditSeenReceipt?
    var comparisonExpiresAt: Date?
    var quotaAvailability: QuotaAvailability = .empty
    var codexSessionSlot: String?
    var codexWeeklySlot: String?

    func quota(weekly: Bool) -> QuotaAvailability.Row? {
        switch service {
        case .claude:
            return quotaAvailability.row(legacyKey: weekly ? "weekly" : "fiveHour")
        case .codex:
            guard let slot = weekly ? codexWeeklySlot : codexSessionSlot else { return nil }
            return quotaAvailability.row(legacyKey: "base", slot: slot)
        case .antigravity:
            return nil
        }
    }
}

/// 여러 계정을 켜고 계정이 2개 이상일 때 팝오버에 넘기는 계정 목록
struct MultiAccountPresentation: Equatable {
    let service: PopoverService
    let rows: [PopoverAccountRowData]

    func sections(
        for itemID: String, runtimeSections: [PopoverDisplaySection], timeStyle: TimeFormatStyle
    ) -> [PopoverDisplaySection] {
        let weekly: Bool
        switch (service, itemID) {
        case (.claude, "currentSession"), (.codex, "codexPrimary"): weekly = false
        case (.claude, "weeklyLimit"), (.codex, "codexSecondary"): weekly = true
        case (.claude, "claudeResetCredits"), (.codex, "codexResetCredits"):
            return resetCreditSections(for: itemID)
        default: return rows.contains(where: \.isRuntime) ? runtimeSections : []
        }
        let runtimeMetric = runtimeSections.compactMap { section -> PopoverUsageSectionData? in
            if case .usage(let metric) = section.payload { return metric }
            return nil
        }.first
        let entries = labeledRows.map { row, label in
            AccountQuotaGroup.Entry(
                row: row, label: label, window: weekly ? row.usage?.weekly : row.usage?.fiveHour)
        }
        guard entries.contains(where: { $0.window != nil || $0.row.usage == nil }) else { return [] }
        let group = AccountQuotaGroup(
            service: service, weekly: weekly, entries: entries, timeStyle: timeStyle, runtimeMetric: runtimeMetric)
        return [.init(id: itemID, kind: .accountQuotaGroup, importance: .primary, payload: .accountQuotaGroup(group))]
    }

    private var labeledRows: [(PopoverAccountRowData, String)] {
        let names = Dictionary(grouping: rows, by: { $0.scopeName ?? $0.name })
        return rows.map { row in
            let name = row.scopeName ?? row.name
            if (names[name]?.count ?? 0) > 1, let email = row.email {
                return (row, name + " / " + email)
            }
            return (row, name)
        }
    }

    private func resetCreditSections(for itemID: String) -> [PopoverDisplaySection] {
        guard rows.contains(where: { $0.resetCreditSummary != nil }) else { return [] }
        let entries = labeledRows.map { row, label in
            let credits = row.resetCreditSummary.map {
                PopoverResetCreditsSectionData(
                    summary: $0, isNew: row.resetCreditIsNew, receipt: row.resetCreditReceipt,
                    availability: row.quotaAvailability)
            }
            return AccountResetCreditGroup.Entry(row: row, label: label, credits: credits)
        }
        return [
            .init(
                id: itemID, kind: .accountResetCredits, importance: .primary,
                payload: .accountResetCredits(AccountResetCreditGroup(entries: entries)))
        ]
    }
}

struct AccountQuotaGroup {
    struct Entry: Identifiable {
        let row: PopoverAccountRowData
        let label: String
        let window: UsageAccountUsage.Window?
        var id: String { row.id }
    }
    let service: PopoverService
    let weekly: Bool
    let entries: [Entry]
    let timeStyle: TimeFormatStyle
    let runtimeMetric: PopoverUsageSectionData?

    var compactRowCount: Int {
        1
            + entries.reduce(0) { rows, entry in
                rows + (entry.window != nil && entry.row.status != .current ? 2 : 1)
            }
    }

    func quota(for entry: Entry) -> QuotaAvailability.Row? {
        entry.row.isRuntime ? runtimeMetric?.quota : entry.row.quota(weekly: weekly)
    }

    var expectedSeconds: Int { weekly ? UsageWindowLength.weekly : UsageWindowLength.fiveHour }
    var periods: Set<Int> { Set(entries.compactMap { $0.window.map { $0.lengthSeconds ?? expectedSeconds } }) }
    var title: String {
        if periods.count > 1 { return weekly ? "장기 한도" : "세션 한도" }
        return UsageLimitCatalog.periodTitle(periods.first ?? expectedSeconds) + " 한도"
    }
}

struct AccountResetCreditGroup {
    struct Entry: Identifiable {
        let row: PopoverAccountRowData
        let label: String
        let credits: PopoverResetCreditsSectionData?
        var id: String { row.id }
        var creditRowCount: Int { credits?.rows.count ?? 0 }
    }

    let entries: [Entry]
    var displayRowCount: Int { 1 + entries.reduce(0) { $0 + 1 + $1.creditRowCount } }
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

    init(
        title: String,
        error: APIError?,
        statusText: String? = nil,
        message: String? = nil
    ) {
        self.title = title
        self.error = error
        self.statusText = statusText
        self.message = message
    }
}

enum PopoverDisplayPayload {
    case usage(PopoverUsageSectionData)
    case credits(PopoverCreditsSectionData)
    case resetCredits(PopoverResetCreditsSectionData)
    case overage(PopoverOverageSectionData)
    case account(PopoverAccountSectionData)
    case status(PopoverStatusSectionData)
    case accountQuotaGroup(AccountQuotaGroup)
    case accountResetCredits(AccountResetCreditGroup)
}

struct PopoverDisplaySection: Identifiable {
    var displayRowCount: Int {
        if case .accountQuotaGroup(let group) = payload { return 1 + group.entries.count }
        if case .accountResetCredits(let group) = payload { return group.displayRowCount }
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

    var isCompact: Bool {
        density.isCompact
    }
}
