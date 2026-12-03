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

struct PopoverAccountGroupView: View {
    let group: PopoverAccountGroup
    let density: PopoverDensity

    var body: some View {
        VStack(alignment: .leading, spacing: PopoverLayoutMetrics.accountGroupSpacing(density: density)) {
            heading
            ForEach(group.sections) { section in
                if case .status(let status) = section.payload {
                    unavailableRow(status)
                } else {
                    PopoverDisplaySectionView(section: section, density: density)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var heading: some View {
        let status = OtherAccountStatusPresentation(status: group.row.status, fetchedAt: group.row.fetchedAt)
        let detail = group.row.status == .current ? nil : (status.compactText ?? status.stateLabel)
        let email = group.row.email.flatMap { group.title.localizedCaseInsensitiveContains($0) ? nil : $0 }
        let accountDescription = [email, status.accessibilityState].compactMap { $0 }.joined(separator: ", ")
        return HStack(spacing: AppDesign.Space.control) {
            Text(group.title)
                .font(
                    (density.isCompact ? AppDesign.Typography.caption : AppDesign.Typography.subheadline)
                        .weight(.semibold)
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let detail {
                Text(detail)
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(AppDesign.Text.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .frame(height: PopoverLayoutMetrics.standardGroupHeaderHeight)
        .help([group.title, accountDescription].joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(group.title)
        .accessibilityValue(accountDescription)
        .accessibilityAddTraits(.isHeader)
    }

    private func unavailableRow(_ status: PopoverStatusSectionData) -> some View {
        let value = status.compactStatusText
        let accessibilityValue = [value, status.message].compactMap { $0 }.joined(separator: ", ")
        return HStack(spacing: AppDesign.Space.control) {
            Text(status.title)
                .font(density.isCompact ? AppDesign.Typography.caption : AppDesign.Typography.subheadline)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(value)
                .font(AppDesign.Typography.caption)
                .foregroundStyle(AppDesign.Text.secondary)
                .lineLimit(1)
                .layoutPriority(1)
        }
        .frame(height: PopoverLayoutMetrics.accountUnavailableRowHeight(density: density))
        .help([status.title, accessibilityValue].joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.title)
        .accessibilityValue(accessibilityValue)
    }
}
