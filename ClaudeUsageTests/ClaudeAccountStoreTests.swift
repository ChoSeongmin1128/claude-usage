import XCTest
@testable import ClaudeUsage

final class ClaudeAccountStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var vault: FakeClaudeSessionKeyVault!
    private var legacySandboxStore: FakeClaudeLegacySandboxCredentialStore!
    private var defaultBackups: [String: Any?] = [:]
    private let defaultKeys = [
        ClaudeAccountStore.accountsDefaultsKey,
        ClaudeAccountStore.activeAccountDefaultsKey,
        ClaudeAccountStore.migrationVersionDefaultsKey,
        ClaudeAccountStore.legacySessionKeyDefaultsKey,
        ClaudeAccountStore.legacyPreferredOrganizationDefaultsKey,
    ]

    override func setUp() {
        super.setUp()
        defaults = .standard
        defaultBackups = Dictionary(uniqueKeysWithValues: defaultKeys.map { ($0, defaults.object(forKey: $0)) })
        defaultKeys.forEach { defaults.removeObject(forKey: $0) }
        vault = FakeClaudeSessionKeyVault()
        legacySandboxStore = FakeClaudeLegacySandboxCredentialStore()
    }

    override func tearDown() {
        for key in defaultKeys {
            if let value = defaultBackups[key] ?? nil {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaultBackups = [:]
        super.tearDown()
    }

    func testVerifiedAdditionRollsBackFailedPreferencesThenRetriesWithoutRewritingAnExistingLogin() throws {
        let suite = "ClaudeVerifiedAddition.\(UUID())"
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(defaults: local, keychainVault: vault, postsNotifications: false)
        let primary = store.upsertWebSessionAccount(sessionKey: "primary", preferredOrganizationID: "existing-org")
        let key = "additional"
        let reference = ClaudeAccountStore.webSessionAccountID(fingerprint: ClaudeAccountStore.fingerprint(for: key))
        let keyName = ClaudeKeychainStore.accountName(for: reference)
        let owner = UsageAccountIdentity(
            accountID: "additional-owner", organizationID: "own-org", email: "b@example.com")
        let browser = ClaudeBrowserSource(family: .chrome, profileName: "Work")
        let origin = ClaudeWebSessionOrigin(
            source: .chromeProfile, sourceDetail: "Work", browserSource: browser, displayName: "Office")
        local.set(Data("unreadable".utf8), forKey: UsageAccountPreferences.key)
        XCTAssertThrowsError(
            try store.addVerifiedWebLogin(sessionKey: key, identity: owner, origin: origin, showTogether: true))
        XCTAssertEqual(store.accounts().map(\.id), [primary.id])
        XCTAssertNil(try vault.loadString(account: keyName))
        local.removeObject(forKey: UsageAccountPreferences.key)
        try store.addVerifiedWebLogin(sessionKey: key, identity: owner, origin: origin, showTogether: true)
        let added = try XCTUnwrap(store.accounts().first { $0.id == reference })
        XCTAssertEqual(store.activeAccount()?.id, primary.id)
        XCTAssertEqual(added.browserSource, browser)
        XCTAssertNil(added.userSelectedPreferredOrganizationID)
        XCTAssertEqual(added.identity.organizationID, "own-org")
        XCTAssertEqual(try vault.loadString(account: keyName), key)
        var preferences = UsageAccountPreferences.load(from: local)
        XCTAssertEqual(preferences.knownIdentities[reference], owner)
        XCTAssertTrue(preferences[.claude].isMultiAccountEnabled)
        preferences[.claude].isMultiAccountEnabled = false
        XCTAssertTrue(preferences.save(to: local).accepted)
        try store.addVerifiedWebLogin(
            sessionKey: key, identity: owner, origin: .init(source: .manualInput), showTogether: true)
        XCTAssertEqual(store.accounts().first { $0.id == reference }, added)
        XCTAssertFalse(UsageAccountPreferences.load(from: local)[.claude].isMultiAccountEnabled)
    }

    func testLegacySessionKeyMigratesToScopedWebAccountOnce() throws {
        let legacySession = "sk-ant-legacy-session"
        let preferredOrganizationID = "org-company"
        try vault.saveString(legacySession, account: ClaudeKeychainStore.defaultAccount)
        defaults.set(preferredOrganizationID, forKey: ClaudeAccountStore.legacyPreferredOrganizationDefaultsKey)

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        let state = store.state()
        XCTAssertEqual(state.accounts.count, 1)
        let account = try XCTUnwrap(state.activeAccount)
        XCTAssertEqual(account.kind, .webSession)
        XCTAssertEqual(account.source, .legacyMigration)
        XCTAssertEqual(account.preferredOrganizationID, preferredOrganizationID)
        XCTAssertEqual(account.identity.fingerprint, ClaudeAccountStore.fingerprint(for: legacySession))
        XCTAssertNil(try vault.loadString(account: ClaudeKeychainStore.defaultAccount))
        XCTAssertEqual(
            try vault.loadString(account: ClaudeKeychainStore.accountName(for: account.id)),
            legacySession
        )
        XCTAssertEqual(
            defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey),
            ClaudeAccountStore.currentMigrationVersion
        )
    }

    func testMigrationFailureKeepsLegacyKeyAndDoesNotEnableMigration() throws {
        let legacySession = "sk-ant-legacy-session"
        try vault.saveString(legacySession, account: ClaudeKeychainStore.defaultAccount)
        vault.accountsThatFailOnSave.insert(ClaudeKeychainStore.accountName(
            for: ClaudeAccountStore.webSessionAccountID(
                fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
            )
        ))

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertTrue(store.accounts().isEmpty)
        XCTAssertEqual(try vault.loadString(account: ClaudeKeychainStore.defaultAccount), legacySession)
        XCTAssertEqual(defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey), 0)
    }

    func testVersionThreeMigrationMovesResidualDefaultsCredentialIntoScopedKeychain() throws {
        let legacySession = "sk-ant-residual-session"
        let accountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
        )
        let existingAccount = ClaudeAccount(
            id: accountID,
            kind: .webSession,
            displayName: "Chrome Nathan",
            identity: ClaudeAccountIdentity(
                organizationName: "Example Org",
                fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
            ),
            source: .chromeProfile
        )
        defaults.set(
            try JSONEncoder().encode([existingAccount]),
            forKey: ClaudeAccountStore.accountsDefaultsKey
        )
        defaults.set(accountID, forKey: ClaudeAccountStore.activeAccountDefaultsKey)
        defaults.set(2, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        defaults.set(legacySession, forKey: ClaudeAccountStore.legacySessionKeyDefaultsKey)

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertNil(defaults.string(forKey: ClaudeAccountStore.legacySessionKeyDefaultsKey))
        XCTAssertEqual(
            try vault.loadString(account: ClaudeKeychainStore.accountName(for: accountID)),
            legacySession
        )
        XCTAssertEqual(store.accounts(), [existingAccount])
        XCTAssertEqual(
            defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey),
            ClaudeAccountStore.currentMigrationVersion
        )
    }

    func testVersionThreeMigrationKeepsResidualDefaultsCredentialWhenScopedSaveFails() {
        let legacySession = "sk-ant-residual-session"
        let accountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
        )
        defaults.set(2, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        defaults.set(legacySession, forKey: ClaudeAccountStore.legacySessionKeyDefaultsKey)
        vault.accountsThatFailOnSave.insert(ClaudeKeychainStore.accountName(for: accountID))

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertEqual(
            defaults.string(forKey: ClaudeAccountStore.legacySessionKeyDefaultsKey),
            legacySession
        )
        XCTAssertTrue(store.accounts().isEmpty)
        XCTAssertEqual(defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey), 2)
    }

    func testVersionThreeMigrationKeepsResidualDefaultsCredentialWhenScopedSaveIsNotPersisted() {
        let legacySession = "sk-ant-residual-session"
        let accountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
        )
        defaults.set(2, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        defaults.set(legacySession, forKey: ClaudeAccountStore.legacySessionKeyDefaultsKey)
        vault.accountsThatDropSave.insert(ClaudeKeychainStore.accountName(for: accountID))

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertEqual(
            defaults.string(forKey: ClaudeAccountStore.legacySessionKeyDefaultsKey),
            legacySession
        )
        XCTAssertTrue(store.accounts().isEmpty)
        XCTAssertEqual(defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey), 2)
    }

    func testVersionFourMigrationDeletesStaleSandboxCredentialWhenScopedWebCredentialExists() throws {
        let currentSession = "sk-ant-current-session"
        let currentAccountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: currentSession)
        )
        let currentAccount = ClaudeAccount(
            id: currentAccountID,
            kind: .webSession,
            displayName: "Chrome Nathan",
            identity: ClaudeAccountIdentity(fingerprint: ClaudeAccountStore.fingerprint(for: currentSession)),
            source: .chromeProfile
        )
        defaults.set(try JSONEncoder().encode([currentAccount]), forKey: ClaudeAccountStore.accountsDefaultsKey)
        defaults.set(currentAccountID, forKey: ClaudeAccountStore.activeAccountDefaultsKey)
        defaults.set(3, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        try vault.saveString(
            currentSession,
            account: ClaudeKeychainStore.accountName(for: currentAccountID)
        )
        legacySandboxStore.value = "sk-ant-obsolete-sandbox-session"

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertNil(legacySandboxStore.value)
        XCTAssertEqual(legacySandboxStore.deleteCount, 1)
        XCTAssertEqual(store.accounts(), [currentAccount])
        XCTAssertEqual(
            defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey),
            ClaudeAccountStore.currentMigrationVersion
        )
    }

    func testVersionFourMigrationSecuresSandboxCredentialWhenNoScopedWebCredentialExists() throws {
        let legacySession = "sk-ant-sandbox-session"
        legacySandboxStore.value = legacySession
        defaults.set(3, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        let account = try XCTUnwrap(store.activeAccount())
        XCTAssertEqual(account.kind, .webSession)
        XCTAssertEqual(account.source, .legacyMigration)
        XCTAssertEqual(
            try vault.loadString(account: ClaudeKeychainStore.accountName(for: account.id)),
            legacySession
        )
        XCTAssertNil(legacySandboxStore.value)
        XCTAssertEqual(
            defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey),
            ClaudeAccountStore.currentMigrationVersion
        )
    }

    func testVersionFourMigrationPreservesSandboxCredentialWhenScopedSaveFails() {
        let legacySession = "sk-ant-sandbox-session"
        let accountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
        )
        legacySandboxStore.value = legacySession
        defaults.set(3, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        vault.accountsThatFailOnSave.insert(ClaudeKeychainStore.accountName(for: accountID))

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertEqual(legacySandboxStore.value, legacySession)
        XCTAssertEqual(legacySandboxStore.deleteCount, 0)
        XCTAssertTrue(store.accounts().isEmpty)
        XCTAssertEqual(defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey), 3)
    }

    func testVersionFourMigrationPreservesSandboxCredentialWhenDeletionFails() throws {
        let legacySession = "sk-ant-sandbox-session"
        let accountID = ClaudeAccountStore.webSessionAccountID(
            fingerprint: ClaudeAccountStore.fingerprint(for: legacySession)
        )
        legacySandboxStore.value = legacySession
        legacySandboxStore.failsOnDelete = true
        defaults.set(3, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertEqual(legacySandboxStore.value, legacySession)
        XCTAssertEqual(
            try vault.loadString(account: ClaudeKeychainStore.accountName(for: accountID)),
            legacySession
        )
        XCTAssertEqual(store.accounts().map(\.id), [accountID])
        XCTAssertEqual(defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey), 3)
    }

    func testLegacySandboxFileStoreDeletesOnlyCredentialAndPreservesFormatAndPermissions() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeLegacySandboxCredentialStoreTests")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let preferencesURL = directory.appendingPathComponent("legacy.plist")
        let originalValues: [String: Any] = [
            "claude-session-key": "sk-ant-file-test",
            "preserved-string": "keep-me",
            "preserved-data": Data([0x01, 0x02, 0x03]),
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: originalValues,
            format: .binary,
            options: 0
        )
        try data.write(to: preferencesURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preferencesURL.path)
        let store = ClaudeLegacySandboxCredentialStore(preferencesURL: preferencesURL)

        XCTAssertEqual(try store.loadLegacySessionKey(), "sk-ant-file-test")
        try store.deleteLegacySessionKey()

        let rewrittenData = try Data(contentsOf: preferencesURL)
        var rewrittenFormat = PropertyListSerialization.PropertyListFormat.xml
        let rewrittenValues = try XCTUnwrap(
            try PropertyListSerialization.propertyList(
                from: rewrittenData,
                options: [],
                format: &rewrittenFormat
            ) as? [String: Any]
        )
        XCTAssertNil(rewrittenValues["claude-session-key"])
        XCTAssertEqual(rewrittenValues["preserved-string"] as? String, "keep-me")
        XCTAssertEqual(rewrittenValues["preserved-data"] as? Data, Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(rewrittenFormat, .binary)
        let attributes = try FileManager.default.attributesOfItem(atPath: preferencesURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? NSNumber, NSNumber(value: 0o600))
    }

    func testClaudeCodeAccountBecomesActiveOnlyWhenNoWebAccountExists() {
        let store = makeStore()

        let cliAccount = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(email: "cli@example.com"),
            validationState: .detected,
            setActiveIfMissing: true
        )

        XCTAssertEqual(store.activeAccount()?.id, cliAccount.id)
        XCTAssertEqual(cliAccount.source, .claudeCodeCLI)

        _ = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-company-session",
            preferredOrganizationID: "org-company",
            setActive: true
        )

        let activeWeb = store.activeAccount()
        XCTAssertEqual(activeWeb?.kind, .webSession)

        _ = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(email: "cli-updated@example.com"),
            validationState: .verified,
            setActiveIfMissing: true
        )

        XCTAssertEqual(store.activeAccount()?.id, activeWeb?.id)
    }

    func testClaudeCodeInventoryKeepsReadableDisplayNameWhenOnlyOpaqueIDRemains() {
        let store = makeStore()
        let initial = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(
                organizationID: "efa005dc-8c5f-4fd2-ab83-af6e4d063690",
                planLabel: "team"
            ),
            validationState: .verified
        )

        let refreshed = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(
                organizationID: "efa005dc-8c5f-4fd2-ab83-af6e4d063690"
            ),
            validationState: .verified
        )

        XCTAssertEqual(initial.displayName, "team")
        XCTAssertEqual(refreshed.displayName, "team")
        XCTAssertEqual(store.activeAccount()?.displayName, "team")
    }

    func testClaudeCodeInventoryDoesNotEraseKnownEmail() {
        let store = makeStore()
        _ = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(email: "cli@example.com", organizationID: "org-a"),
            validationState: .verified
        )

        let refreshed = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(organizationID: "org-a", planLabel: "max"),
            validationState: .verified
        )

        XCTAssertEqual(refreshed.identity.email, "cli@example.com")
        XCTAssertEqual(refreshed.identity.planLabel, "max")
        XCTAssertEqual(refreshed.displayName, "cli@example.com")
    }

    func testOpaqueOrganizationIDIsNotAUserFacingPrimaryLabel() {
        let identity = ClaudeAccountIdentity(
            organizationID: "efa005dc-8c5f-4fd2-ab83-af6e4d063690"
        )

        XCTAssertNil(identity.primaryLabel)
    }

    func testWebSessionSourceAndDetailAreStoredAndPreservedAcrossValidationUpdates() {
        let store = makeStore()

        let account = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-company-session",
            preferredOrganizationID: "org-company",
            displayName: "Chrome Profile 2",
            source: .chromeProfile,
            sourceDetail: "Profile 2",
            lastValidationState: .verified
        )

        XCTAssertEqual(account.source, .chromeProfile)
        XCTAssertEqual(account.sourceDetail, "Profile 2")

        _ = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-company-session",
            identity: ClaudeAccountIdentity(email: "company@example.com"),
            lastValidationState: .verified
        )

        let updated = store.accounts().first(where: { $0.id == account.id })
        XCTAssertEqual(updated?.source, .chromeProfile)
        XCTAssertEqual(updated?.sourceDetail, "Profile 2")
        XCTAssertEqual(updated?.identity.email, "company@example.com")
    }

    func testSavingSameKeyFromAnotherSourceReplacesOldSourceValues() {
        let store = makeStore()
        let account = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-same-session", source: .chromeProfile, sourceDetail: "Claude 앱")
        store.setBrowserSource(.init(family: .claudeApp, profileName: "Default"), for: account.id)

        _ = store.upsertWebSessionAccount(sessionKey: "sk-ant-same-session", source: .manualInput)

        let updated = store.accounts().first(where: { $0.id == account.id })
        XCTAssertEqual(updated?.source, .manualInput)
        XCTAssertNil(updated?.sourceDetail)
        XCTAssertNil(updated?.browserSource)
    }

    func testUnverifiedRotationDoesNotRemoveSameProfileAndOrganization() {
        let store = makeStore()
        let first = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-old-cookie",
            identity: ClaudeAccountIdentity(
                organizationName: "Glorang",
                organizationID: "org-company"
            ),
            displayName: "Chrome Nathan",
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com",
            lastValidationState: .verified
        )

        let result = store.upsertWebSessionAccountWithResult(
            sessionKey: "sk-ant-new-cookie",
            identity: ClaudeAccountIdentity(
                organizationName: "Glorang",
                organizationID: "org-company"
            ),
            displayName: "Chrome Nathan",
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com",
            lastValidationState: .verified
        )

        XCTAssertTrue(result.wasStored)
        XCTAssertEqual(Set(store.accounts().map(\.id)), Set([first.id, result.account.id]))
        XCTAssertEqual(store.activeAccount()?.id, result.account.id)
    }

    func testRotatedChromeSessionKeepsDifferentOrganizationAccount() {
        let store = makeStore()
        let first = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-personal-cookie",
            identity: ClaudeAccountIdentity(organizationID: "org-personal"),
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com"
        )

        let result = store.upsertWebSessionAccountWithResult(
            sessionKey: "sk-ant-company-cookie",
            identity: ClaudeAccountIdentity(organizationID: "org-company"),
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com"
        )

        XCTAssertTrue(result.wasStored)
        XCTAssertEqual(Set(store.accounts().map(\.id)), Set([first.id, result.account.id]))
    }

    func testNewUnverifiedConnectionDoesNotInheritOldOrganizationSelection() {
        let store = makeStore()
        _ = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-old-cookie",
            preferredOrganizationID: "org-company",
            identity: ClaudeAccountIdentity(organizationID: "org-company"),
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com"
        )

        let result = store.upsertWebSessionAccountWithResult(
            sessionKey: "sk-ant-new-cookie",
            preferredOrganizationID: "",
            identity: ClaudeAccountIdentity(organizationID: "org-company"),
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com"
        )

        XCTAssertEqual(store.accounts().count, 2)
        XCTAssertEqual(result.account.preferredOrganizationID, "")
        XCTAssertEqual(result.account.preferredOrganizationWasUserSelected, false)
        XCTAssertNil(result.account.userSelectedPreferredOrganizationID)
    }

    func testVersionTwoMigrationKeepsUnverifiedRotatedConnections() throws {
        let cli = ClaudeAccount(
            id: ClaudeAccountStore.claudeCodeExternalAccountID,
            kind: .claudeCodeExternal,
            displayName: "team",
            source: .claudeCodeCLI,
            lastValidationState: .verified
        )
        let older = ClaudeAccount(
            id: "web-old",
            kind: .webSession,
            displayName: "Chrome Nathan",
            identity: ClaudeAccountIdentity(
                organizationName: "Glorang",
                organizationID: "org-company",
                fingerprint: "old-fingerprint"
            ),
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com",
            createdAt: Date(timeIntervalSinceReferenceDate: 100),
            lastUsedAt: Date(timeIntervalSinceReferenceDate: 300),
            lastValidationState: .verified
        )
        let newer = ClaudeAccount(
            id: "web-new",
            kind: .webSession,
            displayName: "Chrome Nathan",
            identity: ClaudeAccountIdentity(
                organizationName: "Glorang",
                organizationID: "org-company",
                fingerprint: "new-fingerprint"
            ),
            source: .chromeProfile,
            sourceDetail: "Nathan (Profile 2) · nathan@example.com",
            createdAt: Date(timeIntervalSinceReferenceDate: 200),
            lastUsedAt: Date(timeIntervalSinceReferenceDate: 250),
            lastValidationState: .verified
        )
        defaults.set(
            try JSONEncoder().encode([cli, older, newer]),
            forKey: ClaudeAccountStore.accountsDefaultsKey
        )
        defaults.set(cli.id, forKey: ClaudeAccountStore.activeAccountDefaultsKey)
        defaults.set(1, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        try vault.saveString(
            "sk-ant-old-cookie",
            account: ClaudeKeychainStore.accountName(for: older.id)
        )
        try vault.saveString(
            "sk-ant-new-cookie",
            account: ClaudeKeychainStore.accountName(for: newer.id)
        )

        let store = makeStore()
        store.ensureLegacyMigrationIfNeeded()

        XCTAssertEqual(store.accounts().map(\.id), [cli.id, older.id, newer.id])
        XCTAssertEqual(store.activeAccount()?.id, cli.id)
        XCTAssertEqual(
            store.accounts().first(where: { $0.id == newer.id })?.lastUsedAt,
            newer.lastUsedAt
        )
        XCTAssertEqual(
            try vault.loadString(account: ClaudeKeychainStore.accountName(for: older.id)), "sk-ant-old-cookie")
        XCTAssertEqual(
            try vault.loadString(account: ClaudeKeychainStore.accountName(for: newer.id)),
            "sk-ant-new-cookie"
        )
        XCTAssertEqual(
            defaults.integer(forKey: ClaudeAccountStore.migrationVersionDefaultsKey),
            ClaudeAccountStore.currentMigrationVersion
        )
    }

    func testPreferredOrganizationUpdatesOnlyTargetAccount() {
        let store = makeStore()
        let first = store.upsertWebSessionAccount(sessionKey: "sk-ant-first", preferredOrganizationID: "org-a")
        let second = store.upsertWebSessionAccount(sessionKey: "sk-ant-second", preferredOrganizationID: "org-b")

        store.updatePreferredOrganizationID("org-updated", for: first.id)

        let accounts = Dictionary(uniqueKeysWithValues: store.accounts().map { ($0.id, $0) })
        XCTAssertEqual(accounts[first.id]?.preferredOrganizationID, "org-updated")
        XCTAssertEqual(accounts[first.id]?.preferredOrganizationWasUserSelected, true)
        XCTAssertEqual(accounts[first.id]?.userSelectedPreferredOrganizationID, "org-updated")
        XCTAssertEqual(accounts[second.id]?.preferredOrganizationID, "org-b")
    }

    func testEmptyOrganizationPreferenceUsesAutomaticSelectionMode() {
        let store = makeStore()

        let account = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-automatic",
            preferredOrganizationID: ""
        )

        XCTAssertEqual(account.preferredOrganizationID, "")
        XCTAssertEqual(account.preferredOrganizationWasUserSelected, false)
        XCTAssertNil(account.userSelectedPreferredOrganizationID)
    }

    func testLegacyStoredPreferenceWithoutSelectionMarkerIsTreatedAsAutomatic() throws {
        let legacy = ClaudeAccount(
            id: "legacy-web",
            kind: .webSession,
            displayName: "Chrome",
            identity: ClaudeAccountIdentity(
                organizationName: "personal@example.com's Organization",
                organizationID: "org-personal"
            ),
            source: .chromeProfile,
            preferredOrganizationID: "org-personal"
        )
        let encoded = try JSONEncoder().encode([legacy])
        var array = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [[String: Any]]
        )
        array[0].removeValue(forKey: "preferredOrganizationWasUserSelected")
        defaults.set(
            try JSONSerialization.data(withJSONObject: array),
            forKey: ClaudeAccountStore.accountsDefaultsKey
        )
        defaults.set(legacy.id, forKey: ClaudeAccountStore.activeAccountDefaultsKey)
        defaults.set(
            ClaudeAccountStore.currentMigrationVersion,
            forKey: ClaudeAccountStore.migrationVersionDefaultsKey
        )

        let decoded = try XCTUnwrap(makeStore().activeAccount())

        XCTAssertEqual(decoded.preferredOrganizationID, "org-personal")
        XCTAssertNil(decoded.preferredOrganizationWasUserSelected)
        XCTAssertNil(decoded.userSelectedPreferredOrganizationID)
    }

    func testReplaceIdentityClearsStaleClaudeCodeAccountMetadata() {
        let store = makeStore()
        let account = store.upsertClaudeCodeExternalAccount(
            identity: ClaudeAccountIdentity(
                email: "old@example.com",
                organizationName: "Old Org",
                organizationID: "old-org",
                planLabel: "Old Plan"
            ),
            validationState: .verified,
            setActiveIfMissing: true
        )

        store.replaceIdentity(ClaudeAccountIdentity(), for: account.id)
        store.updateValidationState(.detected, for: account.id)

        let updated = store.accounts().first(where: { $0.id == account.id })
        XCTAssertNil(updated?.identity.email)
        XCTAssertNil(updated?.identity.organizationName)
        XCTAssertNil(updated?.identity.organizationID)
        XCTAssertNil(updated?.identity.planLabel)
        XCTAssertEqual(updated?.lastValidationState, .detected)
    }

    func testUpdatingPreferredOrganizationPostsAccountsDidChangeNotification() {
        // ClaudeAccountStore 가 단일 진실의 출처임을 보장하려면, store 변경이
        // .claudeAccountsDidChange 알림으로 외부에 전파되어야 한다.
        // ClaudeAPIService 의 in-memory 캐시 자동 무효화는 이 알림에 의존한다.
        let store = ClaudeAccountStore(defaults: defaults, keychainVault: vault, postsNotifications: true)
        let account = store.upsertWebSessionAccount(sessionKey: "sk-ant-x", preferredOrganizationID: "org-a")

        let observed = expectation(description: ".claudeAccountsDidChange posted")
        let token = NotificationCenter.default.addObserver(
            forName: .claudeAccountsDidChange,
            object: nil,
            queue: nil
        ) { _ in observed.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }

        store.updatePreferredOrganizationID("org-b", for: account.id)

        wait(for: [observed], timeout: 1.0)
    }

    func testUpdatingPreferredOrganizationToSameValueDoesNotPostNotification() {
        // 멱등 호출(같은 값 재저장)에서는 알림이 발행되지 않아야 한다.
        // 이는 ClaudeAPIService 가 불필요하게 캐시를 비우고 fetch 를 재트리거하는
        // 폭주를 방지한다.
        let store = ClaudeAccountStore(defaults: defaults, keychainVault: vault, postsNotifications: true)
        let account = store.upsertWebSessionAccount(sessionKey: "sk-ant-x", preferredOrganizationID: "org-a")

        let unwanted = expectation(description: "no notification")
        unwanted.isInverted = true
        let token = NotificationCenter.default.addObserver(
            forName: .claudeAccountsDidChange,
            object: nil,
            queue: nil
        ) { _ in unwanted.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }

        store.updatePreferredOrganizationID("org-a", for: account.id)

        wait(for: [unwanted], timeout: 0.3)
    }

    func testActiveAccountSwitchPostsAccountBoundaryWithoutSessionCredentialNotification() {
        let store = ClaudeAccountStore(defaults: defaults, keychainVault: vault, postsNotifications: true)
        _ = store.upsertWebSessionAccount(sessionKey: "sk-ant-first", setActive: true)
        let second = store.upsertWebSessionAccount(sessionKey: "sk-ant-second", setActive: false)

        let accountBoundary = expectation(description: "active account boundary")
        let unwantedSession = expectation(description: "no session credential notification")
        unwantedSession.isInverted = true
        let accountToken = NotificationCenter.default.addObserver(
            forName: .claudeAccountDidChange,
            object: nil,
            queue: nil
        ) { _ in accountBoundary.fulfill() }
        let sessionToken = NotificationCenter.default.addObserver(
            forName: .claudeSessionKeyDidChange,
            object: nil,
            queue: nil
        ) { _ in unwantedSession.fulfill() }
        defer {
            NotificationCenter.default.removeObserver(accountToken)
            NotificationCenter.default.removeObserver(sessionToken)
        }

        store.setActiveAccountID(second.id)

        wait(for: [accountBoundary, unwantedSession], timeout: 0.3)
    }

    func testUpsertingExistingWebSessionWithoutPreferredOrganizationKeepsExistingSelection() {
        let store = makeStore()
        let account = store.upsertWebSessionAccount(
            sessionKey: "sk-ant-company-session",
            preferredOrganizationID: "org-company",
            displayName: "Chrome 회사 프로필"
        )

        _ = store.upsertWebSessionAccount(sessionKey: "sk-ant-company-session")

        let updated = store.accounts().first(where: { $0.id == account.id })
        XCTAssertEqual(updated?.preferredOrganizationID, "org-company")
        XCTAssertEqual(updated?.displayName, "Chrome 회사 프로필")
    }

    func testUnreadableStoredAccountSurvivesSaveAndOrphanCleanupLookup() throws {
        let store = makeStore()
        let first = store.upsertWebSessionAccount(sessionKey: "sk-ant-first-session")
        let data = try XCTUnwrap(defaults.data(forKey: ClaudeAccountStore.accountsDefaultsKey))
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [Any])
        raw.append(["id": "future-account", "kind": "futureKind", "extra": ["nested": true]])
        defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: ClaudeAccountStore.accountsDefaultsKey)

        XCTAssertEqual(store.accounts().map(\.id), [first.id])
        _ = store.upsertWebSessionAccount(sessionKey: "sk-ant-second-session")
        store.deleteAccount(id: first.id)

        let saved = try XCTUnwrap(defaults.data(forKey: ClaudeAccountStore.accountsDefaultsKey))
        let savedRaw = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [[String: Any]])
        let future = try XCTUnwrap(savedRaw.first { $0["id"] as? String == "future-account" })
        XCTAssertEqual(future["kind"] as? String, "futureKind")
        XCTAssertEqual((future["extra"] as? [String: Any])?["nested"] as? Bool, true)
        XCTAssertEqual(store.accounts().count, 1)
        XCTAssertTrue(store.storedAccountIDs().contains("future-account"))
        XCTAssertFalse(store.storedAccountIDs().contains(first.id))
    }

    private func makeStore() -> ClaudeAccountStore {
        let store = ClaudeAccountStore(
            defaults: defaults,
            keychainVault: vault,
            legacySandboxCredentialStore: legacySandboxStore,
            postsNotifications: false
        )
        return store
    }
}

