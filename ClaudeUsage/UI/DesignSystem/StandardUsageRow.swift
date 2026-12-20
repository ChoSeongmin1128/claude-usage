import SwiftUI

/// Provider-neutral usage row for the standard popover surface.
///
/// Providers supply already-formatted labels and accessibility text while this
/// view owns the shared typography, spacing, progress rail, and percentage
/// treatment.
struct StandardUsageRow: View {
    let title: String
    let percentage: Double?
    let detailText: String?
    var percentageText: String? = nil
    var unavailableText: String? = nil
    var color: Color? = nil
    var tooltip: String? = nil
    var accessibilityLabel: String? = nil
    var accessibilityValue: String? = nil
    var basis: UsageValueBasis = .used
    var pace: UsagePaceWindow? = nil
    var quota: QuotaAvailability.Row? = nil
    var timeFormatStyle: TimeFormatStyle = .h24
    @Environment(\.usagePaceMarkerVisible) private var paceMarkerVisible

    var body: some View {
        let waitingForReset = quota?.isResetPending == true
        let percentage = waitingForReset ? nil : self.percentage
        let marker = percentage == nil ? nil : pace?.visibleMarker(isEnabled: paceMarkerVisible, basis: basis)
        VStack(alignment: .leading, spacing: PopoverLayoutMetrics.standardUsageRowSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: AppDesign.Space.label) {
                Text(title + (quota?.titleSuffix ?? ""))
                    .font(AppDesign.Typography.subheadline.weight(.medium))
                    .foregroundStyle(AppDesign.Text.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let percentage {
                    UsagePercentageLabel(
                        percentage: percentage, basis: basis, compact: false,
                        percentageText: percentageText, color: quota?.displayColor ?? color,
                        font: AppDesign.Typography.usageValue
                    )
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(waitingForReset ? "확인 중" : unavailableText ?? "사용량 알 수 없음")
                        .font(AppDesign.Typography.caption)
                        .foregroundStyle(AppDesign.Text.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            if let percentage {
                ProgressBarView(
                    percentage: percentage, height: PopoverLayoutMetrics.standardUsageRowBarHeight,
                    color: quota?.displayColor ?? color,
                    basis: basis, elapsedPercentage: marker?.elapsedPercentage)
            } else {
                Color.clear.frame(height: PopoverLayoutMetrics.standardUsageRowBarHeight)
            }
            if let detail = quota?.status.detail(timeFormat: timeFormatStyle) ?? detailText, !waitingForReset {
                detailLabel(detail.components(separatedBy: "\n").joined(separator: " / "))
                    .font(AppDesign.Typography.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(height: PopoverLayoutMetrics.standardUsageRowHeight, alignment: .top)
        .help(marker.appending(toTooltip: withQuotaDetail(tooltip ?? defaultTooltip)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(
            marker.appending(toAccessibilityValue: withQuotaDetail(accessibilityValue ?? defaultAccessibilityValue)))
    }

    private func withQuotaDetail(_ text: String) -> String {
        let detail = quota?.status.detail(timeFormat: timeFormatStyle)
        if quota?.isResetPending == true { return detail ?? "한도 초기화 확인 중" }
        return [text, detail].compactMap { $0 }.joined(separator: ", ")
    }

    private func detailLabel(_ text: String) -> Text {
        guard let range = text.range(of: TimeFormatter.usageResetDetailSeparator) else {
            return Text(text).foregroundStyle(Color.primary)
        }
        return Text(String(text[..<range.lowerBound])).foregroundStyle(Color.primary)
            + Text(String(text[range.lowerBound...])).foregroundStyle(AppDesign.Text.faint)
    }

    private var defaultTooltip: String {
        [title, defaultAccessibilityValue].joined(separator: ", ")
    }

    private var defaultAccessibilityValue: String {
        if let percentage {
            return [basis.spokenValue(fromUsed: percentage), detailText].compactMap { $0 }.joined(separator: ", ")
        }
        return unavailableText ?? "사용량 알 수 없음"
    }
}
