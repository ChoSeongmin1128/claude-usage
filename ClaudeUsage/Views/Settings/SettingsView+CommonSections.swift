import AppKit
import SwiftUI

extension SettingsView {
    var commonServicesSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Label("앱 동작", systemImage: "gearshape")
                .font(AppDesign.Typography.headline)

            settingsToggleRow("사용량 자동 확인", isOn: $settings.autoRefresh)

            LaunchAtLoginToggle(settings: settings)
        }
    }

    var appDataResetSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
            Text("설정과 데이터 정리").font(AppDesign.Typography.headline)
            Button("앱 설정 기본값 복원") { pendingDestructiveAction = .resetDefaults }
                .buttonStyle(.bordered)
            Button("모든 데이터 초기화", role: .destructive) {
                Task { pendingDestructiveAction = .resetAllData(await AppDataResetPlan.prepare()) }
            }
            .buttonStyle(.bordered)
        }
        .disabled(preparingDataReset)
    }

    var commonAlertSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
            settingsToggleRow(
                "사용량 알림",
                isOn: Binding(
                    get: { settings.notificationsEnabled },
                    set: { enabled in
                        settings.notificationsEnabled = enabled
                        if enabled { Task { await notificationManager.requestPermission() } }
                    }))
            if settings.notificationsEnabled && notificationManager.permissionDenied {
                Text("macOS에서 알림이 꺼져 있습니다. 시스템 설정의 알림에서 이 앱을 허용하세요.")
                    .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
            }
        }
        .task { await notificationManager.refreshPermissionStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notificationManager.refreshPermissionStatus() }
        }
    }

    var notificationThresholdSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
            HStack {
                Text("알릴 시점").font(AppDesign.Typography.headline)
                Spacer()
                Button("표시 기준: \(settings.notificationValueBasis.title)") {
                    navigate(to: SettingsDestination(panel: .display))
                }
                    .buttonStyle(.link).controlSize(.small)
                .help("표시 설정에서 메뉴바, 팝오버, 알림의 기준을 함께 바꿉니다")
            }
            NotificationThresholdEditor(settings: settings)
        }
        .disabled(!settings.notificationsEnabled)
    }

    var commonUsageDisplaySection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.compact) {
            Picker("표시 기준", selection: $settings.usageDisplayMode) {
                if settings.usageDisplayMode == .legacy {
                    Text(UsageDisplayMode.legacy.title).tag(UsageDisplayMode.legacy)
                }
                Text(UsageDisplayMode.used.title).tag(UsageDisplayMode.used)
                Text(UsageDisplayMode.remaining.title).tag(UsageDisplayMode.remaining)
            }
            .pickerStyle(.segmented)
            Text(
                settings.usageDisplayMode == .legacy
                    ? "서비스별로 정했던 기준을 그대로 씁니다."
                    : "메뉴바, 팝오버, 알림에 함께 적용합니다. 알림 시점과 경고 색상은 바뀌지 않습니다."
            )
            .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
        }
    }

    var updateSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Label("업데이트", systemImage: "arrow.down.circle")
                .font(AppDesign.Typography.headline)

            HStack(alignment: .center, spacing: AppDesign.Space.content) {
                Text("현재 버전 \(updateRuntimeState.currentVersionText)")
                    .font(AppDesign.Typography.caption)
                    .foregroundStyle(AppDesign.Text.secondary)

                Spacer()

                Button {
                    updateRuntimeState.checkNow()
                } label: {
                    Label(updateRuntimeState.isChecking ? "확인 중" : "지금 확인", systemImage: "arrow.clockwise")
                        .frame(minWidth: AppDesign.Control.updateActionWidth)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!updateRuntimeState.canCheckNow)

                if updateRuntimeState.showsPrimaryAction {
                    Button {
                        updateRuntimeState.performPrimaryAction()
                    } label: {
                        Text(updateRuntimeState.primaryActionTitle).frame(minWidth: AppDesign.Control.updateActionWidth)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!updateRuntimeState.isPrimaryActionEnabled)
                }
            }

            if let summary = updateRuntimeState.statusSummary {
                Text(summary)
                    .font(AppDesign.Typography.caption)
                    .foregroundStyle(AppDesign.Text.secondary)
            }

            UpdateHistoryActions(onShowWhatsNew: onShowWhatsNew)

            if let update = updateRuntimeState.latestKnownUpdate,
               !update.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DisclosureGroup("v\(update.version) 변경 사항") {
                    Text(verbatim: update.releaseNotes)
                        .font(AppDesign.Typography.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, AppDesign.Space.control)
                }
                .font(AppDesign.Typography.caption)
            }
        }
    }

    var commonDisplaySection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Label("공통 표시", systemImage: "menubar.rectangle")
                .font(AppDesign.Typography.headline)

            commonUsageDisplaySection
            MenuBarDesignPicker(
                settings: settings, style: selectedDesignPreviewStyle, basis: selectedDesignPreviewBasis)

            settingsRadioGroup(
                "메뉴바 색상",
                options: MenuBarColorMode.allCases.map { (value: $0, label: $0.displayName) },
                selection: settings.menuBarColorMode,
                onChange: { settings.menuBarColorMode = $0 }
            )

            Text(settings.menuBarColorMode.detail)
                .font(AppDesign.Typography.caption)
                .foregroundStyle(AppDesign.Text.secondary)

            settingsToggleRow(
                "보조 텍스트 강조",
                subtitle: "갱신 시각과 구분자를 기본 텍스트 색상으로 표시합니다",
                isOn: $settings.menuBarTextHighContrast
            )
        }
    }

    var commonPopoverSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Text("팝오버").font(AppDesign.Typography.headline)
            Picker("표시 방식", selection: $settings.popoverCompact) {
                Text("일반").tag(false)
                Text("간소화").tag(true)
            }
            .pickerStyle(.segmented)
            settingsToggleRow("팝오버 고정", subtitle: "다른 곳을 눌러도 팝오버를 열어 둡니다", isOn: $settings.popoverPinned)
            settingsToggleRow(
                "경과 시간 눈금", subtitle: "막대에 한도 기간 중 지난 시간의 위치를 표시합니다",
                isOn: Binding(
                    get: { settings.usagePaceMarkerVisible },
                    set: { settings.setUsagePaceMarkerVisible($0) }))
        }
    }

    var commonHoverSection: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Text("메뉴바 호버").font(AppDesign.Typography.headline)
            HStack(spacing: AppDesign.Space.row) {
                Text("표시 지연")
                Slider(
                    value: Binding(
                        get: { settings.menuBarHoverDelay },
                        set: { settings.setMenuBarHoverDelay($0) }),
                    in: MenuBarHoverDelay.range,
                    step: MenuBarHoverDelay.step
                )
                .accessibilityLabel("메뉴바 호버 표시 지연")
                .accessibilityValue(menuBarHoverDelayText)
                .accessibilityIdentifier("menu-bar-hover-delay")
                Text(menuBarHoverDelayText)
                    .monospacedDigit()
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            Text("마우스를 올린 뒤 패널이 나타나기까지의 시간입니다.")
                .font(AppDesign.Typography.caption)
                .foregroundStyle(AppDesign.Text.secondary)
        }
    }

    private var menuBarHoverDelayText: String {
        settings.menuBarHoverDelay.formatted(.number.precision(.fractionLength(1))) + "초"
    }

    private var selectedDesignPreviewBasis: UsageValueBasis {
        if let basis = settings.usageDisplayMode.basis { return basis }
        if selectedProvider == .antigravity, let display = antigravitySettings.state.display {
            return .antigravity(display.menuBar)
        }
        return settings.usageValueBasis(for: selectedProvider.runtimeService ?? .claude)
    }

    private var selectedDesignPreviewStyle: MenuBarStyle {
        if selectedProvider == .antigravity {
            switch antigravitySettings.state.display?.menuBar.style {
            case .batteryBar: return .batteryBar
            case .circular: return .circular
            default: return .none
            }
        }
        return settings.menuBarDisplayConfig(for: selectedProvider)?.style ?? .none
    }
}
