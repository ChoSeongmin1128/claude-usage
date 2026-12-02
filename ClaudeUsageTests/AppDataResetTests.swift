import XCTest
@testable import ClaudeUsage

final class AppDataResetTests: XCTestCase {
    private static let bundleIdentifier = "com.example.ClaudeUsage.reset-test"
    private static let directoryName = "ClaudeUsage-reset-test"

    private var library: URL!

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppDataResetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: library)
    }

    func testResetRemovesStoredDataWhilePreservingTheLockDirectory() throws {
        let keychain = KeychainStub(accounts: [
            "claude-session-key.account", KeychainClaudeOAuthCredentialVault.account, "oauth.antigravity.v2.id",
        ])
        let recorder = SystemRecorder()
        let reset = makeReset(keychain: keychain, recorder: recorder)
        try createAll(reset.storageLocations)
        let untouched = [
            "Application Support/ClaudeUsage",
            "Application Support/ClaudeUsageShared",
            "Caches/com.example.ClaudeUsage",
            "Application Support/Claude",
        ].map { library.appendingPathComponent($0, isDirectory: true) }
        try createAll(untouched)

        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)), .completed)

        for location in reset.storageLocations {
            if location == reset.applicationSupportDirectory {
                XCTAssertTrue(FileManager.default.fileExists(atPath: location.path))
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: location.path), [])
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: location.path), location.path)
            }
        }
        for location in untouched {
            XCTAssertTrue(FileManager.default.fileExists(atPath: location.path), location.path)
        }
        XCTAssertEqual(Set(keychain.deleted.map(\.account)), Set(keychain.accounts))
        XCTAssertEqual(Set(keychain.deleted.map(\.service)), [Self.bundleIdentifier])
        XCTAssertEqual(recorder.events, ["login-item", "defaults:\(Self.bundleIdentifier)", "notifications"])
    }

    func testResetKeepsTheClaudeCodeTokenCopyWhenThePlanSaysSo() {
        let keychain = KeychainStub(accounts: [
            "claude-session-key.account", KeychainClaudeOAuthCredentialVault.account,
        ])
        let reset = makeReset(keychain: keychain, recorder: SystemRecorder())

        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: true)), .completed)

        XCTAssertEqual(keychain.deleted.map(\.account), ["claude-session-key.account"])
    }

    func testLaterCheckCanOnlyKeepTheTokenCopy() async {
        let rotated = VaultStub(
            payload: ClaudeOAuthCredentialVaultPayload.encode(
                credentialPayload: #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"only-copy"}}"#,
                ownership: .appManaged)!)
        let withoutCredentialFile = ClaudeCodeCredentialReader(homeDirectory: library, appCredentialVault: rotated)

        let discard = await AppDataResetPlan(keepsClaudeCodeTokenCopy: false).rechecked(reader: withoutCredentialFile)
        let keep = await AppDataResetPlan(keepsClaudeCodeTokenCopy: true).rechecked(reader: withoutCredentialFile)

        XCTAssertTrue(discard.keepsClaudeCodeTokenCopy)
        XCTAssertTrue(keep.keepsClaudeCodeTokenCopy)
        XCTAssertEqual(rotated.loadCount, 1)
    }

    func testEveryLocationBelongsToThisChannel() {
        let reset = makeReset(keychain: KeychainStub(accounts: []), recorder: SystemRecorder())

        for location in reset.storageLocations {
            XCTAssertTrue(location.path.hasPrefix(library.path + "/"), location.path)
            XCTAssertTrue(
                location.lastPathComponent.hasPrefix(Self.bundleIdentifier)
                    || location.lastPathComponent == Self.directoryName,
                location.path)
        }
    }

    func testResetPreservesHeldInodeAndSingleInstanceExclusion() throws {
        let reset = makeReset(keychain: KeychainStub(accounts: []), recorder: SystemRecorder())
        try createAll(reset.storageLocations)
        let owner = AppSingleInstanceGuard()
        let contender = AppSingleInstanceGuard()
        defer { owner.release(); contender.release() }
        XCTAssertEqual(owner.acquire(applicationSupportDirectoryURL: reset.applicationSupportDirectory), .acquired)
        let lockURL = reset.applicationSupportDirectory.appendingPathComponent(AppSingleInstanceGuard.lockFileName)
        let before = try FileManager.default.attributesOfItem(atPath: lockURL.path)[.systemFileNumber] as? NSNumber

        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)), .completed)

        let after = try FileManager.default.attributesOfItem(atPath: lockURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: reset.applicationSupportDirectory.path),
            [AppSingleInstanceGuard.lockFileName])
        XCTAssertEqual(
            contender.acquire(applicationSupportDirectoryURL: reset.applicationSupportDirectory), .alreadyRunning)
        owner.release()
        XCTAssertEqual(contender.acquire(applicationSupportDirectoryURL: reset.applicationSupportDirectory), .acquired)
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: lockURL.path)[.systemFileNumber] as? NSNumber, before)
    }

    func testSymlinkSupportRootIsRejectedBeforeAnyResetSideEffect() throws {
        let keychain = KeychainStub(accounts: ["fixture"])
        let recorder = SystemRecorder()
        let reset = makeReset(keychain: keychain, recorder: recorder)
        let foreign = library.appendingPathComponent("foreign", isDirectory: true)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        let preserved = foreign.appendingPathComponent("data")
        try Data("keep".utf8).write(to: preserved)
        try FileManager.default.createDirectory(
            at: reset.applicationSupportDirectory.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: reset.applicationSupportDirectory, withDestinationURL: foreign)

        XCTAssertEqual(reset.preflight(), .files)
        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)), .blocked(.files))
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), "keep")
        XCTAssertEqual(keychain.deleted, [])
        XCTAssertEqual(recorder.events, [])
    }

    func testDiagnosticsLogDrainsAndCannotRecreateFilesAfterReset() async throws {
        let keychain = KeychainStub(accounts: [])
        let reset = makeReset(keychain: keychain, recorder: SystemRecorder())
        let logDirectory = reset.storageLocations[1]
        let writer = StatusItemDiagnosticsLog.Writer(directory: logDirectory)
        writer.record("before reset\n")
        await writer.sealWrites()
        XCTAssertEqual(try String(contentsOf: writer.fileURL, encoding: .utf8), "before reset\n")

        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)), .completed)
        writer.record("late callback\n")
        await writer.sealWrites()

        XCTAssertFalse(FileManager.default.fileExists(atPath: logDirectory.path))
    }

    func testReadOnlyDirectoryBlocksResetBeforeAnyMutation() throws {
        let keychain = KeychainStub(accounts: ["fixture"])
        let recorder = SystemRecorder()
        let reset = makeReset(keychain: keychain, recorder: recorder)
        try createAll(reset.storageLocations)
        let folder = reset.applicationSupportDirectory.appendingPathComponent("restricted", isDirectory: true)
        try createAll([folder])
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        XCTAssertEqual(reset.preflight(), .files)
        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)), .blocked(.files))
        XCTAssertTrue(manager.fileExists(atPath: folder.appendingPathComponent("item").path))
        XCTAssertTrue(manager.fileExists(atPath: reset.storageLocations[1].path))
        XCTAssertEqual(keychain.deleted, [])
        XCTAssertEqual(recorder.events, [])
    }

    func testKeychainInventoryFailurePreservesTheOtherStores() throws {
        let recorder = SystemRecorder()
        let reset = makeReset(
            keychain: KeychainStub(accounts: ["fixture"]), recorder: recorder,
            accountsError: .keychain)
        try createAll(reset.storageLocations)

        XCTAssertEqual(reset.preflight(), .keychain)
        XCTAssertEqual(reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)), .blocked(.keychain))
        XCTAssertTrue(FileManager.default.fileExists(atPath: reset.storageLocations[1].path))
        XCTAssertEqual(recorder.events, [])
    }

    func testLoginItemFailureStopsBeforeDeletingFilesOrCredentials() throws {
        let keychain = KeychainStub(accounts: ["fixture"])
        let recorder = SystemRecorder()
        let reset = makeReset(keychain: keychain, recorder: recorder, loginItemError: .loginItem)
        try createAll(reset.storageLocations)

        XCTAssertEqual(reset.preflight(), nil)
        XCTAssertEqual(
            reset.perform(AppDataResetPlan(keepsClaudeCodeTokenCopy: false)),
            .incomplete(completed: [], failed: .loginItem))
        XCTAssertEqual(keychain.deleted, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: reset.storageLocations[1].path))
        XCTAssertEqual(recorder.events, ["login-item"])
    }

    func testKeychainDeletionFailureReportsPartialProgressAndCanRetry() throws {
        let keychain = KeychainStub(accounts: ["first", "second"])
        let recorder = SystemRecorder()
        let plan = AppDataResetPlan(keepsClaudeCodeTokenCopy: false)
        let reset = makeReset(keychain: keychain, recorder: recorder, failingAccount: "second")
        try createAll(reset.storageLocations)

        XCTAssertEqual(reset.perform(plan), .incomplete(completed: [.loginItem], failed: .keychain))
        XCTAssertEqual(keychain.deleted.map(\.account), ["first"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: reset.storageLocations[1].path))
        XCTAssertEqual(recorder.events, ["login-item"])

        let retry = makeReset(keychain: keychain, recorder: recorder, loginItemStatus: .notRegistered)
        XCTAssertEqual(retry.perform(plan), .completed)
        XCTAssertEqual(keychain.deleted.map(\.account), ["first", "second"])
        XCTAssertEqual(recorder.events, ["login-item", "defaults:\(Self.bundleIdentifier)", "notifications"])
    }

    func testFileRemovalFailurePreservesSettingsAndCanRetry() throws {
        let keychain = KeychainStub(accounts: ["fixture"])
        let recorder = SystemRecorder()
        let plan = AppDataResetPlan(keepsClaudeCodeTokenCopy: false)
        var reset = makeReset(keychain: keychain, recorder: recorder)
        try createAll(reset.storageLocations)
        let failedLocation = reset.storageLocations[1]
        reset.removeFile = { location in
            guard location != failedLocation else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: location)
        }

        let result = reset.perform(plan)
        XCTAssertEqual(result, .incomplete(completed: [.loginItem, .keychain], failed: .files))
        XCTAssertTrue(try XCTUnwrap(result.failureMessage).contains(AppDataResetTarget.files.rawValue))
        XCTAssertTrue(try XCTUnwrap(result.failureMessage).contains(AppDataResetTarget.keychain.rawValue))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedLocation.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: reset.applicationSupportDirectory.path), [])
        XCTAssertEqual(recorder.events, ["login-item"])

        let retry = makeReset(keychain: keychain, recorder: recorder, loginItemStatus: .notRegistered)
        XCTAssertEqual(retry.perform(plan), .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedLocation.path))
        XCTAssertEqual(recorder.events, ["login-item", "defaults:\(Self.bundleIdentifier)", "notifications"])
    }

    private func makeReset(
        keychain: KeychainStub, recorder: SystemRecorder,
        accountsError: AppDataResetTarget? = nil, failingAccount: String? = nil,
        loginItemStatus: LoginItemStatus = .enabled, loginItemError: AppDataResetTarget? = nil
    ) -> AppDataReset {
        AppDataReset(
            bundleIdentifier: Self.bundleIdentifier,
            directoryName: Self.directoryName,
            libraryDirectory: library,
            keychainAccounts: { service in
                if let accountsError { throw accountsError }
                return service == Self.bundleIdentifier ? keychain.remainingAccounts : []
            },
            deleteKeychainItem: { service, account in
                guard account != failingAccount else { throw AppDataResetTarget.keychain }
                keychain.delete(service: service, account: account)
            },
            loginItemStatus: { loginItemStatus },
            unregisterLoginItem: {
                recorder.record("login-item")
                if let loginItemError { throw loginItemError }
            },
            removeNotifications: { recorder.record("notifications") },
            removeDefaults: { domain in recorder.record("defaults:\(domain)") }
        )
    }

    private func createAll(_ locations: [URL]) throws {
        for location in locations {
            if location.pathExtension == "binarycookies" {
                try FileManager.default.createDirectory(
                    at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: location.path, contents: Data())
            } else {
                try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: location.appendingPathComponent("item").path, contents: Data())
            }
        }
    }
}

private final class VaultStub: ClaudeOAuthCredentialVault, @unchecked Sendable {
    private let lock = NSLock()
    private let payload: String?
    private var loads = 0

    init(payload: String?) {
        self.payload = payload
    }

    var loadCount: Int { lock.withLock { loads } }

    func loadPayload() throws -> String? {
        lock.withLock { loads += 1 }
        return payload
    }

    func savePayload(_ payload: String) throws {}

    func deletePayload() throws {}
}

private final class KeychainStub: @unchecked Sendable {
    struct Item: Equatable {
        let service: String
        let account: String
    }

    let accounts: [String]
    private let lock = NSLock()
    private var deletedItems: [Item] = []

    init(accounts: [String]) {
        self.accounts = accounts
    }

    var deleted: [Item] { lock.withLock { deletedItems } }

    var remainingAccounts: [String] {
        lock.withLock { accounts.filter { account in !deletedItems.contains { $0.account == account } } }
    }

    func delete(service: String, account: String) {
        lock.withLock { deletedItems.append(Item(service: service, account: account)) }
    }
}

private final class SystemRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var events: [String] { lock.withLock { recorded } }

    func record(_ event: String) {
        lock.withLock { recorded.append(event) }
    }
}
