import SwiftUI

struct CompactUsageRow: View {
    let label: String
    let percentage: Double
    var resetAt: String? = nil
    var isWeekly: Bool = false
    var timeFormatStyle: TimeFormatStyle = .h24
    var showsResetDetail = true
    var color: Color? = nil
    var percentageText: String? = nil
    var tooltip: String? = nil
    var accessibilityLabel: String? = nil
    var accessibilityValue: String? = nil
    var basis: UsageValueBasis = .used
    var pace: UsagePaceWindow? = nil
    var quota: QuotaAvailability.Row? = nil
    @Environment(\.usagePaceMarkerVisible) private var paceMarkerVisible

    var body: some View {
        let waitingForReset = quota?.isResetPending == true
        let marker = waitingForReset ? nil : pace?.visibleMarker(isEnabled: paceMarkerVisible, basis: basis)
        PopoverMetricRow(density: .compact) {
            compactLabelLine
        } middle: {
            if !waitingForReset {
                ProgressBarView(
                    percentage: percentage, height: PopoverLayoutMetrics.compactProgressBarHeight,
                    color: quota?.displayColor ?? color, basis: basis,
                    cornerRadius: PopoverLayoutMetrics.compactProgressBarCornerRadius,
                    elapsedPercentage: marker?.elapsedPercentage)
            }
        } value: {
            if waitingForReset {
                Text("확인 중")
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(AppDesign.Text.secondary)
            } else {
                UsagePercentageLabel(
                    percentage: percentage, basis: basis, compact: true,
                    percentageText: percentageText, color: quota?.displayColor ?? color)
            }
        } detail: {
            EmptyView()
        }
        .help(
            marker.appending(
                toTooltip: withQuotaDetail(tooltip ?? [label, defaultAccessibilityValue].joined(separator: ", ")))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel ?? label)
        .accessibilityValue(
            marker.appending(toAccessibilityValue: withQuotaDetail(accessibilityValue ?? defaultAccessibilityValue)))
    }

    private func withQuotaDetail(_ text: String) -> String {
        let detail = quota?.status.detail(timeFormat: timeFormatStyle)
        if quota?.isResetPending == true { return detail ?? "한도 초기화 확인 중" }
        return [text, detail].compactMap { $0 }.joined(separator: ", ")
    }

    private var defaultAccessibilityValue: String {
        var values = [basis.spokenValue(fromUsed: percentage)]
        if let resetAt {
            // 화면 문구처럼 주간 한도는 날짜로 읽는다.
            values.append(
                isWeekly
                    ? TimeFormatter.formatResetTimeWeekly(from: resetAt, style: timeFormatStyle)
                        ?? TimeFormatter.formatRelativeTimeWithClock(from: resetAt, style: timeFormatStyle)
                    : TimeFormatter.formatRelativeTimeWithClock(from: resetAt, style: timeFormatStyle))
        }
        return values.joined(separator: ", ")
    }

    @ViewBuilder
    private var compactLabelLine: some View {
        if showsResetDetail, quota?.isResetPending != true, let compactResetText {
            HStack(alignment: .firstTextBaseline, spacing: AppDesign.Space.compact) {
                labelText
                Text(compactResetText)
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        } else {
            labelText
        }
    }

    private var labelText: some View {
        Text(label + (quota?.titleSuffix ?? ""))
            .font(AppDesign.Typography.caption.weight(.medium))
            .foregroundStyle(AppDesign.Text.label)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .truncationMode(.tail)
    }

    private var compactResetText: String? {
        guard let resetAt else {
            return nil
        }
        return TimeFormatter.formatCompactUsageReset(
            from: resetAt, isWeekly: isWeekly, style: timeFormatStyle)
    }
}

extension QuotaAvailability.Row {
    var displayColor: Color { isExhausted ? .red : AppDesign.Text.secondary }
}
