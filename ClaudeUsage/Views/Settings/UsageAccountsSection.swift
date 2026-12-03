import AppKit
import SwiftUI

/// 계정 패널 맨 위의 계정 목록. 여러 계정 설정은 서비스마다 따로 정한다.
struct UsageAccountsSection: View {
    @ObservedObject var controller: UsageAccountsController
    let service: PopoverService
    /// 앱 화면이 처리하는 계정 추가 방법(브라우저에서 가져오기, 앱에서 로그인, 세션 키 직접 입력)
    var onAdd: (UsageAccountAddMethod) -> Void
    /// 앱에 저장한 웹 로그인을 지운다. 인자는 웹 로그인 id.
    var onDeleteWebLogin: (String) -> Void
    var claudeAccounts: [ClaudeAccount] = []
    var menuBarVisible = true
    var onReconnectDefaultClaude: (() -> Void)?
    var refreshMenuBarUsage: (() -> Void)?
    @State private var reconnectFailed = false
    @State private var isAdding = false
    @State private var organizationLogin: ClaudeWebLoginOption?
    @State private var disconnectingClaude: UsageAccount?
    @State private var isDisconnectingClaude = false
    @State private var deletingWebLogin: ClaudeWebLoginOption?
    @State private var deletingManagedLogin: UsageAccountsController.ManagedLoginDeletion?
    @State private var managedLoginDeleteError: String?
    @State private var renaming: UsageAccount?
    @State private var newName = ""
    @State private var switching: SwitchRequest?
    @State private var isSwitching = false
    @State private var switchResult: String?
    @State private var accountDrag: AccountOrderDrag?
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var dragContext = AccountOrderDragContext()
    @FocusState private var focusedAccountID: String?
    @Namespace private var accountListSpace

    struct SwitchRequest: Identifiable {
        let account: UsageAccount
        let plan: UsageAccountSwitchPlan
        var id: String { account.id }
    }

