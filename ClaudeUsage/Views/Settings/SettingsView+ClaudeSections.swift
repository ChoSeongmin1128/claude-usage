import AppKit
import SwiftUI

extension SettingsView {
    // MARK: - 인증 섹션

    var claudeConnectionTools: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
            if shouldShowClaudeOAuthMigrationCard {
                ClaudeOAuthMigrationCard(
                    state: claudeOAuthMigrationState,
                    onMigrate: migrateLegacyClaudeOAuthCredential,
                    onDefer: deferClaudeOAuthMigration,
                    onReconnectClaudeCode: { onReconnectClaudeCode?() })
            }
            HStack(spacing: AppDesign.Space.row) {
                if !claudeAccounts.contains(where: { $0.kind == .claudeCodeExternal }),
                    !claudeOAuthMigrationState.replacesStandardClaudeCodeReconnectAction
                {
                    Button("Claude Code 연결") { onReconnectClaudeCode?() }
                }
                if activeClaudeAccount() != nil {
                    Button("새로고침") { refreshClaudeUsageFromSettings() }
                }
            }.controlSize(.small)
            accountMessageView
            claudeConnectionStatusLine
            if !claudeAccounts.isEmpty { advancedClaudeDiagnosticsSection }
            if shouldShowManualInputSection { manualSessionKeySection }
        }
        .task(id: claudeAccountMessage) {
            guard claudeAccountMessage != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { claudeAccountMessage = nil }
        }
    }

    private var shouldShowClaudeOAuthMigrationCard: Bool {
        guard let activeAccount = activeClaudeAccount() else { return true }
        return activeAccount.kind == .claudeCodeExternal
    }

    @ViewBuilder
    private var accountMessageView: some View {
        if let message = claudeAccountMessage {
            // 동작 결과라 X로 닫거나 authSection의 .task(id:)가 잠시 뒤 지운다.
            HStack(alignment: .top, spacing: AppDesign.Space.control) {
                Text(message.text)
                    .font(AppDesign.Typography.caption)
                    .foregroundStyle(message.isWarning ? .orange : .secondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button(action: { claudeAccountMessage = nil }) {
                    Image(systemName: "xmark")
                        .font(AppDesign.Typography.caption2)
                        .foregroundStyle(AppDesign.Text.secondary)
                }
                .buttonStyle(.borderless)
                .help("닫기")
            }
        }
    }

    /// 조직 플랜의 알림 기준. 세션 키 연결 확인 결과는 직접 입력 칸 옆에만 보인다.
    @ViewBuilder
    private var claudeConnectionStatusLine: some View {
        if !isTesting, testResult == nil, let summary = claudeNotificationPolicySummary {
            Text(summary)
                .font(AppDesign.Typography.caption)
                .foregroundStyle(AppDesign.Text.secondary)
        }
    }

    private var advancedClaudeDiagnosticsSection: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: AppDesign.Space.row) {
                if let snapshot = usageHealthSnapshot {
                    if let problem = authProblemLine(snapshot) {
                        Text(problem)
                            .font(AppDesign.Typography.caption)
                            .foregroundStyle(.orange)
                    }
                    sourceStatusRows(snapshot)
                } else {
                    Text("불러오는 중")
                        .font(AppDesign.Typography.caption)
                        .foregroundStyle(AppDesign.Text.secondary)
                }
            }
            .padding(.top, AppDesign.Space.control)
        } label: {
            Text("고급 진단")
                .font(AppDesign.Typography.subheadline)
        }
    }


    private var manualSessionKeySection: some View {
        DisclosureGroup(isExpanded: $isAdvancedAuthExpanded) {
            VStack(alignment: .leading, spacing: AppDesign.Space.row) {
                SecureField("세션 키(sessionKey) 붙여넣기", text: $sessionKey)
                    .textFieldStyle(.roundedBorder)
                    .font(AppDesign.Typography.compactValue)

                if let warning = sessionKeyFormatWarning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(AppDesign.Typography.caption)
                        .foregroundStyle(.orange)
                }

                HStack {
                    Button("연결 테스트") { testConnection() }
                        .disabled(sessionKey.isEmpty || isTesting)

                    Button("저장") { saveVerifiedSessionKey() }
                        .disabled(!canSaveVerifiedSessionKey)

                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if let result = testResult {
                        switch result {
                        case .success(let message):
                            Label(message, systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(AppDesign.Typography.caption)
                        case .failure(let msg):
                            Label(msg, systemImage: "xmark.circle.fill")
                                .foregroundStyle(.red)
                                .font(AppDesign.Typography.caption)
                                .lineLimit(1)
                        }
                    }

                    if hasPendingManualSessionKey && testResult == nil {
                        Label("저장 안 됨", systemImage: "pencil")
                            .font(AppDesign.Typography.caption)
                            .foregroundStyle(AppDesign.Text.secondary)
                    }
                }
            }
            .padding(.top, AppDesign.Space.compact)
        } label: {
            Text("세션 키 직접 입력")
        }
        .font(AppDesign.Typography.subheadline)
    }

    var hasReadyClaudeCredential: Bool {
        SetupCompletionPolicy.hasReadyCredential(
            sessionCredentialAvailable: activeClaudeWebAccount() != nil && storedSessionKey.hasStoredKey
                || (usageHealthSnapshot?.runtime.credentialAvailability.sessionCredentialAvailable ?? false),
            oauthCredentialAvailable: usageHealthSnapshot?.runtime.credentialAvailability.oauthCredentialAvailable ?? false
        )
    }

    var appliedPreferredOrganizationID: String {
        normalizeOrganizationID(activeClaudePreferredOrganizationID())
    }

    private var hasPendingManualSessionKey: Bool {
        let normalized = normalizeSessionKey(sessionKey)
        guard !normalized.isEmpty else { return false }
        return !storedSessionKey.matches(normalized)
    }

    private var canSaveVerifiedSessionKey: Bool {
        let normalized = normalizeSessionKey(sessionKey)
        guard !normalized.isEmpty else { return false }
        guard normalized == lastVerifiedSessionKey else { return false }
        return !storedSessionKey.matches(normalized)
    }

    var shouldShowAdvancedAuthSection: Bool {
        isAdvancedAuthExpanded || hasPendingManualSessionKey || settings.shouldRevealClaudeAdvancedAuth
    }

    private var shouldShowManualInputSection: Bool {
        shouldShowAdvancedAuthSection
    }

    var hasSuccessfulClaudeFetch: Bool {
        usageHealthSnapshot?.lastOverallSuccessAt != nil
    }

    var hasOAuthCredential: Bool {
        usageHealthSnapshot?.runtime.credentialAvailability.oauthCredentialAvailable ?? false
    }

    var claudeNotificationPolicySummary: String? {
        SetupCompletionPolicy.notificationPolicy(from: profileMetadata)?.summaryLine
    }

    /// 고칠 일이 있을 때만 한 줄. 정상 상태는 아래 행이 보여준다.
    private func authProblemLine(_ snapshot: ClaudeAPIService.UsageHealthSnapshot) -> String? {
        let runtime = snapshot.runtime
        guard runtime.credentialAvailability.hasAnyCredential else {
            return "로그인이 없습니다. 브라우저에서 가져오거나 Claude Code에 로그인하세요."
        }
        let webExpired = "웹 로그인이 만료됐습니다. claude.ai에 다시 로그인한 뒤 가져오세요."
        let claudeCodeExpired = "Claude Code 로그인이 만료됐습니다. 터미널에서 claude auth login을 실행하세요."
        switch runtime.activePath {
        case .sessionPrimary:
            return runtime.sessionValidationState == .failed ? webExpired : nil
        case .oauthPreferred, .oauthFallback:
            return runtime.oauthValidationState == .failed ? claudeCodeExpired : nil
        case .unauthenticated:
            if runtime.sessionValidationState == .failed { return webExpired }
            return runtime.oauthValidationState == .failed ? claudeCodeExpired : nil
        }
    }

    private func sourceStatusRows(_ snapshot: ClaudeAPIService.UsageHealthSnapshot) -> some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.compact) {
            sourceStatusRow(
                title: "웹 로그인",
                value: validationStatus(snapshot.runtime.sessionValidationState).text,
                color: validationStatus(snapshot.runtime.sessionValidationState).color
            )
            sourceStatusRow(
                title: "Claude Code 로그인",
                value: validationStatus(snapshot.runtime.oauthValidationState).text,
                color: validationStatus(snapshot.runtime.oauthValidationState).color
            )
            sourceStatusRow(
                title: "조회에 쓰는 로그인",
                value: compactRuntimePathLabel(snapshot),
                color: runtimePathColor(snapshot.runtime.activePath)
            )
        }
        .font(AppDesign.Typography.caption2)
    }

    private func sourceStatusRow(title: String, value: String, color: Color) -> some View {
        HStack(spacing: AppDesign.Space.control) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(title)
                .foregroundStyle(AppDesign.Text.secondary)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(color)
        }
    }

    private func validationStatus(_ state: ClaudeCredentialValidationState) -> (text: String, color: Color) {
        let status = ClaudeAccountSettingsPresentation.statusPresentation(for: state, unavailableText: "없음")
        switch status.tone {
        case .neutral: return (status.text, .secondary)
        case .success: return (status.text, .green)
        case .warning: return (status.text, .orange)
        }
    }

    private func sectionCardHeader(title: String, subtitle: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                Text(title)
                    .font(AppDesign.Typography.subheadline.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(AppDesign.Typography.caption2)
                        .foregroundStyle(AppDesign.Text.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func runtimePathColor(_ path: ClaudeAPIService.RuntimeAuthSnapshot.ActivePath) -> Color {
        switch path {
        case .unauthenticated:
            return .secondary
        case .sessionPrimary:
            return .green
        case .oauthPreferred:
            return .blue
        case .oauthFallback:
            return .orange
        }
    }

    private func compactRuntimePathLabel(_ snapshot: ClaudeAPIService.UsageHealthSnapshot) -> String {
        switch snapshot.runtime.activePath {
        case .unauthenticated: return "없음"
        case .sessionPrimary: return "웹 로그인"
        case .oauthPreferred, .oauthFallback: return "Claude Code 로그인"
        }
    }
}

extension ClaudeAccountStatusTone {
    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .success: return .green
        case .warning: return .orange
        }
    }
}
