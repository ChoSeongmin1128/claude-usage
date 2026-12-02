import Foundation
import Security
import ServiceManagement
import UserNotifications

nonisolated struct AppDataResetPlan: Equatable, Sendable {
    let keepsClaudeCodeTokenCopy: Bool

    static func prepare(
        reader: ClaudeCodeCredentialReader = ClaudeCodeCredentialReader()
    ) async -> Self {
        Self(keepsClaudeCodeTokenCopy: !(await reader.canDiscardAppVaultCopy()))
    }

    // The token may rotate while the confirmation is open, so the check runs
    // again once refreshes have stopped. A later check only turns discard into keep.
    func rechecked(
        reader: ClaudeCodeCredentialReader = ClaudeCodeCredentialReader()
    ) async -> Self {
        keepsClaudeCodeTokenCopy ? self : await Self.prepare(reader: reader)
    }
}

// The reset runs during deferred termination, after runtime writers have stopped.
enum AppDataResetRequest {
    static var pending: AppDataResetPlan?
}

nonisolated enum AppDataResetTarget: String, Error, Equatable, Sendable {
    case files = "앱 파일"
    case keychain = "키체인 로그인"
    case loginItem = "로그인 시 자동 시작"
    case settings = "앱 설정"
    case shutdown = "앱 작업 종료"

    var preflightMessage: String {
        "\(rawValue) 상태를 확인하지 못했습니다. 초기화는 시작하지 않았습니다."
    }
}

nonisolated enum AppDataResetResult: Equatable, Sendable {
    case completed
    case blocked(AppDataResetTarget)
    // A failed operation may itself have applied some changes (e.g. recursive file removal).
    case incomplete(completed: [AppDataResetTarget], failed: AppDataResetTarget)

    var failureMessage: String? {
        switch self {
        case .completed:
            return nil
        case .blocked(let target):
            return target.preflightMessage
        case .incomplete(let completed, let failed):
            var lines = ["\(failed.rawValue) 초기화에 실패했습니다. 이 항목은 일부만 처리되었을 수 있습니다."]
            if !completed.isEmpty {
                lines.append("완료: " + completed.map(\.rawValue).joined(separator: ", "))
            }
            lines.append("이후 단계는 실행하지 않았습니다.")
            return lines.joined(separator: "\n")
        }
    }
}