    private var accounts: [UsageAccount] { controller.displayAccounts(for: service) }
    private var isMultiAccountEnabled: Bool { controller.isMultiAccountEnabled(service) }
    private var accountIDs: [String] { accounts.map(\.id) }
    private var rowGap: CGFloat { 2 * AppDesign.Space.row + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
            let webLogins = (controller.provider(for: service) as? ClaudeUsageAccountProvider)?.storedWebLogins ?? []
            HStack(spacing: AppDesign.Space.row) {
                Toggle(
                    "계정별 사용량",
                    isOn: Binding(
                        get: { isMultiAccountEnabled }, set: { controller.setMultiAccountEnabled($0, for: service) })
                )
                .toggleStyle(.switch)
                .help("켜 두면 다른 계정의 사용량도 5분마다 확인합니다. 끄면 메뉴바에 선택한 계정만 표시합니다.")
                Spacer(minLength: AppDesign.Space.row)
                if service == .claude {
                    Button("다른 연결 방법") { isAdding = true }
                    Button("계정 추가") { onAdd(.claudeCodeLogin) }
                } else {
                    Button("계정 추가") { isAdding = true }
                }
            }.controlSize(.small)
            if reconnectFailed {
                Text("이 웹 로그인을 찾을 수 없습니다. 계정 목록을 다시 확인하세요.")
                    .font(AppDesign.Typography.caption).foregroundStyle(.orange)
            }
            if let notice = controller.revertedSwitch[service] {
                HStack {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(AppDesign.Typography.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("확인") { controller.dismissRevertNotice(service) }.controlSize(.small)
                }
            }
            if let locations = controller.managedLoginRecoveryLocations[service], !locations.isEmpty {
                Text("원래 위치로 돌려놓지 못한 로그인 폴더가 보존되어 있습니다.")
                    .font(AppDesign.Typography.caption).foregroundStyle(.orange)
                ForEach(locations, id: \.self) { location in
                    Button("Finder에서 보기") {
                        NSWorkspace.shared.activateFileViewerSelecting([location])
                    }
                    .controlSize(.small)
                    .help(location.path)
                }
            }
            if let message = controller.preferenceSaveError {
                Text(message).font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isSwitching {
                HStack(spacing: AppDesign.Space.row) {
                    ProgressView().controlSize(.small)
                    Text("전환 중").font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                }
            }
            if service == .codex, controller.preferences[.codex].menuBarAccountID != nil {
                if case .missing = controller.codexMenuBarTarget {
                    Text("메뉴바에 선택한 계정의 로그인을 찾지 못했습니다.")
                        .font(AppDesign.Typography.caption)
                }
                Button("메뉴바에서 기본 로그인 따라가기") { controller.showDefaultCodexInMenuBar() }
                    .controlSize(.small)
            }
            if service == .claude, accounts.isEmpty {
                Text("연결된 Claude 계정이 없습니다.")
                    .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
            } else {
                accountList(webLogins: webLogins)
            }
        }
        .onChange(of: accountIDs) { _, _ in cancelAccountDrag() }
        .onDisappear { cancelAccountDrag() }
        .sheet(isPresented: $isAdding) {
            if let provider = controller.provider(for: service) {
                AddUsageAccountSheet(controller: controller, provider: provider, onAdd: onAdd) { isAdding = false }
            }
        }
        .sheet(item: $organizationLogin) { login in
            if let provider = controller.provider(for: .claude) as? ClaudeUsageAccountProvider {
                ClaudeTrackedOrganizationsSheet(
                    controller: controller, provider: provider, reference: login.id, loginLabel: login.label,
                    onCancel: { organizationLogin = nil }, onDone: { organizationLogin = nil })
            }
        }
        .confirmationDialog(
            "Claude 계정 연결을 해제할까요?",
            isPresented: Binding(get: { disconnectingClaude != nil }, set: { if !$0 { disconnectingClaude = nil } }),
            presenting: disconnectingClaude
        ) { account in
            Button("연결 해제", role: .destructive) {
                disconnectingClaude = nil
                isDisconnectingClaude = true
                Task {
                    if await !controller.disconnectManagedClaude(account) {
                        managedLoginDeleteError = "연결을 해제하지 못했습니다. 목록에서 계정을 다시 확인해 주세요."
                    }
                    isDisconnectingClaude = false
                }
            }
            Button("취소", role: .cancel) { disconnectingClaude = nil }
        } message: { account in
            let organization = UsageAccountTableLabel.organizationDisplayName(for: account.identity, service: .claude)
            Text(
                [organization, account.identity.email].compactMap { $0 }.joined(separator: " / ")
                    + "\n이 앱에 연결한 Claude Code 로그인을 제거합니다.")
        }
        .confirmationDialog(
            "\(service.displayName) 기본 로그인 전환",
            isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } }),
            presenting: switching
        ) { request in
            Button(request.plan.confirmTitle) { perform(request) }
            Button("취소", role: .cancel) { switching = nil }
        } message: { request in
            Text(request.plan.message)
        }
        .alert(
            "기본 로그인 전환", isPresented: Binding(get: { switchResult != nil }, set: { if !$0 { switchResult = nil } })
        ) {
            Button("확인") { switchResult = nil }
        } message: {
            Text(switchResult ?? "")
        }
        .confirmationDialog(
            "웹 로그인을 지울까요?",
            isPresented: Binding(get: { deletingWebLogin != nil }, set: { if !$0 { deletingWebLogin = nil } }),
            presenting: deletingWebLogin
        ) { login in
            Button("지우기", role: .destructive) {
                onDeleteWebLogin(login.id)
                deletingWebLogin = nil
            }
            Button("취소", role: .cancel) { deletingWebLogin = nil }
        } message: { login in
            Text("\(login.label)\n이 앱에 저장한 로그인만 지웁니다. 브라우저와 Claude 앱의 로그인은 그대로입니다.")
        }
        .confirmationDialog(
            "로그인 폴더를 휴지통으로 옮길까요?",
            isPresented: Binding(get: { deletingManagedLogin != nil }, set: { if !$0 { deletingManagedLogin = nil } }),
            presenting: deletingManagedLogin
        ) { request in
            Button("휴지통으로 옮기기", role: .destructive) {
                deletingManagedLogin = nil
                switch controller.deleteManagedLogin(request) {
                case .deleted: break
                case .changed:
                    managedLoginDeleteError = "로그인 또는 폴더가 바뀌었습니다. 목록에서 다시 확인해 주세요."
                case .failed:
                    managedLoginDeleteError = "로그인 폴더를 옮기지 못했습니다. 목록에서 다시 시도할 수 있습니다."
                case .partial(let moved, let remaining):
                    managedLoginDeleteError = "폴더 \(moved)개를 옮겼습니다. 남은 \(remaining)개는 목록에서 다시 확인해 주세요."
                case .retained(let recovery, let moved):
                    let movedMessage = moved == 0 ? "" : "폴더 \(moved)개를 휴지통으로 옮겼습니다.\n"
                    managedLoginDeleteError =
                        movedMessage
                        + "원래 위치로 돌려놓지 못한 폴더가 아래에 보존되어 있습니다.\n\(recovery.path)"
                }
            }
            Button("취소", role: .cancel) { deletingManagedLogin = nil }
        } message: { request in
            let paths = request.folders.map(\.path).joined(separator: "\n")
            Text("\(request.name)의 앱 관리 로그인 폴더를 휴지통으로 옮깁니다.\n\(paths)")
        }
        .alert(
            "계정 연결 해제",
            isPresented: Binding(
                get: { managedLoginDeleteError != nil }, set: { if !$0 { managedLoginDeleteError = nil } })
        ) {
            Button("확인") { managedLoginDeleteError = nil }
        } message: {
            Text(managedLoginDeleteError ?? "")
        }
        .alert("이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("이름", text: $newName)
            Button("저장") {
                if let renaming { controller.rename(renaming, to: newName) }
                renaming = nil
            }
            Button("취소", role: .cancel) { renaming = nil }
        }
    }

    private func accountList(webLogins: [ClaudeAccount]) -> some View {
        let labels = controller.tableLabels(for: accounts, includeAliases: false)
        let displayedIDs = accountDrag?.displayedIDs ?? accountIDs
        let emailHeadings = claudeEmailHeadings
        return VStack(alignment: .leading, spacing: rowGap) {
            ForEach(accounts) { account in
                let isDragging = accountDrag?.id == account.id
                VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                    if let email = emailHeadings[account.id] {
                        Text(email)
                            .font(AppDesign.Typography.caption.weight(.semibold))
                            .foregroundStyle(AppDesign.Text.secondary)
                            .accessibilityAddTraits(.isHeader)
                            .textSelection(.enabled)
                    }
                    row(account, scope: labels[account.id]?.scopeName, webLogins: webLogins)
                }
                .background {
                    if isDragging {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                    }
                }
                .overlay {
                    if isDragging {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.accentColor, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) {
                    if !isDragging, account.id != displayedIDs.first { accountDivider }
                }
                .offset(
                    y: isDragging
                        ? accountDrag?.translation ?? 0
                        : accountDrag?.offset(for: account.id, gap: rowGap) ?? 0
                )
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: AccountOrderRowFrames.self,
                            value: [account.id: geometry.frame(in: .named(accountListSpace))])
                    }
                }
                .zIndex(isDragging ? 1 : 0)
            }
        }
        .coordinateSpace(name: accountListSpace)
        .onPreferenceChange(AccountOrderRowFrames.self) { frames in
            rowFrames = frames
            if let accountDrag, accountDrag.targetFrames != frames { cancelAccountDrag() }
        }
        .background { AccountOrderDragAnchor(context: dragContext).allowsHitTesting(false) }
    }

    private var claudeEmailHeadings: [String: String] {
        guard service == .claude else { return [:] }
        var headings: [String: String] = [:]
        var previousEmail: String?
        // Keep the settings rows in the same persisted order as the popover.
        for account in accounts {
            let email = account.identity.email
            if let email, email.lowercased() != previousEmail { headings[account.id] = email }
            previousEmail = email?.lowercased()
        }
        return headings
    }

    private func cancelAccountDrag() {
        dragContext.activeSurface?.cancelDrag()
        accountDrag = nil
    }

    private var accountDivider: some View {
        Divider()
            .offset(y: -rowGap / 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func dragInput(for accountID: String, isHandle: Bool) -> some View {
        AccountOrderDragInput(
            accountID: accountID, isHandle: isHandle, context: dragContext,
            onClick: {
                if isHandle { focusedAccountID = accountID }
            },
            onBegin: { point in
                let ids = accountIDs
                guard let sourceFrame = rowFrames[accountID],
                    ids.allSatisfy({ rowFrames[$0] != nil })
                else { return false }
                accountDrag = AccountOrderDrag(
                    id: accountID, originalIDs: ids, sourceFrame: sourceFrame,
                    targetFrames: rowFrames, startY: point.y)
                return true
            },
            onUpdate: { point, isInside in
                guard var drag = accountDrag, drag.id == accountID else { return }
                drag.update(at: point.y, isInside: isInside)
                accountDrag = drag
            },
            onFinish: { point, isInside in
                guard var drag = accountDrag, drag.id == accountID else { return }
                accountDrag = nil
                guard drag.originalIDs == accountIDs else { return }
                drag.update(at: point.y, isInside: isInside)
                if let destination = drag.destination {
                    controller.moveAccount(
                        id: accountID, in: service, relativeTo: destination.targetID, after: destination.after)
                }
                focusedAccountID = accountID
            },
            onCancel: { accountDrag = nil }
        )
        .accessibilityHidden(true)
    }

    private func row(
        _ account: UsageAccount, scope: String?, webLogins: [ClaudeAccount]
    ) -> some View {
        let hidden = controller.isHidden(account)
        let isRuntime = controller.isMenuBarSelected(account)
        let label = SettingsAccountRowLabel(
            account: account, alias: controller.alias(for: account), scope: scope,
            plan: controller.states[account.id]?.usage?.planLabel ?? claudePlan(for: account),
            includesEmail: service != .claude)
        let name = label.title
        let issue = controller.states[account.id]?.issue
        let isManagedClaude = service == .claude && controller.isAppManagedClaude(account)
        let needsLogin = issue == .loginExpired
        let status = statusText(account, hidden: hidden, isRuntime: isRuntime)
        let logins = ClaudeWebLoginOption.originals(for: account, logins: webLogins)
        return HStack(alignment: .top, spacing: AppDesign.Space.row) {
            if accounts.count > 1 {
                let handle = Image(systemName: "line.3.horizontal")
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                Button {
                    focusedAccountID = account.id
                } label: {
                    handle
                }
                .buttonStyle(.plain)
                .focused($focusedAccountID, equals: account.id)
                .onMoveCommand { direction in
                    if direction == .up { controller.moveAccount(account, by: -1) }
                    if direction == .down { controller.moveAccount(account, by: 1) }
                }
                .help("드래그하거나 위아래 방향키로 계정 순서 변경")
                .accessibilityLabel("\(name) 표시 순서")
                .accessibilityIdentifier("settings-account-order-handle")
                .accessibilityActions {
                    if controller.canMoveAccount(account, by: -1) {
                        Button("위로 이동") { controller.moveAccount(account, by: -1) }
                    }
                    if controller.canMoveAccount(account, by: 1) {
                        Button("아래로 이동") { controller.moveAccount(account, by: 1) }
                    }
                }
                .overlay { dragInput(for: account.id, isHandle: true) }
            }
            VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                Text(name)
                    .font(AppDesign.Typography.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .help(name)
                    .overlay {
                        if accounts.count > 1 { dragInput(for: account.id, isHandle: false) }
                    }
                if let detail = label.detail {
                    Text(detail).font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                        .lineLimit(2).textSelection(.enabled)
                }
                HStack(spacing: AppDesign.Space.row) {
                    if service == .claude, account.isDefaultLogin {
                        Text("기본 Claude Code 로그인")
                            .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                    }
                    if isRuntime && menuBarVisible {
                        Label("메뉴바에 표시 중", systemImage: "menubar.rectangle")
                            .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                    }
                    if !status.isEmpty {
                        Text(status)
                            .font(AppDesign.Typography.caption)
                            .foregroundStyle(needsLogin ? Color.orange : AppDesign.Text.secondary)
                            .help(
                                issue == .executableNotFound
                                    ? ClaudeCodeCredentialIssue.executableNotFoundExplanation : status)
                    }
                }
                if let notice = controller.recoveryNotice(for: account) {
                    Text(notice).font(AppDesign.Typography.metadata).foregroundStyle(AppDesign.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !isManagedClaude, let reconnect = controller.reconnectTarget, reconnect.id == account.id,
                    account.sources.allSatisfy({ $0.role != .web }), let provider = controller.provider(for: service)
                {
                    Text("터미널에서 해당 폴더의 로그인을 갱신한 뒤 다시 확인하세요.")
                        .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                    ForEach(account.sources.filter { $0.role != .web }, id: \.self) { source in
                        let quotedPath = "'" + source.reference.replacingOccurrences(of: "'", with: "'\\''") + "'"
                        let command = service == .codex ? "codex login" : "claude auth login"
                        Text("\(provider.configDirectoryVariable)=\(quotedPath) \(command)")
                            .font(AppDesign.Typography.compactValue).textSelection(.enabled)
                    }
                    Button("다시 확인") {
                        if controller.isMenuBarSelected(account) {
                            refreshMenuBarUsage?()
                        } else {
                            controller.recheckCLILogin(account)
                        }
                    }.controlSize(.small)
                }
                HStack(spacing: AppDesign.Space.row) {
                    if controller.canShowInMenuBar(account), !(service == .codex && account.isDefaultLogin) {
                        Button("메뉴바에 표시") { controller.showInMenuBar(account) }
                    }
                    if controller.canSwitch(to: account) {
                        Button("기본 로그인 전환") {
                            if let plan = controller.switchPlan(for: account) {
                                switching = SwitchRequest(account: account, plan: plan)
                            }
                        }
                    }
                }
                .controlSize(.small)
                .disabled(isSwitching)
            }
            Spacer(minLength: AppDesign.Space.row)
            if needsLogin {
                if isManagedClaude {
                    Button("다시 로그인") { controller.requestReconnect(service: service, accountID: account.id) }
                        .controlSize(.small)
                } else if service == .claude, let login = logins.count == 1 ? logins.first : nil {
                    Button("다시 로그인") { reconnectFailed = !controller.reconnectClaudeWebLogin(reference: login.id) }
                        .controlSize(.small)
                } else if service == .claude, account.isDefaultLogin, let onReconnectDefaultClaude {
                    Button("다시 로그인", action: onReconnectDefaultClaude).controlSize(.small)
                }
            }
            Menu {
                menuItems(
                    account, hidden: hidden, isRuntime: isRuntime, logins: logins, isManagedClaude: isManagedClaude)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("\(name) 계정 관리")
        }
        .opacity(hidden && isMultiAccountEnabled ? 0.5 : 1)
        .padding(.vertical, AppDesign.Space.tight)
    }

    @ViewBuilder
    private func menuItems(
        _ account: UsageAccount, hidden: Bool, isRuntime: Bool, logins: [ClaudeWebLoginOption],
        isManagedClaude: Bool
    ) -> some View {
        Button("표시 이름 변경") {
            newName = controller.alias(for: account)
            renaming = account
        }
        if accounts.count > 1 {
            Button("위로 이동") { controller.moveAccount(account, by: -1) }
                .disabled(!controller.canMoveAccount(account, by: -1))
            Button("아래로 이동") { controller.moveAccount(account, by: 1) }
                .disabled(!controller.canMoveAccount(account, by: 1))
        }
        if isMultiAccountEnabled {
            Button(hidden ? "보이기" : "숨기기") { controller.setHidden(!hidden, account) }
                .disabled(!hidden && !controller.canHide(account))
            if !isRuntime {
                let archived = controller.isArchived(account)
                Button(archived ? "보관 해제" : "보관") { controller.setArchived(!archived, account) }
            }
        }
        if logins.count == 1, let login = logins.first {
            Button("표시할 조직 선택") { organizationLogin = login }
        } else if !logins.isEmpty {
            Menu("표시할 조직 선택") {
                ForEach(logins) { login in
                    Button(login.label) { organizationLogin = login }
                }
            }
        }
        if !isManagedClaude, isRuntime, account.isDefaultLogin, let onReconnectDefaultClaude {
            Button("기본 로그인 다시 연결", action: onReconnectDefaultClaude)
        }
        if controller.states[account.id]?.issue == .loginExpired || (!isManagedClaude && isRuntime), logins.count > 1 {
            Menu("웹 로그인 다시 연결") {
                ForEach(logins) { login in
                    Button(login.label) { reconnectFailed = !controller.reconnectClaudeWebLogin(reference: login.id) }
                }
            }
        }
        if !isManagedClaude, isRuntime, logins.count == 1, let login = logins.first {
            Button("웹 로그인 다시 연결") { reconnectFailed = !controller.reconnectClaudeWebLogin(reference: login.id) }
        }
        if controller.states[account.id]?.issue == .needsPermission {
            Button("조회 권한 허용") { controller.grantPermission(for: account) }
        } else if isManagedClaude, controller.states[account.id]?.issue != .loginExpired,
            !controller.isArchived(account)
        {
            Button("사용량 다시 확인") { controller.grantPermission(for: account) }
        }
        if !isManagedClaude, account.sources.contains(where: { $0.role != .web }),
            service != .claude
                || (controller.states[account.id]?.issue == .loginExpired
                    && logins.isEmpty && !(account.isDefaultLogin && onReconnectDefaultClaude != nil))
        {
            Button("CLI 로그인 다시 연결") { controller.requestReconnect(service: service, accountID: account.id) }
        }
        if controller.isUserAdded(account) {
            Divider()
            Button("추가한 폴더 연결 해제") { controller.removeDirectory(account) }
        }
        if isManagedClaude {
            Divider()
            Button("연결 해제", role: .destructive) { disconnectingClaude = account }
                .disabled(isDisconnectingClaude)
        } else if !controller.managedFolders(of: account).isEmpty {
            Divider()
            Button("앱에서 추가한 로그인 지우기", role: .destructive) {
                if let request = controller.prepareManagedLoginDeletion(account) {
                    deletingManagedLogin = request
                } else {
                    controller.rediscover()
                    managedLoginDeleteError = "로그인 폴더의 소유자를 확인하지 못했습니다. 목록에서 다시 확인해 주세요."
                }
            }
        }
        if let first = logins.first {
            Divider()
            if logins.count == 1 {
                Button("웹 로그인 지우기", role: .destructive) { deletingWebLogin = first }
            } else {
                Menu("웹 로그인 지우기") {
                    ForEach(logins) { login in
                        Button(login.label, role: .destructive) { deletingWebLogin = login }
                    }
                }
            }
        }
    }

    private func claudePlan(for account: UsageAccount) -> String? {
        guard account.service == .claude, let organization = account.identity.organizationID else { return nil }
        return claudeAccounts.first { login in
            guard login.identity.organizationID == organization, login.identity.planLabel != nil else { return false }
            return account.sources.contains {
                $0.role == .web
                    ? $0.reference == login.id : $0.role == .defaultLogin && login.kind == .claudeCodeExternal
            }
        }?.identity.planLabel
    }

    private func perform(_ request: SwitchRequest) {
        switching = nil
        isSwitching = true
        Task {
            let failure = await controller.switchDefault(to: request.account, plan: request.plan)
            isSwitching = false
            switchResult = failure ?? "전환했습니다."
        }
    }

    private func statusText(_ account: UsageAccount, hidden: Bool, isRuntime: Bool) -> String {
        if controller.recoveryNotice(for: account) != nil { return "다시 연결 필요" }
        let issue = controller.states[account.id]?.issue
        if issue == .loginExpired { return "로그인 만료" }
        if issue == .manualRefreshRequired { return "사용량 다시 확인 필요" }
        if issue == .needsPermission { return "조회 권한 필요" }
        guard isMultiAccountEnabled else { return "" }
        if hidden { return "숨김" }
        if isRuntime && service != .claude { return "" }
        let state = controller.states[account.id] ?? UsageAccountState()
        switch state.status(isArchived: controller.isArchived(account)) {
        case .checking: return "확인 중"
        case .current: return state.fetchedAt.map { TimeFormatter.elapsed(since: $0) } ?? ""
        case .stale: return UsageStatusLabel.previousValue
        case .failed: return "확인 실패"
        case .loginExpired: return "로그인 만료"
        case .manualRefreshRequired: return "사용량 다시 확인 필요"
        case .needsPermission: return "허용 필요"
        case .executableNotFound: return "Claude Code 없음"
        case .archived: return "보관"
        }
    }
}

nonisolated struct SettingsAccountRowLabel: Equatable {
    let title: String
    let detail: String?

    init(account: UsageAccount, alias: String, scope: String?, plan: String?, includesEmail: Bool = true) {
        let email = account.identity.email
        let organization =
            account.identity.organizationID != nil
            ? scope : UsageAccountTableLabel.organizationDisplayName(for: account.identity, service: account.service)
        title =
            [alias, organization, email, scope].compactMap { $0 }.first { !$0.isEmpty }
            ?? "이름 없는 계정"
        var seen: Set<String> = [title.lowercased()]
        let parts = [organization, plan, includesEmail ? email : nil].compactMap { $0 }.filter {
            !$0.isEmpty && seen.insert($0.lowercased()).inserted
        }
        detail = parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct ClaudeTrackedOrganizationsSheet: View {
    @ObservedObject var controller: UsageAccountsController
    let provider: ClaudeUsageAccountProvider
    let reference: String
    let loginLabel: String
    var onCancel: () -> Void
    var onDone: () -> Void
    @State private var available: [UsageAccountIdentity] = []
    @State private var loading = true
    @State private var loadError: ClaudeOrganizationListIssue?
    @State private var saveError: String?
    @State private var request = 0
    @State private var changes: [String: Bool] = [:]

    private var tracked: [String: UsageAccountIdentity] {
        controller.preferences.trackedClaudeOrganizations[reference] ?? [:]
    }

    private var explicitlySelectedOrganizationID: String? {
        provider.storedWebLogins.first { $0.id == reference }?.userSelectedPreferredOrganizationID
    }

    private var representativeOrganizationID: String? {
        controller.claudeRepresentativeOrganizationID(for: reference)
    }

    private var choices: [UsageAccountIdentity] {
        let availableIDs = Set(available.compactMap(\.organizationID))
        return available
            + tracked.filter { !availableIDs.contains($0.key) }
            .sorted { $0.key < $1.key }.map(\.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
            Text("조직 선택").font(AppDesign.Typography.headline)
            Text(loginLabel).font(AppDesign.Typography.subheadline).textSelection(.enabled)
            if loading { ProgressView().controlSize(.small) }
            if let loadError {
                Text(loadError.message).font(AppDesign.Typography.caption).foregroundStyle(.secondary)
                HStack {
                    if loadError.canReconnect {
                        Button("이 웹 로그인 다시 연결") {
                            if controller.reconnectClaudeWebLogin(reference: reference) {
                                onDone()
                            } else {
                                self.loadError = .changed
                            }
                        }
                    }
                    Button("다시 불러오기") {
                        loading = true
                        self.loadError = nil
                        request += 1
                    }.disabled(loading)
                }
            }
            if let saveError { Text(saveError).font(AppDesign.Typography.caption).foregroundStyle(.secondary) }
            if !loading && choices.isEmpty && loadError == nil { Text("이 로그인에서 확인된 조직이 없습니다.") }
            ScrollView {
                VStack(alignment: .leading, spacing: AppDesign.Space.row) {
                    ForEach(choices, id: \.organizationID) { identity in
                        if let id = identity.organizationID {
                            let name =
                                UsageAccountTableLabel.organizationDisplayName(for: identity, service: .claude) ?? ""
                            let duplicate = choices.contains {
                                $0.organizationID != id
                                    && UsageAccountTableLabel.organizationDisplayName(for: $0, service: .claude) == name
                            }
                            let label = name.isEmpty || duplicate ? "\(name.isEmpty ? "조직" : name) (\(id))" : name
                            if representativeOrganizationID == id {
                                let row = controller.accounts[.claude]?.first {
                                    $0.sources.contains(.init(role: .web, reference: reference))
                                }
                                let active = row.map(controller.isRuntime) == true
                                Toggle("\(label) (\(active ? "메뉴바 표시 중" : "이 로그인의 대표 조직"))", isOn: .constant(true))
                                    .disabled(true)
                            } else {
                                Toggle(
                                    label,
                                    isOn: Binding(
                                        get: { changes[id] ?? (tracked[id] != nil) },
                                        set: { enabled in changes[id] = (tracked[id] != nil) == enabled ? nil : enabled
                                        }))
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if let organizationID = explicitlySelectedOrganizationID {
                    Button("자동 선택으로 되돌리기") {
                        guard
                            controller.restoreAutomaticClaudeOrganization(
                                reference: reference, expectedOrganizationID: organizationID)
                        else {
                            saveError = "자동 선택으로 되돌리지 못했습니다. 로그인 상태를 확인하세요."
                            return
                        }
                        onDone()
                    }
                    .disabled(!changes.isEmpty)
                }
                Spacer()
                Button("취소", action: onCancel).keyboardShortcut(.cancelAction)
                Button("적용") {
                    let changed = choices.filter { $0.organizationID != representativeOrganizationID }
                    let adding = changed.filter { $0.organizationID.flatMap { changes[$0] } == true }
                    let removing = changed.filter { $0.organizationID.flatMap { changes[$0] } == false }
                    guard
                        controller.applyClaudeOrganizationSelection(
                            reference: reference, adding: adding, removing: removing,
                            representative: available.first { $0.organizationID == representativeOrganizationID })
                    else {
                        saveError = controller.preferenceSaveError ?? "조직 선택을 저장하지 못했습니다. 로그인 상태를 확인하세요."
                        return
                    }
                    onDone()
                }.disabled(changes.isEmpty || loading || loadError != nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(AppDesign.Space.window)
        .frame(width: 400, height: 280)
        .task(id: request) {
            let current = request
            loading = true
            loadError = nil
            do {
                await controller.discoverAndWait()
                try Task.checkCancellation()
                let organizations = try await provider.availableOrganizations(for: reference)
                guard !Task.isCancelled, current == request else { return }
                available = organizations
                loadError = nil
            } catch {
                guard !Task.isCancelled, current == request else { return }
                available = []
                loadError = error is CancellationError ? .changed : ClaudeOrganizationListIssue(error)
            }
            loading = false
        }
    }
}

struct ClaudeWebLoginOption: Identifiable {
    let login: ClaudeAccount
    let title: String
    let detail: String?
    var id: String { login.id }
    var label: String { [title, detail].compactMap { $0 }.joined(separator: " / ") }

    static func originals(for account: UsageAccount, logins: [ClaudeAccount]) -> [Self] {
        options(for: logins.filter { account.sources.contains(.init(role: .web, reference: $0.id)) })
    }

    private static func sourceLabel(for login: ClaudeAccount) -> String? {
        if let browser = login.browserSource {
            return "\(browser.family.displayName) / \(browser.profileName)"
        }
        if let detail = login.sourceDetail { return detail }
        switch login.source {
        case .chromeProfile: return login.browserFamily.displayName
        case .embeddedWebLogin: return "앱에서 로그인"
        case .manualInput: return "직접 입력"
        case .legacyMigration: return "이전 버전에서 가져온 로그인"
        case .claudeCodeCLI, .none: return nil
        }
    }

    private static func organizationLabel(for login: ClaudeAccount) -> String? {
        UsageAccountTableLabel.organizationDisplayName(
            login.identity.organizationName, email: login.identity.email, service: .claude)
    }

    static func options(for accounts: [ClaudeAccount]) -> [Self] {
        var seen: Set<String> = []
        let web = accounts.filter { $0.isWebSession && seen.insert($0.id).inserted }
        return web.map { login in
            let title = login.identity.email ?? login.displayName
            let source = sourceLabel(for: login)
            let organization = organizationLabel(for: login)
            let duplicates = web.filter { other in
                other.id != login.id
                    && (other.identity.email ?? other.displayName).caseInsensitiveCompare(title) == .orderedSame
                    && organizationLabel(for: other) == organization
            }
            var details = [organization, source].compactMap { $0 }.filter {
                $0.caseInsensitiveCompare(title) != .orderedSame
            }
            let sameSource = duplicates.filter { sourceLabel(for: $0) == source }
            if !sameSource.isEmpty {
                let date = login.createdAt.formatted(date: .abbreviated, time: .standard)
                details.append("\(date) 연결")
                let sameDate = sameSource.filter {
                    $0.createdAt.formatted(date: .abbreviated, time: .standard) == date
                }
                if !sameDate.isEmpty {
                    let suffix = login.id.suffix(6)
                    let collision = sameDate.contains { $0.id.suffix(6) == suffix }
                    details.append("연결 ID " + (collision ? login.id : String(suffix)))
                }
            }
            return Self(login: login, title: title, detail: details.isEmpty ? nil : details.joined(separator: " / "))
        }
    }
}

struct AddUsageAccountSheet: View {
    @ObservedObject var controller: UsageAccountsController
    let provider: any UsageAccountProvider
    var onAdd: (UsageAccountAddMethod) -> Void
    var onDone: () -> Void
    @StateObject private var deviceLogin = CodexDeviceLogin()
    @State private var browser: ClaudeBrowserFamily?
    @State private var accountEmail = ""
    @State private var noSupportedBrowser = false
    @State private var advanced = false

    var body: some View { addMethods }

    private var requestedEmail: String { accountEmail.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canOpenClaudeLogin: Bool {
        let parts = requestedEmail.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } && !requestedEmail.contains(where: \.isWhitespace)
    }

    private var addMethods: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Text("\(provider.service.displayName) 계정 추가").font(AppDesign.Typography.headline)
            if provider.service == .claude {
                if let browser {
                    Text("\(browser.displayName)에서 \(requestedEmail)로 로그인하세요.")
                    Text("이미 다른 계정이 열려 있으면 별도 브라우저 프로필에서 Claude에 로그인하세요.")
                        .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                    Button("계정 확인") { handOff(.browserLogin(browser, email: requestedEmail)) }
                        .buttonStyle(.borderedProminent)
                    Button("뒤로") { self.browser = nil }
                } else {
                    TextField("추가할 계정 이메일", text: $accountEmail)
                    Button("Claude에 로그인") {
                        guard
                            let family = ClaudeBrowserLoginDetector.orderedFamilies(
                                defaultFamily: ClaudeBrowserLoginDetector.defaultBrowserFamily(),
                                isInstalled: ClaudeBrowserLoginDetector.isInstalled
                            ).first(where: { $0 != .claudeApp })
                        else {
                            noSupportedBrowser = true
                            advanced = true
                            return
                        }
                        browser = family
                        ClaudeBrowserLoginDetector.openLoginPage(in: family)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canOpenClaudeLogin)
                    if noSupportedBrowser { Text("가져오기를 지원하는 브라우저가 없습니다. 앱에서 로그인하세요.") }
                    DisclosureGroup("다른 연결 방법", isExpanded: $advanced) {
                        VStack(alignment: .leading, spacing: AppDesign.Space.row) {
                            cliHint
                            ForEach(provider.addMethods, id: \.self) { option($0) }
                        }.padding(.top, AppDesign.Space.row)
                    }
                }
            } else {
                cliHint
                ForEach(provider.addMethods, id: \.self) { method in
                    option(method)
                    if method == .deviceLogin { deviceLoginStatus }
                }
            }
            HStack {
                Spacer()
                Button("닫기") { onDone() }
            }
        }
        .padding(AppDesign.Space.window)
        .frame(width: 440)
        // 다른 방법을 고르거나 Esc로 닫아도 진행 중인 기기 로그인을 남기지 않는다.
        .onDisappear { deviceLogin.cancel() }
    }

    private var cliHint: some View {
        Text("터미널에서 쓰는 \(provider.cliName) 기본 로그인은 자동으로 찾습니다.")
            .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func option(_ method: UsageAccountAddMethod) -> some View {
        switch method {
        case .browserLogin, .claudeCodeLogin: EmptyView()
        case .browserImport:
            row("브라우저에서 가져오기", nil) { Button("가져오기") { handOff(method) } }
        case .inAppLogin:
            row("앱에서 로그인", nil) { Button("로그인") { handOff(method) } }
        case .sessionKey:
            row("세션 키 직접 입력", nil) { Button("입력") { handOff(method) } }
        case .deviceLogin:
            row("새 \(provider.cliName) 계정 로그인", "지금 쓰는 \(provider.cliName) 로그인은 그대로 둡니다") {
                Button("로그인") {
                    deviceLogin.start { [controller, provider] folder in
                        controller.addDirectory(folder, service: provider.service)
                    }
                }
                .disabled(deviceLogin.isRunning)
            }
        case .folder:
            row(
                "다른 \(provider.cliName) 로그인 연결",
                "다른 계정으로 로그인할 때 \(provider.configDirectoryVariable)에 지정한 설정 폴더를 선택하세요."
            ) {
                Button("폴더 선택") { chooseFolder() }
            }
        }
    }

    private func handOff(_ method: UsageAccountAddMethod) {
        onDone()
        onAdd(method)
    }

    @ViewBuilder
    private var deviceLoginStatus: some View {
        switch deviceLogin.phase {
        case .idle: EmptyView()
        case .starting: ProgressView().controlSize(.small)
        case .waiting(let url, let code):
            VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                Text("로그인 페이지에 아래 코드를 입력하세요.").font(AppDesign.Typography.caption)
                HStack {
                    Text(code).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                    Link("로그인 페이지 열기", destination: url)
                }
            }
        case .succeeded: Label("추가했습니다", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message): Text(message).font(AppDesign.Typography.caption).foregroundStyle(.red)
        }
    }

    private func row<Trailing: View>(_ title: String, _ detail: String?, @ViewBuilder trailing: () -> Trailing)
        -> some View
    {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                Text(title).font(AppDesign.Typography.subheadline.weight(.semibold))
                if let detail {
                    Text(detail).font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            trailing().controlSize(.small)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.realHomeDirectory
        panel.prompt = "추가"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        controller.addDirectory(url, service: provider.service)
        onDone()
    }
}
