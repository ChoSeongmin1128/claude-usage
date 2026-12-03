import AppKit
import SwiftUI

/// Claude 로그인 윈도우.
///
/// **설계 원칙 (Jakob's Law, Hick's Law)**:
/// - 한 화면에서 한 결정만 요구한다.
/// - 인증 모델(Chrome 추출 / Claude Code CLI / 임베드 웹뷰 / 수동 입력) 별로
///   별도 step 으로 분기해 사용자가 어디서 시작해야 할지 의심하지 않게 한다.
/// - "권장 경로 안내 문구" 같은 메타 설명은 각 카드의 부제로 흡수.
struct LoginWindowView: View {
    // MARK: - Public Surface

    var clearOnOpen: Bool
    var startChromeImportOnOpen: Bool
    var startCLIActivationOnOpen: Bool
    var startEmbeddedWebOnOpen: Bool
    var importFamily: ClaudeBrowserFamily?
    var expectedAccountEmail: String?
    var onSessionKeyFound: (String, String?, ClaudeAccountSource?, String?, ClaudeBrowserSource?) async throws -> Void
    var onActivateCLI: () async throws -> ActivationSummary
    var onLoadCLIPreview: () async -> CLIPreview?
    var onOpenAdvancedSettings: () -> Void
    var onCancel: () -> Void

    init(
        clearOnOpen: Bool = false,
        startChromeImportOnOpen: Bool = false,
        startCLIActivationOnOpen: Bool = false,
        startEmbeddedWebOnOpen: Bool = false,
        importFamily: ClaudeBrowserFamily? = nil,
        expectedAccountEmail: String? = nil,
        onSessionKeyFound:
            @escaping (String, String?, ClaudeAccountSource?, String?, ClaudeBrowserSource?) async throws -> Void,
        onActivateCLI: @escaping () async throws -> ActivationSummary,
        onLoadCLIPreview: @escaping () async -> CLIPreview?,
        onOpenAdvancedSettings: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.clearOnOpen = clearOnOpen
        self.startChromeImportOnOpen = startChromeImportOnOpen
        self.startCLIActivationOnOpen = startCLIActivationOnOpen
        self.startEmbeddedWebOnOpen = startEmbeddedWebOnOpen
        self.importFamily = importFamily
        self.expectedAccountEmail = expectedAccountEmail
        self.onSessionKeyFound = onSessionKeyFound
        self.onActivateCLI = onActivateCLI
        self.onLoadCLIPreview = onLoadCLIPreview
        self.onOpenAdvancedSettings = onOpenAdvancedSettings
        self.onCancel = onCancel
        self._clearTriggerSeed = State(initialValue: clearOnOpen ? 1 : 0)
    }

    // MARK: - Types

    /// 로그인 흐름 상태. View 의 분기 단일 진실의 출처.
    enum Step: Equatable {
        case methodSelection
        case chromeImporting
        case chromeCandidates([ClaudeBrowserImportedSession])
        case chromeUnavailable(message: String)
        case fullDiskAccess
        case chromeActivating
        case embeddedWeb
        case cliActivating
        case success(ActivationSummary)
        case failure(FailureContext)
    }

    struct ActivationSummary: Equatable, Sendable {
        let title: String
        let detail: String?
        let methodLabel: String

        nonisolated init(title: String, detail: String? = nil, methodLabel: String) {
            self.title = title
            self.detail = detail
            self.methodLabel = methodLabel
        }
    }

    struct CLIPreview: Equatable, Sendable {
        let email: String?
        let organizationName: String?
        let planLabel: String?

        nonisolated init(email: String? = nil, organizationName: String? = nil, planLabel: String? = nil) {
            self.email = email
            self.organizationName = organizationName
            self.planLabel = planLabel
        }

