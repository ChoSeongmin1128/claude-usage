// Antigravity compact surface built from shared usage row primitives.
import SwiftUI

struct AntigravityCompactQuotaView: View {
    let presentation: AntigravityCompactQuotaPresentation

    var body: some View {
        VStack(
            alignment: .leading,
            spacing: PopoverLayoutMetrics.compactSectionSpacing
        ) {
            if presentation.metrics.isEmpty {
                Text(
                    presentation.unavailableText
                        ?? "확인 가능한 사용량 한도 없음"
                )
                .font(AppDesign.Typography.caption)
                .foregroundStyle(AppDesign.Text.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Antigravity 사용량 한도")
                .accessibilityValue(
                    presentation.unavailableText
                        ?? "확인 가능한 사용량 한도 없음"
                )
                .frame(
                    minHeight:
                        PopoverLayoutMetrics
                            .compactUsageRowHeight
                )
            } else {
                ForEach(
                    presentation.metrics,
                    id: \.laneID
                ) { metric in
                    if let percentage = metric.usedPercentage {
                        CompactUsageRow(
                            label: metric.label,
                            percentage: percentage,
                            resetAt: metric.resetAt,
                            isWeekly: metric.isWeekly,
                            timeFormatStyle: metric.timeFormatStyle,
                            color: metric.tone.color,
                            percentageText:
                                metric.percentageText,
                            tooltip: metric.tooltip,
                            accessibilityLabel:
                                metric.accessibilityLabel,
                            accessibilityValue:
                                metric.accessibilityValue,
                            basis: metric.basis,
                            pace: metric.pace, quota: metric.quota
                        )
                    } else if let reason = metric.unavailableReason {
                        PopoverMetricRow(density: .compact, valueSpansMiddle: true) {
                            Text(metric.label)
                                .font(AppDesign.Typography.caption.weight(.medium))
                                .foregroundStyle(AppDesign.Text.label)
                                .lineLimit(1)
                        } middle: {
                            EmptyView()
                        } value: {
                            Text(reason.displayText)
                                .font(AppDesign.Typography.caption)
                                .foregroundStyle(AppDesign.Text.secondary)
                        } detail: {
                            EmptyView()
                        }
                        .help(metric.tooltip)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(metric.accessibilityLabel)
                        .accessibilityValue(metric.accessibilityValue)
                    }
                }
            }
        }
    }
}