private final class FakeClaudeLegacySandboxCredentialStore: ClaudeLegacySandboxCredentialStoring, @unchecked Sendable {
    nonisolated(unsafe) var value: String?
    nonisolated(unsafe) var deleteCount = 0
    nonisolated(unsafe) var failsOnDelete = false

    nonisolated func loadLegacySessionKey() throws -> String? {
        value
    }

    nonisolated func deleteLegacySessionKey() throws {
        deleteCount += 1
        if failsOnDelete {
            throw CocoaError(.fileWriteUnknown)
        }
        value = nil
    }
}

final class ClaudeWebDeletionTests: XCTestCase {
    func testFailedKeychainDeletionPreservesRowSelectionAndOtherLoginForRetry() throws {
        try assertDeleteCanBeRetried { _, vault, key in
            vault.accountsThatFailOnDelete.insert(key)
        } recover: { _, vault, key in
            vault.accountsThatFailOnDelete.remove(key)
        }
    }

    func testFailedInventoryOrActiveSelectionWriteLeavesKeychainUntouchedForRetry() throws {
        for key in [ClaudeAccountStore.accountsDefaultsKey, ClaudeAccountStore.activeAccountDefaultsKey] {
            try assertDeleteCanBeRetried { defaults, _, _ in
                defaults.rejectedKey = key
            } recover: { defaults, _, _ in
                defaults.rejectedKey = nil
            }
        }
    }

