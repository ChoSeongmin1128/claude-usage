import SwiftUI

struct AccountBadge: Hashable {
    let title: String
    let help: String
}

struct AccountBadgeView: View {
    let badge: AccountBadge

    var body: some View {
        HStack(spacing: 3) {
            Circle().fill(Color.secondary.opacity(0.6)).frame(width: 5, height: 5)
            Text(badge.title)
        }
        .font(AppDesign.Typography.caption2)
        .foregroundStyle(AppDesign.Text.secondary)
        .help(badge.help)
    }
}

/// 메뉴바와 팝오버 큰 카드가 쓰는 계정. 출처 배지(기본 로그인, CLI, 웹)와 따로 붙인다.
struct InUseAccountLabel: View {
    var body: some View {
        HStack(spacing: 3) {
            Circle().fill(Color.green).frame(width: 5, height: 5)
            Text("사용 중")
        }
        .font(AppDesign.Typography.caption2)
        .foregroundStyle(AppDesign.Text.secondary)
        .help("메뉴바와 팝오버에 나오는 계정")
    }
}

nonisolated struct OtherAccountStatusPresentation: Equatable {
    let status: UsageAccountState.Status
    let lastSuccessAge: String?

    init(status: UsageAccountState.Status, fetchedAt: Date?, now: Date = Date()) {
        self.status = status
        if let fetchedAt, TimeFormatter.validatedResetDate(fetchedAt) != nil,
            TimeFormatter.validatedResetDate(now) != nil
        {
            lastSuccessAge = TimeFormatter.elapsed(since: fetchedAt, now: now)
        } else {
            lastSuccessAge = nil
        }
    }

    var stateLabel: String {
        switch status {
        case .current: "현재 값"
        case .stale: UsageStatusLabel.previousValue
        case .archived: "보관"
        case .checking: "확인 중"
        case .failed: "확인 실패"
        case .loginExpired: "로그인 만료"
        case .needsPermission: "허용 필요"
        case .executableNotFound: "Claude Code 없음"
        }
    }

    var compactText: String? {
        switch status {
        case .stale, .archived:
            lastSuccessAge.map { "\(stateLabel) / \($0)" } ?? stateLabel
        default:
            nil
        }
    }

    var accessibilityState: String {
        let confirmation = lastSuccessAge.map { "마지막 성공 확인 \($0)" } ?? "마지막 성공 확인 시각 미확인"
        return "\(stateLabel), \(confirmation)"
    }


}

/// The existing single-account meters are also used for each scope of a shared limit.
struct AccountQuotaGroupView: View {
    let group: AccountQuotaGroup
    let density: PopoverDensity

