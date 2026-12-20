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
        case .manualRefreshRequired: "사용량 다시 확인 필요"
        case .needsPermission: "허용 필요"
        case .executableNotFound: "Claude Code 없음"
        }
    }

    var compactText: String? {
        switch status {
        case .stale, .archived, .manualRefreshRequired:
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
    var onSelectMenuBarAccount: ((String, PopoverService) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: PopoverLayoutMetrics.accountGroupSpacing(density: density)) {
            heading
            ForEach(group.sections) { section in
                Group {
                    if case .status(let status) = section.payload {
                        unavailableRow(status)
                    } else {
                        PopoverDisplaySectionView(section: section, density: density)
                    }
                }
                .padding(.leading, AppDesign.Space.control)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var heading: some View {
        let status = OtherAccountStatusPresentation(status: group.row.status, fetchedAt: group.row.fetchedAt)
        let refreshDetail =
            if group.row.isCheckingUsage { "갱신 중" } else if let retry = group.row.usageRetryAt, retry > Date() {
                "재시도 대기"
            } else { nil as String? }
        let detail = refreshDetail ?? (group.row.status == .current ? nil : status.compactText ?? status.stateLabel)
        let email = group.row.email.flatMap { group.title.localizedCaseInsensitiveContains($0) ? nil : $0 }
        let accountDescription = [email, refreshDetail, status.accessibilityState].compactMap { $0 }.joined(
            separator: ", ")
        return HStack(spacing: AppDesign.Space.control) {
            accountName(description: accountDescription)
            Spacer(minLength: 0)
            if let detail {
                Text(detail)
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(AppDesign.Text.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .accessibilityHidden(true)
            }
        }
        .frame(height: PopoverLayoutMetrics.standardGroupHeaderHeight)
    }

    @ViewBuilder
    private func accountName(description: String) -> some View {
        let selection = group.row.menuBarSelection
        let isSelected = selection == .selected
        let selectedDescription = isSelected ? "메뉴바에 표시 중, \(description)" : description
        let help = [group.title, selectedDescription].joined(separator: "\n")
        if selection != .unavailable, let onSelectMenuBarAccount {
            Button {
                onSelectMenuBarAccount(group.row.id, group.row.service)
            } label: {
                accountNameLabel
            }
            .buttonStyle(.plain)
            .help(isSelected ? help : help + "\n메뉴바에 표시")
            .accessibilityLabel(group.title)
            .accessibilityValue(selectedDescription)
            .accessibilityHint(isSelected ? "" : "메뉴바에 표시")
            .accessibilityAddTraits(isSelected ? [.isHeader, .isSelected] : .isHeader)
        } else {
            accountNameLabel
                .help(help)
                .accessibilityLabel(group.title)
                .accessibilityValue(selectedDescription)
                .accessibilityAddTraits(isSelected ? [.isHeader, .isSelected] : .isHeader)
        }
    }

    private var accountNameLabel: some View {
        let selection = group.row.menuBarSelection
        let font = density.isCompact ? AppDesign.Typography.caption.weight(.medium) : AppDesign.Typography.body
        return Text(group.title)
            .font(selection == .selected ? font.weight(.semibold) : font)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, selection == .unavailable ? 0 : AppDesign.Space.control)
            .frame(height: PopoverLayoutMetrics.standardGroupHeaderHeight)
            .background {
                let shape = RoundedRectangle(cornerRadius: AppDesign.Radius.control)
                switch selection {
                case .unavailable:
                    EmptyView()
                case .available:
                    shape.fill(Color.primary.opacity(0.06))
                case .selected:
                    shape.fill(Color.primary.opacity(0.26))
                }
            }
            .contentShape(Rectangle())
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
