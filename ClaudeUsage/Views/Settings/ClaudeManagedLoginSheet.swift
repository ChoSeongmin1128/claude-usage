import SwiftUI

struct OptionalClaudeManagedLoginPresenter: ViewModifier {
    let controller: UsageAccountsController?

    func body(content: Content) -> some View {
        if let controller {
            content.modifier(ClaudeManagedLoginPresenter(controller: controller))
        } else {
            content
        }
    }
}

private struct ClaudeManagedLoginPresenter: ViewModifier {
    @ObservedObject var controller: UsageAccountsController

    func body(content: Content) -> some View {
        content.sheet(
            isPresented: Binding(
                get: { controller.managedClaudeLoginStep != nil },
                set: { if !$0 { controller.cancelManagedClaudeLogin() } })
        ) {
            ClaudeManagedLoginSheet(controller: controller)
        }
    }
}

private struct ClaudeManagedLoginSheet: View {
    @ObservedObject var controller: UsageAccountsController

    var body: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            Text(controller.managedClaudeReconnectIdentity == nil ? "Claude 계정 추가" : "Claude에 다시 로그인")
                .font(AppDesign.Typography.headline)
            switch controller.managedClaudeLoginStep {
            case .intro:
                if let expected = controller.managedClaudeReconnectIdentity { identity(expected) }
                Text(
                    controller.managedClaudeLoginBusy
                        ? "이전 연결을 마치는 중입니다."
                        : "브라우저에서 Claude에 로그인한 뒤 이 화면으로 돌아오세요.")
            case .waiting:
                HStack(spacing: AppDesign.Space.row) {
                    ProgressView().controlSize(.small)
                    Text("브라우저에서 로그인을 완료하면 이메일과 조직을 확인할 수 있습니다.")
                }
            case .verifying:
                ProgressView("연결을 확인하고 있습니다.").controlSize(.small)
            case .confirm(let owner):
                Text("연결할 이메일과 조직이 맞는지 확인하세요.")
                identity(owner)
            case .failed(let message, let offerInstallation):
                Text(message)
                if offerInstallation, let url = URL(string: "https://code.claude.com/docs/en/setup#install-claude-code")
                {
                    Link("Claude Code 설치 안내", destination: url)
                }
            case nil:
                EmptyView()
            }

            if let message = controller.preferenceSaveError, case .confirm = controller.managedClaudeLoginStep {
                Text(message).font(AppDesign.Typography.caption).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("취소", action: controller.cancelManagedClaudeLogin)
                    .keyboardShortcut(.cancelAction)
                primaryAction
            }
        }
        .padding(AppDesign.Space.window)
        .frame(width: 380)
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch controller.managedClaudeLoginStep {
        case .intro:
            Button("브라우저에서 로그인", action: controller.launchManagedClaudeLogin)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(controller.managedClaudeLoginBusy)
        case .failed:
            Button("다시 시도", action: controller.launchManagedClaudeLogin)
                .buttonStyle(.borderedProminent)
        case .confirm:
            Button(
                controller.managedClaudeReconnectIdentity == nil ? "이 조직 연결" : "이 조직 다시 연결",
                action: controller.confirmManagedClaudeLogin
            )
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        case .waiting, .verifying, nil:
            EmptyView()
        }
    }

    private func identity(_ owner: UsageAccountIdentity) -> some View {
        Grid(alignment: .leading, horizontalSpacing: AppDesign.Space.row, verticalSpacing: AppDesign.Space.tight) {
            GridRow {
                Text("이메일").foregroundStyle(.secondary)
                Text(owner.email ?? "").textSelection(.enabled)
            }
            GridRow {
                Text("조직").foregroundStyle(.secondary)
                Text(owner.organizationName ?? "").textSelection(.enabled)
            }
        }
    }
}