    var body: some View {
        VStack(
            alignment: .leading,
            spacing: density.isCompact
                ? PopoverLayoutMetrics.compactSectionSpacing : PopoverLayoutMetrics.standardLaneSpacing
        ) {
            Text(group.title)
                .font(AppDesign.Typography.subheadline.weight(.semibold))
                .frame(height: PopoverLayoutMetrics.standardGroupHeaderHeight)
                .accessibilityAddTraits(.isHeader)
            ForEach(group.entries) { entry in
                meter(entry)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func meter(_ entry: AccountQuotaGroup.Entry) -> some View {
        let row = entry.row
        let pace = row.isRuntime ? group.runtimeMetric?.pace : nil
        let quota = group.quota(for: entry)
        let reset = entry.window?.resetsAt.flatMap(TimeFormatter.validatedResetDate)?.ISO8601Format()
        let status = OtherAccountStatusPresentation(status: row.status, fetchedAt: row.fetchedAt)
        let state = row.status == .current ? nil : (status.compactText ?? status.stateLabel)
        let resetText = reset.flatMap {
            TimeFormatter.formatCompactUsageReset(from: $0, isWeekly: group.weekly, style: group.timeStyle)
        }
        let detail = [state, resetText].compactMap { $0 }.joined(separator: " / ")
        let title =
            if group.periods.count > 1, let window = entry.window {
                entry.label + " / " + UsageLimitCatalog.periodTitle(window.lengthSeconds ?? group.expectedSeconds)
            } else {
                entry.label
            }
        let a11y = [row.email, title, group.title].compactMap { $0 }.joined(separator: ", ")
        let absent = row.usage == nil ? (state ?? "미확인") : "미제공"
        let spoken = [
            entry.window.map { row.basis.spokenValue(fromUsed: $0.usedPercent) } ?? absent,
            status.accessibilityState, resetText,
        ].compactMap { $0 }.joined(separator: ", ")
        if density.isCompact {
            VStack(alignment: .leading, spacing: 0) {
                if let window = entry.window {
                    CompactUsageRow(
                        label: title, percentage: window.usedPercent, resetAt: reset, isWeekly: group.weekly,
                        timeFormatStyle: group.timeStyle, showsResetDetail: false,
                        tooltip: [a11y, detail].joined(separator: " / "), accessibilityLabel: a11y,
                        accessibilityValue: spoken,
                        basis: row.basis, pace: pace, quota: quota)
                } else {
                    HStack {
                        Text(title).lineLimit(1); Spacer(); Text(absent)
                    }
                    .font(AppDesign.Typography.caption).foregroundStyle(.secondary)
                    .frame(height: PopoverLayoutMetrics.compactUsageRowHeight)
                }
                if let state, entry.window != nil {
                    Text(state).font(AppDesign.Typography.metadata).foregroundStyle(.secondary)
                        .frame(height: PopoverLayoutMetrics.compactUsageRowHeight)
                }
            }
        } else {
            StandardUsageRow(
                title: title, percentage: entry.window?.usedPercent, detailText: detail.isEmpty ? nil : detail,
                unavailableText: absent, accessibilityLabel: a11y, accessibilityValue: spoken, basis: row.basis,
                pace: pace, quota: quota, timeFormatStyle: group.timeStyle)
        }
    }
}

struct AccountResetCreditGroupView: View {
    let group: AccountResetCreditGroup
    let density: PopoverDensity

    private var spacing: CGFloat {
        density.isCompact ? PopoverLayoutMetrics.compactSectionSpacing : PopoverLayoutMetrics.standardLaneSpacing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text("초기화권")
                .font(AppDesign.Typography.subheadline.weight(.semibold))
                .frame(height: PopoverLayoutMetrics.standardGroupHeaderHeight)
                .accessibilityAddTraits(.isHeader)
            ForEach(group.entries) { entry in
                VStack(alignment: .leading, spacing: spacing) {
                    accountHeading(entry)
                    if let credits = entry.credits {
                        ResetCreditsView(data: credits, density: density)
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func accountHeading(_ entry: AccountResetCreditGroup.Entry) -> some View {
        let status = OtherAccountStatusPresentation(status: entry.row.status, fetchedAt: entry.row.fetchedAt)
        let state = entry.row.status == .current ? nil : status.stateLabel
        let detail = [
            entry.credits == nil ? "미확인" : nil,
            state,
            entry.credits == nil ? nil : status.lastSuccessAge,
        ].compactMap { $0 }.joined(separator: " / ")
        return HStack {
            Text(entry.label)
                .lineLimit(1)
            Spacer()
            if !detail.isEmpty {
                Text(detail)
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(AppDesign.Text.secondary)
                    .lineLimit(1)
            }
        }
        .font(AppDesign.Typography.caption.weight(.semibold))
        .frame(height: PopoverLayoutMetrics.standardGroupHeaderHeight)
        .help(entry.credits == nil ? "초기화권 미확인" : status.accessibilityState)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.label)
        .accessibilityValue(entry.credits == nil ? detail : status.accessibilityState)
        .accessibilityAddTraits(.isHeader)
    }
}