    private func assertDeleteCanBeRetried(
        configure: (RejectingClaudeDeletionDefaults, FakeClaudeSessionKeyVault, String) -> Void,
        recover: (RejectingClaudeDeletionDefaults, FakeClaudeSessionKeyVault, String) -> Void
    ) throws {
        let suite = "ClaudeWebDeletion.\(UUID())"
        let defaults = try XCTUnwrap(RejectingClaudeDeletionDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ClaudeAccountStore.currentMigrationVersion, forKey: ClaudeAccountStore.migrationVersionDefaultsKey)
        let vault = FakeClaudeSessionKeyVault()
        let store = ClaudeAccountStore(defaults: defaults, keychainVault: vault, postsNotifications: false)
        let target = store.upsertWebSessionAccount(sessionKey: "target")
        let other = store.upsertWebSessionAccount(sessionKey: "other", setActive: false)
        let key = ClaudeKeychainStore.accountName(for: target.id)
        let otherKey = ClaudeKeychainStore.accountName(for: other.id)
        try vault.saveString("target", account: key)
        try vault.saveString("other", account: otherKey)
        var prefs = UsageAccountPreferences.load(from: defaults)
        prefs.trackedClaudeOrganizations[target.id] = ["target-org": .init(organizationID: "target-org")]
        prefs.trackedClaudeOrganizations[other.id] = ["other-org": .init(organizationID: "other-org")]
        XCTAssertTrue(prefs.commit(to: defaults, intent: .user).accepted)
        configure(defaults, vault, key)

        var cleanup: [String] = []
        XCTAssertFalse(store.deleteAccount(id: target.id) { cleanup.append($0) })
        XCTAssertEqual(Set(store.accounts().map(\.id)), Set([target.id, other.id]))
        XCTAssertEqual(store.activeAccount()?.id, target.id)
        XCTAssertEqual(
            UsageAccountPreferences.load(from: defaults).trackedClaudeOrganizations, prefs.trackedClaudeOrganizations)
        XCTAssertEqual(try vault.loadString(account: key), "target")
        XCTAssertEqual(try vault.loadString(account: otherKey), "other")
        XCTAssertTrue(cleanup.isEmpty)

        recover(defaults, vault, key)
        XCTAssertTrue(store.deleteAccount(id: target.id) { cleanup.append($0) })
        XCTAssertEqual(store.accounts().map(\.id), [other.id])
        XCTAssertEqual(store.activeAccount()?.id, other.id)
        XCTAssertEqual(
            UsageAccountPreferences.load(from: defaults).trackedClaudeOrganizations,
            [other.id: try XCTUnwrap(prefs.trackedClaudeOrganizations[other.id])])
        XCTAssertNil(try vault.loadString(account: key))
        XCTAssertEqual(try vault.loadString(account: otherKey), "other")
        XCTAssertEqual(cleanup, [target.id])
    }
}

private final class RejectingClaudeDeletionDefaults: UserDefaults, @unchecked Sendable {
    nonisolated(unsafe) var rejectedKey: String?

    override func set(_ value: Any?, forKey defaultName: String) {
        guard defaultName != rejectedKey else { return }
        super.set(value, forKey: defaultName)
    }
}

private final class FakeClaudeSessionKeyVault: ClaudeSessionKeyVault, @unchecked Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var values: [String: String] = [:]
    nonisolated(unsafe) var accountsThatFailOnSave = Set<String>()
    nonisolated(unsafe) var accountsThatDropSave = Set<String>()
    nonisolated(unsafe) var accountsThatFailOnDelete = Set<String>()

    nonisolated func saveString(_ value: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if accountsThatFailOnSave.contains(account) {
            throw ClaudeKeychainStoreError.unexpectedStatus(errSecNotAvailable)
        }
        if accountsThatDropSave.contains(account) {
            return
        }
        values[account] = value
    }

    nonisolated func loadString(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    nonisolated func delete(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if accountsThatFailOnDelete.contains(account) {
            throw ClaudeKeychainStoreError.unexpectedStatus(errSecNotAvailable)
        }
        values.removeValue(forKey: account)
    }
}