// Everything this channel stored under its own bundle identifier and directory
// name. Other products' files and credentials, the other channel, and the
// notification permission kept by the system are never touched.
nonisolated struct AppDataReset: Sendable {
    let bundleIdentifier: String
    let directoryName: String
    let libraryDirectory: URL
    let keychainAccounts: @Sendable (_ service: String) throws -> [String]
    let deleteKeychainItem: @Sendable (_ service: String, _ account: String) throws -> Void
    let loginItemStatus: @Sendable () -> LoginItemStatus
    let unregisterLoginItem: @Sendable () throws -> Void
    let removeNotifications: @Sendable () -> Void
    let removeDefaults: @Sendable (_ domain: String) throws -> Void
    var removeFile: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    var applicationSupportDirectory: URL {
        libraryDirectory.appendingPathComponent("Application Support/\(directoryName)", isDirectory: true)
    }

    private struct Inventory {
        let files: [URL]
        let accounts: [String]
        let hasLoginItem: Bool
    }

    func preflight() -> AppDataResetTarget? {
        switch inventory() {
        case .success: return nil
        case .failure(let target): return target
        }
    }

    private func inventory() -> Result<Inventory, AppDataResetTarget> {
        let files: [URL]
        do {
            files = try resetFiles()
        } catch {
            return .failure(.files)
        }
        let accounts: [String]
        do {
            accounts = try keychainAccounts(bundleIdentifier)
        } catch {
            return .failure(.keychain)
        }
        let loginItem = loginItemStatus()
        guard loginItem != .unknown else { return .failure(.loginItem) }
        return .success(Inventory(files: files, accounts: accounts, hasLoginItem: loginItem.isRegistered))
    }

    private func resetFiles() throws -> [URL] {
        let manager = FileManager.default
        var targets: [URL] = []
        for location in storageLocations {
            let parent = location.deletingLastPathComponent()
            // Never follow redirects from a channel storage parent into another product.
            guard let parentType = try fileType(at: parent) else { continue }
            guard parentType == .typeDirectory else { throw AppDataResetTarget.files }
            guard let type = try fileType(at: location) else { continue }
            if location == applicationSupportDirectory {
                guard type == .typeDirectory else { throw AppDataResetTarget.files }
                targets += try manager.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent != AppSingleInstanceGuard.lockFileName }
            } else {
                targets.append(location)
            }
        }
        for target in targets {
            try checkRemoval(of: target)
        }
        return targets
    }

    private func fileType(at url: URL) throws -> FileAttributeType? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else { throw AppDataResetTarget.files }
            return type
        } catch let error as CocoaError where Self.isMissing(error) {
            return nil
        }
    }

    private func checkRemoval(of url: URL) throws {
        let manager = FileManager.default
        guard let type = try fileType(at: url) else { return }
        guard manager.isDeletableFile(atPath: url.path) else { throw AppDataResetTarget.files }
        if type == .typeDirectory {
            for child in try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try checkRemoval(of: child)
            }
        }
    }

    private static func isMissing(_ error: CocoaError) -> Bool {
        error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    var storageLocations: [URL] {
        let library = libraryDirectory
        return [
            applicationSupportDirectory,
            library.appendingPathComponent("Logs/\(directoryName)", isDirectory: true),
            library.appendingPathComponent("Caches/\(bundleIdentifier)", isDirectory: true),
            library.appendingPathComponent("HTTPStorages/\(bundleIdentifier)", isDirectory: true),
            library.appendingPathComponent("HTTPStorages/\(bundleIdentifier).binarycookies"),
            library.appendingPathComponent("WebKit/\(bundleIdentifier)", isDirectory: true),
            library.appendingPathComponent("Saved Application State/\(bundleIdentifier).savedState", isDirectory: true),
            // 1.x ran in the App Sandbox and kept its data in these two.
            library.appendingPathComponent("Containers/\(bundleIdentifier)", isDirectory: true),
            library.appendingPathComponent("Application Scripts/\(bundleIdentifier)", isDirectory: true),
        ]
    }

    func perform(_ plan: AppDataResetPlan) -> AppDataResetResult {
        let targets: Inventory
        switch inventory() {
        case .success(let value): targets = value
        case .failure(let target): return .blocked(target)
        }
        var completed: [AppDataResetTarget] = []
        var target = AppDataResetTarget.loginItem
        do {
            if targets.hasLoginItem {
                try unregisterLoginItem()
            }
            completed.append(target)

            target = .keychain
            for account in targets.accounts
            where !(plan.keepsClaudeCodeTokenCopy && account == KeychainClaudeOAuthCredentialVault.account) {
                try deleteKeychainItem(bundleIdentifier, account)
            }
            completed.append(target)

            target = .files
            for file in targets.files {
                do {
                    try removeFile(file)
                } catch let error as CocoaError where Self.isMissing(error) {
                    // A recursive removal may report a missing child while leaving the target behind.
                    guard try fileType(at: file) == nil else { throw error }
                }
            }
            completed.append(target)

            target = .settings
            try removeDefaults(bundleIdentifier)
            removeNotifications()
            return .completed
        } catch {
            return .incomplete(completed: completed, failed: target)
        }
    }

    static var production: Self {
        let distribution = AppDistribution.current
        return Self(
            bundleIdentifier: distribution.bundleIdentifier,
            directoryName: distribution.applicationSupportDirectoryName,
            libraryDirectory: FileManager.default.realHomeDirectory
                .appendingPathComponent("Library", isDirectory: true),
            keychainAccounts: keychainAccounts(service:),
            deleteKeychainItem: { service, account in
                let status = SecItemDelete(
                    [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: service,
                        kSecAttrAccount as String: account,
                    ] as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw AppDataResetTarget.keychain
                }
            },
            loginItemStatus: loginItemStatus,
            unregisterLoginItem: {
                do {
                    try SMAppService.mainApp.unregister()
                } catch {
                    // Registration can disappear between inventory and the unregister request.
                    let status = loginItemStatus()
                    guard status == .notRegistered || status == .notFound else { throw error }
                }
                let status = loginItemStatus()
                guard status == .notRegistered || status == .notFound else { throw AppDataResetTarget.loginItem }
            },
            removeNotifications: {
                let center = UNUserNotificationCenter.current()
                center.removeAllPendingNotificationRequests()
                center.removeAllDeliveredNotifications()
            },
            removeDefaults: { domain in
                UserDefaults.standard.removePersistentDomain(forName: domain)
                // The process exits right after the reset.
                guard UserDefaults.standard.synchronize(),
                    UserDefaults.standard.persistentDomain(forName: domain)?.isEmpty != false
                else { throw AppDataResetTarget.settings }
            }
        )
    }

    private static func loginItemStatus() -> LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
    }

    private static func keychainAccounts(service: String) throws -> [String] {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ] as CFDictionary,
            &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw AppDataResetTarget.keychain
        }
        return try items.map { item in
            guard let account = item[kSecAttrAccount as String] as? String else {
                throw AppDataResetTarget.keychain
            }
            return account
        }
    }
}
