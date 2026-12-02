import Foundation

struct CompactPopoverHeaderContext: Equatable {
    enum Status: Equatable {
        case refreshing
        case authenticationRequired
        case reconnectRequired
        case executableNotFound
        case refreshFailed

        var label: String {
            switch self {
            case .refreshing:
                return "갱신 중"
            case .authenticationRequired:
                return "로그인 필요"
            case .reconnectRequired:
                return "다시 연결 필요"
            case .executableNotFound:
                return "Claude Code 없음"
            case .refreshFailed:
                return "갱신 실패"
            }
        }
    }

    let accountLabel: String?
    let status: Status?
    var showsPreviousValue = false
    var lastSuccessLabel: String? = nil
    var failureHelpText: String? = nil

    var helpText: String {
        [labels.joined(separator: " · "), failureHelpText].compactMap { $0 }.joined(separator: "\n")
    }

    var labels: [String] {
        [accountLabel, showsPreviousValue ? UsageStatusLabel.previousValue : nil, status?.label, lastSuccessLabel]
            .compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
    }
}

enum CompactPopoverHeaderPresentationPolicy {
    /// Compact 모드는 사용량 스캔이 주목적이다. 정상 상태의 provenance와
    /// freshness는 숨기고, 계정 혼동을 막는 실제 식별자와 행동 가능한 상태만
    /// 상단 한 줄에 노출한다.
    static func resolve(
        showsAccount: Bool, accountLabel: String?, isLoading: Bool, isAuthenticationRequired: Bool,
        hasRefreshError: Bool, showsPreviousValue: Bool = false,
        claudeCodeCredentialIssue: ClaudeCodeCredentialIssue? = nil
    ) -> CompactPopoverHeaderContext? {
        let accountLabel = showsAccount ? accountLabel : nil
        let status: CompactPopoverHeaderContext.Status?
        if isAuthenticationRequired {
            switch claudeCodeCredentialIssue {
            case .reconnectRequired: status = .reconnectRequired
            case .executableNotFound: status = .executableNotFound
            case .reauthenticationRequired, nil: status = .authenticationRequired
            }
        } else if isLoading {
            status = .refreshing
        } else if hasRefreshError {
            status = claudeCodeCredentialIssue == .executableNotFound ? .executableNotFound : .refreshFailed
        } else {
            status = nil
        }

        guard accountLabel != nil || status != nil || showsPreviousValue else { return nil }
        return CompactPopoverHeaderContext(
            accountLabel: accountLabel, status: status, showsPreviousValue: showsPreviousValue,
            failureHelpText: status == .executableNotFound
                ? ClaudeCodeCredentialIssue.executableNotFoundExplanation : nil)
    }

}
