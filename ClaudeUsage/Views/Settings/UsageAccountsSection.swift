import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
    @State private var deletingWebLogin: ClaudeWebLoginOption?
    @State private var deletingManagedLogin: UsageAccountsController.ManagedLoginDeletion?
    @State private var managedLoginDeleteError: String?
    @State private var renaming: UsageAccount?
    @State private var newName = ""
    @State private var switching: SwitchRequest?
    @State private var isSwitching = false
    @State private var switchResult: String?
    @State private var accountDrag: AccountOrderDrag?

    struct SwitchRequest: Identifiable {
        let account: UsageAccount
        let plan: UsageAccountSwitchPlan
        var id: String { account.id }
    }

    private var accounts: [UsageAccount] { controller.displayAccounts(for: service) }
    private var isMultiAccountEnabled: Bool { controller.isMultiAccountEnabled(service) }
    private var accountDragType: UTType { AccountOrderDrag.type(for: service) }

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
                Button("계정 추가") { isAdding = true }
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
            let labels = controller.tableLabels(for: accounts, includeAliases: false)
            let lastID = accounts.last?.id
            ForEach(accounts) { account in
                row(account, scope: labels[account.id]?.scopeName, webLogins: webLogins)
                if account.id != lastID { Divider() }
            }

        }
        .sheet(isPresented: $isAdding) {
            if let provider = controller.provider(for: service) {
                AddUsageAccountSheet(controller: controller, provider: provider, onAdd: onAdd) { isAdding = false }
            }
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
            "로그인 폴더 옮기기",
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

    private func row(_ account: UsageAccount, scope: String?, webLogins: [ClaudeAccount]) -> some View {
        let hidden = controller.isHidden(account)
        let isRuntime = controller.isMenuBarSelected(account)
        let label = SettingsAccountRowLabel(
            account: account, alias: controller.alias(for: account), scope: scope,
            plan: controller.states[account.id]?.usage?.planLabel ?? claudePlan(for: account))
        let name = label.title
        let status = statusText(account, hidden: hidden, isRuntime: isRuntime)
        let logins = ClaudeWebLoginOption.originals(for: account, logins: webLogins)
        return HStack(alignment: .top, spacing: AppDesign.Space.row) {
            if accounts.count > 1 {
                Image(systemName: "line.3.horizontal")
                    .font(AppDesign.Typography.metadata)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .onDrag { beginAccountDrag(account) }
                    .help("드래그하여 계정 순서 변경")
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
            }
            VStack(alignment: .leading, spacing: AppDesign.Space.tight) {
                Text(name)
                    .font(AppDesign.Typography.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .help(name)
                if let detail = label.detail {
                    Text(detail).font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                        .lineLimit(2).textSelection(.enabled)
                }
                HStack(spacing: AppDesign.Space.row) {
                    if isRuntime && menuBarVisible {
                        Label("메뉴바에 표시 중", systemImage: "menubar.rectangle")
                            .font(AppDesign.Typography.caption).foregroundStyle(AppDesign.Text.secondary)
                    }
                    if !status.isEmpty {
                        Text(status)
                            .font(AppDesign.Typography.caption)
                            .foregroundStyle(AppDesign.Text.secondary)
                            .help(
                                controller.states[account.id]?.issue == .executableNotFound
                                    ? ClaudeCodeCredentialIssue.executableNotFoundExplanation : status)
                    }
                }
                if let notice = controller.recoveryNotice(for: account) {
                    Text(notice).font(AppDesign.Typography.metadata).foregroundStyle(AppDesign.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let reconnect = controller.reconnectTarget, reconnect.id == account.id,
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
            Menu {
                menuItems(account, hidden: hidden, isRuntime: isRuntime, logins: logins, webLogins: webLogins)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("\(name) 계정 관리")
        }
        .opacity(hidden && isMultiAccountEnabled ? 0.5 : 1)
        .padding(.vertical, AppDesign.Space.tight)
        .modifier(
            AccountOrderDropTarget(
                enabled: accounts.count > 1, type: accountDragType, targetID: account.id, drag: $accountDrag,
                canMove: { sourceID, after in
                    controller.canMoveAccount(id: sourceID, in: service, relativeTo: account.id, after: after)
                },
                onMove: { sourceID, after in
                    _ = controller.moveAccount(id: sourceID, in: service, relativeTo: account.id, after: after)
                }))
    }

    private func beginAccountDrag(_ account: UsageAccount) -> NSItemProvider {
        let drag = AccountOrderDrag(accountID: account.id)
        accountDrag = drag
        return drag.itemProvider(for: service)
    }

    @ViewBuilder
    private func menuItems(
        _ account: UsageAccount, hidden: Bool, isRuntime: Bool, logins: [ClaudeWebLoginOption],
        webLogins: [ClaudeAccount]
    ) -> some View {
        Button("이름 바꾸기") {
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
        let sources = Set(account.sources.filter { $0.role == .web }.map(\.reference))
        let recoverable = ClaudeWebLoginOption.options(for: webLogins.filter { sources.contains($0.id) })
        if recoverable.count == 1, let login = recoverable.first {
            Button("웹 로그인 다시 연결") { reconnectFailed = !controller.reconnectClaudeWebLogin(reference: login.id) }
        } else if !recoverable.isEmpty {
            Menu("웹 로그인 다시 연결") {
                ForEach(recoverable) { login in
                    Button(login.label) { reconnectFailed = !controller.reconnectClaudeWebLogin(reference: login.id) }
                }
            }
        }
        if controller.states[account.id]?.issue == .needsPermission {
            Button("조회 권한 허용") { controller.grantPermission(for: account) }
        }
        if account.isDefaultLogin, service == .claude, let onReconnectDefaultClaude {
            Button("Claude Code 다시 연결", action: onReconnectDefaultClaude)
        } else if recoverable.isEmpty, account.sources.contains(where: { $0.role != .web }) {
            Button("CLI 로그인 다시 연결") { controller.requestReconnect(service: service, accountID: account.id) }
        }
        if controller.isUserAdded(account) {
            Divider()
            Button("추가한 폴더 연결 해제") { controller.removeDirectory(account) }
        }
        if !controller.managedFolders(of: account).isEmpty {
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
        if issue == .needsPermission { return "조회 권한 필요" }
        guard isMultiAccountEnabled else { return "" }
        if hidden { return "숨김" }
        if isRuntime { return "" }
        let state = controller.states[account.id] ?? UsageAccountState()
        switch state.status(isArchived: controller.isArchived(account)) {
        case .checking: return "확인 중"
        case .current: return state.fetchedAt.map { TimeFormatter.elapsed(since: $0) } ?? ""
        case .stale: return UsageStatusLabel.previousValue
        case .failed: return "확인 실패"
        case .loginExpired: return "로그인 만료"
        case .needsPermission: return "허용 필요"
        case .executableNotFound: return "Claude Code 없음"
        case .archived: return "보관"
        }
    }
}

struct AccountOrderDrag {
    let accountID: String
    private let token = Data(UUID().uuidString.utf8)

    static func type(for service: PopoverService) -> UTType {
        UTType(exportedAs: "com.seongmin.claudeusage.account-order.\(service.rawValue)", conformingTo: .data)
    }

    static func insertsAfter(y: CGFloat, rowHeight: CGFloat) -> Bool {
        y >= rowHeight / 2
    }

    func itemProvider(for service: PopoverService) -> NSItemProvider {
        let provider = NSItemProvider()
        let token = self.token
        provider.registerDataRepresentation(
            forTypeIdentifier: Self.type(for: service).identifier, visibility: .ownProcess
        ) {
            completion in
            completion(token, nil)
            return nil
        }
        return provider
    }

    func sourceID(for droppedToken: Data?) -> String? {
        droppedToken == token ? accountID : nil
    }
}

private struct AccountOrderDropTarget: ViewModifier {
    let enabled: Bool
    let type: UTType
    let targetID: String
    @Binding var drag: AccountOrderDrag?
    let canMove: (String, Bool) -> Bool
    let onMove: (String, Bool) -> Void
    @State private var height: CGFloat = 0
    @State private var insertsAfter: Bool?

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .contentShape(Rectangle())
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
                .overlay(alignment: insertsAfter == true ? .bottom : .top) {
                    if insertsAfter != nil {
                        Rectangle().fill(Color.accentColor)
                            .frame(height: 2)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onDrop(
                    of: [type],
                    delegate: AccountOrderDropDelegate(
                        type: type, targetID: targetID, height: height, drag: $drag,
                        insertsAfter: $insertsAfter, canMove: canMove, onMove: onMove)
                )
                // Native cancellation may resume hover without calling the drop delegate.
                .onContinuousHover { phase in
                    if case .active = phase, insertsAfter != nil, NSEvent.pressedMouseButtons == 0 {
                        insertsAfter = nil
                    }
                }
        } else {
            content
        }
    }
}

struct AccountOrderDropDelegate: DropDelegate {
    let type: UTType
    let targetID: String
    let height: CGFloat
    @Binding var drag: AccountOrderDrag?
    @Binding var insertsAfter: Bool?
    let canMove: (String, Bool) -> Bool
    let onMove: (String, Bool) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        height > 0 && drag != nil && drag?.accountID != targetID && info.hasItemsConforming(to: [type])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let after = AccountOrderDrag.insertsAfter(y: info.location.y, rowHeight: height)
        guard let sourceID = drag?.accountID, canMove(sourceID, after) else {
            insertsAfter = nil
            return DropProposal(operation: .forbidden)
        }
        insertsAfter = after
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { clearInsertion() }

    func performDrop(info: DropInfo) -> Bool {
        acceptDrop(provider: info.itemProviders(for: [type]).first, y: info.location.y) != nil
    }

    func clearInsertion() { insertsAfter = nil }

    func acceptDrop(provider: NSItemProvider?, y: CGFloat) -> Task<Void, Never>? {
        insertsAfter = nil
        guard height > 0, let source = drag, source.accountID != targetID, let provider,
            provider.hasItemConformingToTypeIdentifier(type.identifier)
        else {
            return nil
        }
        let after = AccountOrderDrag.insertsAfter(y: y, rowHeight: height)
        guard canMove(source.accountID, after) else { return nil }
        drag = nil
        let (tokens, continuation) = AsyncStream<Data?>.makeStream()
        _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { token, _ in
            continuation.yield(token)
            continuation.finish()
        }
        return Task { @MainActor in
            var iterator = tokens.makeAsyncIterator()
            guard let token = await iterator.next(), let sourceID = source.sourceID(for: token) else { return }
            onMove(sourceID, after)
        }
    }
}

nonisolated struct SettingsAccountRowLabel: Equatable {
    let title: String
    let detail: String?

    init(account: UsageAccount, alias: String, scope: String?, plan: String?) {
        let email = account.identity.email
        let organization =
            account.identity.organizationID != nil
            ? scope : UsageAccountTableLabel.organizationDisplayName(for: account.identity, service: account.service)
        title =
            [alias, organization, email, scope].compactMap { $0 }.first { !$0.isEmpty }
            ?? "이름 없는 계정"
        var seen: Set<String> = [title.lowercased()]
        let parts = [organization, plan, email].compactMap { $0 }.filter {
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
    @State private var organizationLogin: ClaudeWebLoginOption?
    @State private var browser: ClaudeBrowserFamily?
    @State private var noSupportedBrowser = false
    @State private var advanced = false

    var body: some View {
        if let organizationLogin, let claude = provider as? ClaudeUsageAccountProvider {
            ClaudeTrackedOrganizationsSheet(
                controller: controller, provider: claude, reference: organizationLogin.id,
                loginLabel: organizationLogin.label, onCancel: { self.organizationLogin = nil }, onDone: onDone)
        } else {
            addMethods
        }
    }

    private var addMethods: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Text("\(provider.service.displayName) 계정 추가").font(AppDesign.Typography.headline)
            if provider.service == .claude {
                if let browser {
                    Text("\(browser.displayName)에서 연결할 Claude 계정으로 로그인한 뒤 확인하세요.")
                    Button("연결할 계정 확인") { handOff(.browserLogin(browser)) }
                        .buttonStyle(.borderedProminent)
                    Button("다른 방법 선택") { self.browser = nil }
                } else {
                    if let claude = provider as? ClaudeUsageAccountProvider {
                        let existing = ClaudeWebLoginOption.options(for: claude.storedWebLogins)
                        if existing.count == 1, let login = existing.first {
                            Button("기존 로그인") { organizationLogin = login }
                        } else if !existing.isEmpty {
                            Menu("기존 로그인") {
                                ForEach(existing) { login in
                                    Button(login.label) { organizationLogin = login }
                                }
                            }
                        }
                    }
                    Button("브라우저에서 Claude 로그인") {
                        guard
                            let family = ClaudeBrowserLoginDetector.orderedFamilies(
                                defaultFamily: ClaudeBrowserLoginDetector.defaultBrowserFamily(),
                                isInstalled: ClaudeBrowserLoginDetector.isInstalled
                            ).first(where: { $0 != .claudeApp })
                        else { noSupportedBrowser = true; advanced = true; return }
                        browser = family
                        ClaudeBrowserLoginDetector.openLoginPage(in: family)
                    }.buttonStyle(.borderedProminent)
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
        case .browserLogin: EmptyView()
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