        nonisolated var subtitleLine: String? {
            let parts = [email, organizationName].compactMap { $0?.isEmpty == false ? $0 : nil }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// failure 화면에서 "다시 시도" 버튼이 어디로 돌려보낼지 가리키는 식별자.
    /// Step 자체를 담으면 Step → FailureContext → Step 재귀로 value type 무한 크기가 되므로,
    /// 가벼운 case enum 으로 분리한다.
    enum RetryDestination: Equatable {
        case methodSelection
        case chromeImport
        case embeddedWeb
        case cliActivation
    }

    struct FailureContext: Equatable {
        let message: String
        let retryDestination: RetryDestination?
    }

    // MARK: - State

    @State private var step: Step = .methodSelection
    @State private var taskScope = LoginTaskScope()
    @State private var cliPreview: CLIPreview?
    @State private var didLoadCLIPreview = false
    @State private var didStartOnAppearFlow = false
    @State private var clearTriggerSeed: Int
    @State private var embeddedStatusMessage: String?
    @State private var embeddedErrorMessage: String?
    @State private var isEmbeddedActivating = false
    @State private var resolvedFamily: ClaudeBrowserFamily?

    private var familyName: String { (resolvedFamily ?? importFamily)?.displayName ?? "브라우저" }

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footerBar
        }
        .frame(width: AppDesign.Window.login.width, height: AppDesign.Window.login.height)
        .onAppear {
            guard !didStartOnAppearFlow else { return }
            didStartOnAppearFlow = true
            applyOpenIntent()
        }
        .onDisappear { taskScope.cancel() }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: AppDesign.Space.content) {
            if canGoBack {
                Button(action: { goBack() }) {
                    Image(systemName: "chevron.left")
                        .font(AppDesign.Typography.body.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("뒤로")
            }

            VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                Text(headerTitle)
                    .font(AppDesign.Typography.headline)
                if let subtitle = headerSubtitle {
                    Text(subtitle)
                        .font(AppDesign.Typography.caption)
                        .foregroundStyle(AppDesign.Text.secondary)
                }
            }

            Spacer()

            if case .embeddedWeb = step, isEmbeddedActivating {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.vertical, AppDesign.Space.content)
        .background(.bar)
    }

    private var canGoBack: Bool {
        guard expectedAccountEmail == nil else { return false }
        switch step {
        case .methodSelection: return false
        case .success: return false
        default: return true
        }
    }

    private var headerTitle: String {
        if expectedAccountEmail != nil { return "Claude 계정 추가" }
        switch step {
        case .methodSelection: return "Claude 로그인"
        case .chromeImporting, .chromeCandidates, .chromeUnavailable, .fullDiskAccess, .chromeActivating:
            return "\(familyName)에서 가져오기"
        case .embeddedWeb: return "앱에서 로그인"
        case .cliActivating: return "Claude Code 로그인 사용"
        case .success: return "연결 완료"
        case .failure: return "로그인 실패"
        }
    }

    private var headerSubtitle: String? {
        if case .embeddedWeb = step { return "로그인이 끝나면 자동으로 가져옵니다" }
        return nil
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: AppDesign.Space.label) {
            if expectedAccountEmail == nil {
                Button("직접 입력") { onOpenAdvancedSettings() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(AppDesign.Text.secondary)
            }

            Spacer()

            Button("취소") { onCancel() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, AppDesign.Space.section)
        .padding(.vertical, AppDesign.Space.label)
    }

    // MARK: - Content router

    @ViewBuilder
    private var contentArea: some View {
        switch step {
        case .methodSelection:
            // Claude Code 연결로 바로 열렸다가 돌아와도 카드가 쓸 수 있게 이 화면을 볼 때 불러온다.
            methodSelectionView
                .task { await preloadCLIPreviewIfNeeded() }
        case .chromeImporting:
            chromeImportingView
        case .chromeCandidates(let candidates):
            chromeCandidatesView(candidates)
        case .chromeUnavailable(let message):
            chromeUnavailableView(message: message)
        case .fullDiskAccess:
            fullDiskAccessView
        case .chromeActivating:
            activatingView(message: "로그인을 확인하는 중...")
        case .embeddedWeb:
            embeddedWebView
        case .cliActivating:
            activatingView(message: "Claude Code 로그인을 확인하는 중...")
        case .success(let summary):
            successView(summary)
        case .failure(let context):
            failureView(context)
        }
    }

    // MARK: - Step 1: 방법 선택

    private var methodSelectionView: some View {
        ScrollView {
            VStack(spacing: AppDesign.Space.content) {
                methodCard(
                    icon: "globe",
                    iconTint: .blue,
                    title: "브라우저에서 가져오기",
                    subtitle: "기본 브라우저나 Claude 앱의 로그인을 가져옵니다. macOS가 암호를 한 번 물을 수 있습니다.",
                    badge: "권장",
                    action: { startChromeImport() }
                )

                methodCard(
                    icon: "terminal",
                    iconTint: .purple,
                    title: "Claude Code 로그인 사용",
                    subtitle: cliCardSubtitle,
                    badge: cliPreview == nil ? nil : "로그인됨",
                    isEnabled: didLoadCLIPreview,
                    action: { startCLIActivation() }
                )

                methodCard(
                    icon: "key.horizontal",
                    iconTint: .orange,
                    title: "앱에서 로그인",
                    subtitle: nil,
                    badge: nil,
                    action: { startEmbeddedWeb() }
                )

                Button(action: { onOpenAdvancedSettings() }) {
                    HStack(spacing: AppDesign.Space.compact) {
                        Image(systemName: "wrench.adjustable")
                            .imageScale(.small)
                        Text("세션 키 직접 입력")
                            .font(AppDesign.Typography.caption)
                    }
                    .foregroundStyle(AppDesign.Text.secondary)
                }
                .buttonStyle(.borderless)
                .padding(.top, AppDesign.Space.row)
            }
            .padding(AppDesign.Space.window)
        }
    }

    private var cliCardSubtitle: String {
        if let line = cliPreview?.subtitleLine {
            return line
        }
        if cliPreview != nil {
            return "터미널 Claude Code 로그인"
        }
        if !didLoadCLIPreview {
            return "찾는 중..."
        }
        return "터미널 Claude Code 로그인 · macOS가 암호를 한 번 물을 수 있습니다"
    }

    private func methodCard(
        icon: String,
        iconTint: Color,
        title: String,
        subtitle: String?,
        badge: String?,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: AppDesign.Space.card) {
                Image(systemName: icon)
                    .font(AppDesign.Typography.title2)
                    .foregroundStyle(isEnabled ? iconTint : Color.secondary)
                    .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: AppDesign.Space.compact) {
                    HStack(spacing: AppDesign.Space.control) {
                        Text(title)
                            .font(AppDesign.Typography.headline)
                            .foregroundStyle(isEnabled ? Color.primary : .secondary)
                        if let badge {
                            Text(badge)
                                .font(AppDesign.Typography.caption2.weight(.semibold))
                                .padding(.horizontal, AppDesign.Space.control)
                                .padding(.vertical, AppDesign.Space.tight)
                                .background(Color.accentColor.opacity(0.16))
                                .foregroundStyle(Color.accentColor)
                                .clipShape(Capsule())
                        }
                        Spacer()
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(AppDesign.Typography.caption)
                            .foregroundStyle(AppDesign.Text.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Image(systemName: "chevron.right")
                    .foregroundStyle(AppDesign.Text.secondary)
                    .font(AppDesign.Typography.caption)
                    .padding(.top, AppDesign.Space.control)
            }
            .padding(AppDesign.Space.card)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: AppDesign.Radius.card)
                    .fill(isEnabled ? AppDesign.Surface.strongGroup : AppDesign.Surface.disabledGroup)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppDesign.Radius.card)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    // MARK: - Step 2A: Chrome 추출

    private var chromeImportingView: some View {
        VStack(spacing: AppDesign.Space.section) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("찾는 중...")
                .font(AppDesign.Typography.callout)
                .foregroundStyle(AppDesign.Text.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func chromeCandidatesView(_ candidates: [ClaudeBrowserImportedSession]) -> some View {
        ScrollView {
            VStack(spacing: AppDesign.Space.row) {
                Text(expectedAccountEmail.map { "\($0)로 로그인한 프로필을 선택하세요" } ?? "가져올 프로필을 고르세요")
                    .font(AppDesign.Typography.callout)
                    .foregroundStyle(AppDesign.Text.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, AppDesign.Space.compact)

                ForEach(candidates) { candidate in
                    Button(action: { activateChrome(candidate: candidate) }) {
                        HStack(spacing: AppDesign.Space.content) {
                            Image(systemName: "person.crop.circle")
                                .font(AppDesign.Typography.title3)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: AppDesign.Space.micro) {
                                Text(candidate.readableProfileName)
                                    .font(AppDesign.Typography.subheadline.weight(.semibold))
                                Text(candidate.sourceDetail)
                                    .font(AppDesign.Typography.caption2)
                                    .foregroundStyle(AppDesign.Text.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(AppDesign.Text.secondary)
                                .font(AppDesign.Typography.caption)
                        }
                        .padding(AppDesign.Space.content)
                        .background(
                            RoundedRectangle(cornerRadius: AppDesign.Radius.group)
                                .fill(AppDesign.Surface.strongGroup)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(AppDesign.Space.window)
        }
    }

    private func chromeUnavailableView(message: String) -> some View {
        VStack(spacing: AppDesign.Space.section) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(AppDesign.Typography.setupIcon)
                .foregroundStyle(AppDesign.Text.secondary)
            Text("\(familyName)에서 가져올 수 없습니다")
                .font(AppDesign.Typography.headline)
            Text(message)
                .font(AppDesign.Typography.callout)
                .foregroundStyle(AppDesign.Text.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, AppDesign.Space.page)
            HStack(spacing: AppDesign.Space.label) {
                // 가져올 수 없는 기본 브라우저를 열어도 로그인을 가져올 수 없다.
                if resolvedFamily ?? importFamily != nil {
                    Button("\(familyName)에서 Claude 열기") {
                        openBrowserForClaude()
                    }
                }
                if expectedAccountEmail == nil {
                    Button("다른 방법으로 로그인") { step = .methodSelection }
                } else {
                    Button("계정 확인") { startChromeImport(family: resolvedFamily ?? importFamily) }
                }
            }
            .padding(.top, AppDesign.Space.row)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var fullDiskAccessView: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Text("Safari에 저장된 로그인을 읽으려면 전체 디스크 접근 권한이 필요합니다")
                .font(AppDesign.Typography.headline)
            Label("설정의 개인정보 보호 및 보안 > 전체 디스크 접근 권한을 엽니다", systemImage: "1.circle")
            Label("목록에서 \(AppDistribution.current.appName) 항목을 켭니다. 없으면 + 로 추가합니다", systemImage: "2.circle")
            Label("macOS가 다시 열라고 하면 앱을 종료한 뒤 다시 엽니다", systemImage: "3.circle")
            Text("권한을 주지 않으려면 앱에서 로그인하세요.")
                .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
            HStack(spacing: AppDesign.Space.label) {
                Button("설정 열기") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
                    {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("다시 확인") { startChromeImport(family: resolvedFamily ?? importFamily) }
                Button("앱에서 로그인") { startEmbeddedWeb() }
            }
        }
        .font(AppDesign.Typography.callout)
        .padding(AppDesign.Space.window)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Step 2B: 임베드 웹뷰

    private var embeddedWebView: some View {
        ZStack {
            LoginWebView(
                onSessionKeyFound: { key in
                    activateEmbeddedSessionKey(key)
                },
                onLoadingChanged: { _ in },
                onError: { message in
                    embeddedErrorMessage = message
                },
                onStatusChanged: { status in
                    embeddedStatusMessage = status
                },
                clearTrigger: clearTriggerSeed
            )

            if isEmbeddedActivating {
                Color.black.opacity(0.25).ignoresSafeArea()
                ProgressView("확인 중...")
                    .padding(AppDesign.Space.window)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: AppDesign.Radius.card))
            }
        }
        .overlay(alignment: .bottom) {
            if let embeddedErrorMessage {
                HStack(spacing: AppDesign.Space.row) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(embeddedErrorMessage)
                        .font(AppDesign.Typography.caption)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("닫기") { self.embeddedErrorMessage = nil }
                        .font(AppDesign.Typography.caption)
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, AppDesign.Space.content)
                .padding(.vertical, AppDesign.Space.row)
                .background(Color.orange.opacity(0.16))
            } else if let embeddedStatusMessage {
                Text(embeddedStatusMessage)
                    .font(AppDesign.Typography.caption)
                    .foregroundStyle(AppDesign.Text.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, AppDesign.Space.content)
                    .padding(.vertical, AppDesign.Space.row)
                    .background(.bar)
            }
        }
    }

    // MARK: - Step 2C: 연결 확인

    private func activatingView(message: String) -> some View {
        VStack(spacing: AppDesign.Space.section) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text(message)
                .font(AppDesign.Typography.callout)
                .foregroundStyle(AppDesign.Text.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, AppDesign.Space.page)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Step 3: 결과

    private func successView(_ summary: ActivationSummary) -> some View {
        VStack(spacing: AppDesign.Space.section) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(AppDesign.Typography.successIcon)
                .foregroundStyle(Color.green)
            Text(summary.title)
                .font(AppDesign.Typography.title3.weight(.semibold))
            if let detail = summary.detail {
                Text(detail)
                    .font(AppDesign.Typography.callout)
                    .foregroundStyle(AppDesign.Text.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, AppDesign.Space.page)
            }
            if !summary.methodLabel.isEmpty {
                Text(summary.methodLabel)
                    .font(AppDesign.Typography.caption)
                    .padding(.horizontal, AppDesign.Space.label)
                    .padding(.vertical, AppDesign.Space.compact)
                    .background(Color.green.opacity(0.12), in: Capsule())
                    .foregroundStyle(.green)
            }
            Button("완료") { onCancel() }
                .controlSize(.large)
                .padding(.top, AppDesign.Space.row)
                .keyboardShortcut(.defaultAction)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func failureView(_ context: FailureContext) -> some View {
        VStack(spacing: AppDesign.Space.section) {
            Spacer()
            Image(systemName: "xmark.octagon.fill")
                .font(AppDesign.Typography.failureIcon)
                .foregroundStyle(Color.red)
            Text(context.message)
                .font(AppDesign.Typography.callout)
                .foregroundStyle(AppDesign.Text.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, AppDesign.Space.page)
            HStack(spacing: AppDesign.Space.label) {
                if let destination = context.retryDestination {
                    Button(expectedAccountEmail == nil ? "다시 시도" : "계정 확인") { retry(to: destination) }
                        .keyboardShortcut(.defaultAction)
                }
                if expectedAccountEmail == nil {
                    Button("다른 방법으로 로그인") { step = .methodSelection }
                    Button("직접 입력") { onOpenAdvancedSettings() }
                } else {
                    Button("Claude에 로그인") {
                        ClaudeBrowserLoginDetector.openLoginPage(in: resolvedFamily ?? importFamily)
                    }
                }
            }
            .padding(.top, AppDesign.Space.row)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Step transitions

    private func goBack() {
        taskScope.cancel()
        // 단순한 룰: 어디서든 뒤로 → 방법 선택. 사용자가 길을 잃지 않도록 단일 anchor 유지.
        step = .methodSelection
        embeddedErrorMessage = nil
        embeddedStatusMessage = nil
        isEmbeddedActivating = false
    }

    private func applyOpenIntent() {
        if startCLIActivationOnOpen {
            startCLIActivation()
        } else if startChromeImportOnOpen {
            startChromeImport(family: importFamily)
        } else if startEmbeddedWebOnOpen {
            startEmbeddedWeb()
        }
    }

    /// family가 없으면 기본 브라우저, Claude 앱, 다른 브라우저 순으로 로그인이 있는 곳을 찾는다.
    private func startChromeImport(family requested: ClaudeBrowserFamily? = nil) {
        embeddedErrorMessage = nil
        step = .chromeImporting
        taskScope.run {
            let work = Task.detached(priority: .userInitiated) {
                () -> (ClaudeBrowserFamily?, Result<ClaudeBrowserImportOutcome, Error>) in
                let family: ClaudeBrowserFamily
                if let requested {
                    family = requested
                } else if let finding = ClaudeBrowserLoginDetector.findLogin(), finding.presence != .absent {
                    family = finding.family
                } else {
                    // 로그인이 없다고 확인한 브라우저의 Keychain은 읽지 않는다.
                    let app = ClaudeBrowserLoginDetector.defaultBrowserApp()
                    let message = Self.noLoginMessage(
                        unsupportedDefault: ClaudeBrowserLoginDetector.unsupportedBrowserName(app: app))
                    return (
                        app.flatMap(ClaudeBrowserLoginDetector.family(ofApp:)), .success(.unavailable(message: message))
                    )
                }
                // 창을 닫았으면 Keychain 확인 창을 띄우지 않는다.
                guard !Task.isCancelled else { return (family, .failure(CancellationError())) }
                return (family, Result { try ClaudeBrowserLoginDetector.importer(for: family).attemptImport() })
            }
            return await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
        } apply: { result in
            resolvedFamily = result.0
            applyChromeOutcome(result.1)
        }
    }

    nonisolated static func noLoginMessage(unsupportedDefault: String?) -> String {
        if let unsupportedDefault {
            return "\(unsupportedDefault)에서는 로그인을 가져올 수 없고, Claude 앱과 다른 브라우저에서도 로그인을 찾지 못했습니다. 앱에서 로그인하세요."
        }
        return "기본 브라우저와 Claude 앱에서 Claude 로그인을 찾지 못했습니다. 브라우저에서 claude.ai에 로그인한 뒤 잠시 후 다시 시도하세요."
    }

    @MainActor
    private func applyChromeOutcome(_ outcome: Result<ClaudeBrowserImportOutcome, Error>) {
        switch outcome {
        case .success(.importedSession(let session)):
            activateChrome(candidate: session)
        case .success(.importedSessionCandidates(let candidates)):
            if candidates.count == 1, let only = candidates.first {
                activateChrome(candidate: only)
            } else {
                step = .chromeCandidates(candidates)
            }
        case .success(.manualSessionKeyRequired(let message)):
            step = .chromeUnavailable(message: message)
        case .success(.unavailable(let message)):
            step = .chromeUnavailable(message: message)
        case .success(.needsFullDiskAccess):
            step = .fullDiskAccess
        case .failure(let error):
            step = .chromeUnavailable(message: error.localizedDescription)
        }
    }

    private func activateChrome(candidate: ClaudeBrowserImportedSession) {
        let methodLabel = candidate.family == .claudeApp ? "Claude 앱" : "\(candidate.family.displayName) 프로필"
        // Claude 앱에는 프로필이 없다.
        let profile = candidate.family == .claudeApp ? nil : candidate.readableProfileName
        let detail = [candidate.accountEmail, profile]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " · ")

        step = .chromeActivating
        runActivation(retryDestination: .chromeImport) {
            try await onSessionKeyFound(
                candidate.sessionKey, candidate.displayName, .chromeProfile, candidate.sourceDetail,
                ClaudeBrowserSource(family: candidate.family, profileName: candidate.profileName))
            if let expectedAccountEmail {
                return ActivationSummary(title: "계정을 추가했습니다", detail: expectedAccountEmail, methodLabel: "")
            }
            return ActivationSummary(
                title: "\(methodLabel) 로그인을 연결했습니다",
                detail: detail.isEmpty ? nil : detail, methodLabel: methodLabel)
        }
    }

    private func startEmbeddedWeb() {
        embeddedErrorMessage = nil
        embeddedStatusMessage = nil
        clearTriggerSeed += 1  // 새 진입마다 쿠키 초기화 (clearOnOpen 효과)
        step = .embeddedWeb
    }

    private func activateEmbeddedSessionKey(_ key: String) {
        guard !isEmbeddedActivating else { return }
        isEmbeddedActivating = true
        runActivation(retryDestination: .embeddedWeb) {
            try await onSessionKeyFound(key, nil, .embeddedWebLogin, nil, nil)
            return ActivationSummary(title: "claude.ai 로그인을 연결했습니다", methodLabel: "앱에서 로그인")
        }
    }

    private func startCLIActivation() {
        step = .cliActivating
        runActivation(retryDestination: .cliActivation) {
            try await onActivateCLI()
        }
    }

    private func runActivation(
        retryDestination: RetryDestination, operation: @escaping @MainActor () async throws -> ActivationSummary
    ) {
        taskScope.run {
            do { return Result<ActivationSummary, Error>.success(try await operation()) } catch {
                return Result<ActivationSummary, Error>.failure(error)
            }
        } apply: { result in
            isEmbeddedActivating = false
            switch result {
            case .success(let summary): step = .success(summary)
            case .failure(is CancellationError):
                if expectedAccountEmail == nil {
                    step = .methodSelection
                } else {
                    onCancel()
                }
            case .failure(let error):
                step = .failure(FailureContext(message: error.localizedDescription, retryDestination: retryDestination))
            }
        }
    }

    /// failure 화면에서 "다시 시도" 클릭 시, 어디로 돌려보낼지 결정하고 진입 부수효과를 발동한다.
    private func retry(to destination: RetryDestination) {
        switch destination {
        case .methodSelection:
            step = .methodSelection
        case .chromeImport:
            startChromeImport(family: resolvedFamily ?? importFamily)
        case .embeddedWeb:
            startEmbeddedWeb()
        case .cliActivation:
            startCLIActivation()
        }
    }

    private func preloadCLIPreviewIfNeeded() async {
        if didLoadCLIPreview { return }
        let preview = await onLoadCLIPreview()
        guard !Task.isCancelled else { return }
        await MainActor.run {
            self.cliPreview = preview
            self.didLoadCLIPreview = true
        }
    }

    private func openBrowserForClaude() {
        let targetURL = URL(string: "https://claude.ai/settings/usage")!
        let family = resolvedFamily ?? importFamily
        if let appURL = family?.bundleIdentifiers.lazy.compactMap({
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }).first {
            NSWorkspace.shared.open(
                [targetURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        NSWorkspace.shared.open(targetURL)
    }
}
