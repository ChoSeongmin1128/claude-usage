import Foundation
import XCTest
import os
@testable import ClaudeUsage

@MainActor
final class UsageAccountBindingTests: XCTestCase {
    override func tearDown() {
        BindingURLProtocol.handler = nil
        super.tearDown()
    }

    func testClaudeQuotaOwnerComesFromTheSameTokenProfileRatherThanTheSlotLabel() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-a")
        try Data(
            #"{"oauthAccount":{"accountUuid":"stale-b","organizationUuid":"team","emailAddress":"b@example.com"}}"#.utf8
        )
        .write(to: fixture.claudeSlot.profileFile)
        let requests = BindingRequestCounter()
        let session = session { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-a")
            requests.increment()
            let profile = """
                {"account":{"uuid":"a","email":"a@example.com"},"organization":{"uuid":"team","organization_type":"team","has_extra_usage_enabled":true}}
                """
            return Self.response(request, body: request.url!.path.hasSuffix("profile") ? profile : Self.claudeUsage)
        }
        let result = try await ClaudeUsageAccountProvider.fetchOwnedClaudeCodeUsage(
            slot: fixture.claudeSlot, interactive: false, expectedIdentity: Self.claudeIdentity("a"),
            keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh)
        XCTAssertEqual(result.identity, Self.claudeIdentity("a"))
        XCTAssertEqual(result.usage.fiveHour?.utilization, 42)
        let metadata = try XCTUnwrap(result.profileMetadata)
        XCTAssertEqual(metadata.organizationUUID, result.identity.organizationID)
        XCTAssertTrue(ClaudeNotificationPolicy(metadata: metadata).shouldSuppressLowUrgencyThresholds)
        XCTAssertEqual(requests.count, 2)
    }

    func testClaudeProfileRejectsAnotherUserInTheSameOrganizationBeforeQuota() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-b")
        let requests = BindingRequestCounter()
        let session = session { request in
            requests.increment()
            XCTAssertTrue(request.url!.path.hasSuffix("profile"))
            return Self.response(request, body: Self.claudeProfile("b"))
        }
        do {
            _ = try await ClaudeUsageAccountProvider.fetchOwnedClaudeCodeUsage(
                slot: fixture.claudeSlot, interactive: false, expectedIdentity: Self.claudeIdentity("a"),
                keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh)
            XCTFail("A's row must not receive B's quota")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
        XCTAssertEqual(requests.count, 1)
    }

    func testExpiredManagedClaudeCredentialNeedsAnExplicitRefreshWithoutRunningTheCLI() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-expired", expiresAt: Date().addingTimeInterval(-3_600))
        let requests = BindingRequestCounter()
        let session = session { request in
            requests.increment()
            return Self.response(request, body: Self.claudeUsage)
        }
        do {
            _ = try await ClaudeUsageAccountProvider.fetchOwnedClaudeCodeUsage(
                slot: fixture.claudeSlot, interactive: false, expectedIdentity: Self.claudeIdentity("a"),
                keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh, appManaged: true)
            XCTFail("An expired access credential needs an explicit refresh")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .manualRefreshRequired) }
        XCTAssertEqual(requests.count, 0)
    }

    func testPartialClaudeEmailCannotBeReplacedByAnotherProfilesOwner() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-b")
        let session = session { Self.response($0, body: Self.claudeProfile("b")) }
        do {
            _ = try await ClaudeUsageAccountProvider.fetchOwnedClaudeCodeUsage(
                slot: fixture.claudeSlot, interactive: false, expectedIdentity: .init(email: "a@example.com"),
                keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh)
            XCTFail("A known email remains an owner boundary")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
    }

    func testClaudeSourceReplacementDuringQuotaRejectsTheOldResponse() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-a")
        let session = session { request in
            if request.url!.path.hasSuffix("profile") { return Self.response(request, body: Self.claudeProfile("a")) }
            try fixture.writeClaude(token: "fixture-b")
            return Self.response(request, body: Self.claudeUsage)
        }
        do {
            _ = try await ClaudeUsageAccountProvider.fetchOwnedClaudeCodeUsage(
                slot: fixture.claudeSlot, interactive: false, expectedIdentity: Self.claudeIdentity("a"),
                keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh)
            XCTFail("A changed source invalidates an otherwise valid A response")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
    }

    func testMissingClaudeProfileOwnerDoesNotBorrowTheSlotIdentity() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-a")
        let session = session {
            Self.response($0, body: #"{"account":{"email":"a@example.com"},"organization":{"uuid":"team"}}"#)
        }
        do {
            _ = try await ClaudeUsageAccountProvider.fetchOwnedClaudeCodeUsage(
                slot: fixture.claudeSlot, interactive: false, expectedIdentity: Self.claudeIdentity("a"),
                keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh)
            XCTFail("The credential's canonical owner is unknown")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .unavailable) }
    }

    func testRejectedWebRequestIsOnlyExpiryWhenTheAccountEndpointConfirmsIt() async throws {
        let accountPath = "/api/account"
        let usagePath = "/api/organizations/team/usage"
        for rejectedPath in [accountPath, usagePath] {
            let rejectedRequests = BindingRequestCounter()
            let accountRequests = BindingRequestCounter()
            let client = session { request in
                let path = request.url!.path
                if path == accountPath { accountRequests.increment() }
                if path == rejectedPath {
                    rejectedRequests.increment()
                    if rejectedRequests.count == 1 {
                        return (
                            HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                            Data()
                        )
                    }
                }
                return Self.response(
                    request,
                    body: path == accountPath
                        ? #"{"uuid":"a","memberships":[{"organization":{"uuid":"team"}}]}"# : Self.claudeUsage)
            }
            do {
                _ = try await ClaudeWebUsageFetcher.fetch(
                    sessionKey: "fixture-a", organizationID: "team", session: client)
                XCTFail("The rejected request must not publish a new quota")
            } catch {
                XCTAssertEqual(error as? UsageAccountFetchError, .unavailable)
            }
            XCTAssertEqual(accountRequests.count, 2)
            let recovered = try await ClaudeWebUsageFetcher.fetch(
                sessionKey: "fixture-a", organizationID: "team", session: client)
            XCTAssertEqual(recovered.usage.fiveHour?.utilization, 42)
        }
    }

    func testWebKeychainReadErrorDoesNotReportAnExpiredOrganizationLogin() async throws {
        let suite = "UsageAccountBindingTests.keychain.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let source = UsageAccountSource(role: .web, reference: "fixture-web", organizationID: "team")
        let identity = Self.claudeIdentity("a")
        let account = UsageAccount(id: "fixture-a", service: .claude, identity: identity, sources: [source])
        let provider = ClaudeUsageAccountProvider(
            store: store, keychain: .none,
            loadSessionKey: { _ in
                throw ClaudeKeychainStoreError.unexpectedStatus(-25308)
            })
        do {
            _ = try await provider.fetchUsage(for: account, interactive: false)
            XCTFail("A keychain read error must not publish usage")
        } catch ClaudeKeychainStoreError.unexpectedStatus(let status) {
            XCTAssertEqual(status, -25308)
        } catch {
            XCTFail("Expected the underlying keychain failure, received \(error)")
        }
    }

    func testClaudeBindingIsRecheckedAfterTheProviderReturns() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeClaude(token: "fixture-a")
        let session = session { request in
            Self.response(
                request, body: request.url!.path.hasSuffix("profile") ? Self.claudeProfile("a") : Self.claudeUsage)
        }
        let source = UsageAccountSource(role: .directory, reference: fixture.claudeSlot.configDirectory.path)
        let account = UsageAccount(
            id: UsageAccount.id(service: .claude, identity: Self.claudeIdentity("a"), source: source),
            service: .claude, identity: Self.claudeIdentity("a"), sources: [source])
        let suite = "UsageAccountBindingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = ClaudeUsageAccountProvider(
            store: ClaudeAccountStore(
                defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false),
            keychain: .none, session: session, cliRefresher: Self.noClaudeRefresh)
        let result = try await provider.fetchUsage(for: account, interactive: false)
        try await provider.validateFetchBinding(result.binding)
        try fixture.writeClaude(token: "fixture-b")
        do {
            try await provider.validateFetchBinding(result.binding)
            XCTFail("A provider response cannot outlive its credential source")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
    }

    func testDiscoveryAndOwnedQuotaRecognizeLegacyAndRootScopedCodexWorkspaces() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        let email = "member@example.com"
        let claims = Data(#"{"email":"member@example.com"}"#.utf8).base64EncodedString()
        let oauth = ["access_token": "fixture", "id_token": "header." + claims + ".signature"]
        let profiles: [(String, [String: Any])] = [
            ("personal", oauth.merging(["account_id": "personal"]) { _, new in new }),
            ("company", ["tokens": oauth, "account_id": "company"]),
        ]
        for (workspace, profile) in profiles {
            try JSONSerialization.data(withJSONObject: profile).write(
                to: CodexHomeAccount.authFile(in: fixture.codexHome))
            let identity = try XCTUnwrap(CodexHomeAccount.identity(home: fixture.codexHome))
            XCTAssertEqual(identity, .init(accountID: email, organizationID: workspace, email: email))
            let owner = BindingCodexOwner { _, requested, _ in
                XCTAssertEqual(requested, workspace)
                return Self.codexQuota(email: email, workspace: workspace)
            }
            let result = try await CodexHomeAccount.fetchOwnedUsage(
                home: fixture.codexHome, expectedIdentity: identity, owner: owner)
            XCTAssertEqual(result.identity, identity)
        }
        try Data(#"{"OPENAI_API_KEY":"fixture"}"#.utf8).write(to: CodexHomeAccount.authFile(in: fixture.codexHome))
        XCTAssertNil(CodexHomeAccount.identity(home: fixture.codexHome))
    }

    func testCodexRPCUserMustMatchTheFileEvenWhenTheWorkspaceMatches() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeCodex(email: "a@example.com")
        let owner = BindingCodexOwner { _, workspace, _ in Self.codexQuota(email: "b@example.com", workspace: workspace)
        }
        do {
            _ = try await CodexHomeAccount.fetchOwnedUsage(
                home: fixture.codexHome, expectedIdentity: Self.codexIdentity("a"), owner: owner)
            XCTFail("A workspace ID alone cannot bind the user")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
    }

    func testCodexSourceReplacementDuringRPCRejectsItsOldOwner() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeCodex(email: "a@example.com")
        let owner = BindingCodexOwner { _, workspace, _ in
            try fixture.writeCodex(email: "b@example.com")
            return Self.codexQuota(email: "a@example.com", workspace: workspace)
        }
        do {
            _ = try await CodexHomeAccount.fetchOwnedUsage(
                home: fixture.codexHome, expectedIdentity: Self.codexIdentity("a"), owner: owner)
            XCTFail("The RPC result does not belong to the current source")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
    }

    func testAppServerDisplayPreservesWorkspaceAndModelLimits() throws {
        let usage = try CodexHomeAccount.usageResponse(fromAppServer: [
            "rateLimitsByLimitId": [
                "codex": [
                    "planType": "business", "primary": ["usedPercent": 16],
                    "individualLimit": [
                        "limit": "500", "used": "400", "remainingPercent": 20, "resetsAt": 1_900_000_000,
                    ],
                    "spendControlReached": true, "rateLimitReachedType": "workspace_member_credits_depleted",
                ],
                "codex_spark": ["limitName": "Spark", "secondary": ["usedPercent": 67]],
            ]
        ])
        XCTAssertEqual(usage.spendControl?.individualLimit?.usedPercent, 80)
        XCTAssertEqual(usage.spendControl?.reached, true)
        XCTAssertEqual(usage.rateLimitReachedType, "workspace_member_credits_depleted")
        XCTAssertEqual(usage.additionalRateLimits.map(\.meteredFeature), ["codex_spark"])
        XCTAssertEqual(usage.additionalRateLimits.first?.rateLimit?.secondaryWindow?.usedPercent, 67)
    }

    func testSelectedCodexMenuBarReadsItsFolderWithoutTouchingDefaultLogin() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeCodex(email: "a@example.com", token: "fixture-a")
        let authFile = CodexHomeAccount.authFile(in: fixture.codexHome)
        let capturedFile = try Data(contentsOf: authFile)
        let defaultManager = CodexAuthManager(authJsonPath: fixture.root.appendingPathComponent("absent").path)
        let account = UsageAccountCandidate(
            source: .init(role: .directory, reference: fixture.codexHome.path), identity: Self.codexIdentity("a"))
        let shown = expectation(description: "selected workspace published")
        let owner = BindingCodexOwner { url, workspace, _ in
            XCTAssertEqual(url.path, authFile.path)
            return Self.codexQuota(email: "a@example.com", workspace: workspace)
        }
        let controller = CodexRefreshController(
            authManager: defaultManager, apiService: CodexAPIService(authManager: defaultManager),
            isEnabled: { true }, prepare: { _ in true }, clearPresentation: {},
            applySuccess: { _ in XCTFail("Default login must not run") },
            applyFailure: { _ in XCTFail("Selected login is readable") },
            applyDetails: { _ in XCTFail("Default reset-credit request must not run") },
            readSelected: { candidate in
                try await CodexHomeAccount.fetchOwnedUsage(
                    home: URL(fileURLWithPath: candidate.source.reference), expectedIdentity: candidate.identity,
                    owner: owner)
            },
            applySelected: { usage, verifiedAccount, _ in
                XCTAssertEqual(usage.sessionWindow?.utilization, 42)
                XCTAssertEqual(verifiedAccount, account)
                let metadata = RuntimeProviderFetchMetadata(account: verifiedAccount)
                XCTAssertEqual(metadata.notificationAccountKey(for: .codex), "codex:a@example.com|team")
                XCTAssertEqual(metadata.resetCreditAccountKey(for: .codex), "codex:a@example.com|team")
                shown.fulfill()
            })
        controller.select(.account(account))
        controller.refresh(force: true)
        await fulfillment(of: [shown], timeout: 3)
        XCTAssertEqual(try Data(contentsOf: authFile), capturedFile)
        await controller.shutdown()
    }

    func testCodexDefaultSwitchRequiresKnownUserAndWorkspaceInAnotherLoginFolder() {
        let provider = CodexUsageAccountProvider()
        var account = UsageAccount(
            id: "fixture", service: .codex, identity: .init(organizationID: "team"),
            sources: [.init(role: .directory, reference: "/fixture/other")])
        XCTAssertFalse(provider.canSwitch(to: account))
        account.identity.email = "user@example.com"
        XCTAssertTrue(provider.canSwitch(to: account))
        account.sources.append(.init(role: .defaultLogin, reference: "/fixture/default"))
        XCTAssertFalse(provider.canSwitch(to: account))
    }

    func testCodexOwnerMayRotateTokensWithoutChangingItsVerifiedUser() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeCodex(email: "a@example.com", token: "fixture-old")
        let owner = BindingCodexOwner { _, workspace, _ in
            try fixture.writeCodex(email: "a@example.com", token: "fixture-rotated")
            return Self.codexQuota(email: "a@example.com", workspace: workspace)
        }
        let result = try await CodexHomeAccount.fetchOwnedUsage(
            home: fixture.codexHome, expectedIdentity: Self.codexIdentity("a"), owner: owner)
        XCTAssertEqual(result.identity, Self.codexIdentity("a"))
        XCTAssertEqual(result.usage.sessionWindow?.utilization, 42)
        let provider = CodexUsageAccountProvider(owner: owner)
        let binding = UsageAccountFetchBinding(
            account: .init(
                source: .init(role: .directory, reference: fixture.codexHome.path), identity: result.identity),
            credentialRevision: result.credentialRevision)
        try await provider.validateFetchBinding(binding)
        try fixture.writeCodex(email: "b@example.com", token: "fixture-other")
        do {
            try await provider.validateFetchBinding(binding)
            XCTFail("The returned source proof cannot match a replacement login")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
    }

    func testCodexCapturedPartialEmailAndWorkspaceMismatchStopBeforeRPC() async throws {
        for expected in [
            UsageAccountIdentity(email: "b@example.com"), .init(organizationID: "other", email: "a@example.com"),
        ] {
            let fixture = try BindingAccountFixture()
            defer { fixture.remove() }
            try fixture.writeCodex(email: "a@example.com")
            let owner = BindingCodexOwner { _, _, _ in
                XCTFail("A known owner mismatch must not query another login")
                throw CodexOwnerError.invalidResponse
            }
            do {
                _ = try await CodexHomeAccount.fetchOwnedUsage(
                    home: fixture.codexHome, expectedIdentity: expected, owner: owner)
                XCTFail("A contradictory captured identity must stop")
            } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
        }
    }

    func testCodexMissingFileEmailIsUnknownRatherThanAWorkspaceOwner() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        try fixture.writeCodex(email: nil)
        let owner = BindingCodexOwner { _, _, _ in
            XCTFail("An unidentified credential must not borrow the row owner")
            throw CodexOwnerError.invalidResponse
        }
        do {
            _ = try await CodexHomeAccount.fetchOwnedUsage(
                home: fixture.codexHome, expectedIdentity: Self.codexIdentity("a"), owner: owner)
            XCTFail("The source user is unknown")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .unavailable) }
    }

    func testFirstSelectedCodexFailureCarriesAttemptedAccountWithoutPublishingAnyPayload() async throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        let manager = CodexAuthManager(authJsonPath: fixture.root.appendingPathComponent("absent").path)
        let account = UsageAccountCandidate(
            source: .init(role: .directory, reference: fixture.codexHome.path),
            identity: Self.codexIdentity("work"))
        let caught = expectation(description: "Failure is scoped to the selected folder")
        let controller = CodexRefreshController(
            authManager: manager, apiService: CodexAPIService(authManager: manager),
            isEnabled: { true }, prepare: { _ in true }, clearPresentation: {}, applySuccess: { _ in XCTFail() },
            applyFailure: { _ in XCTFail("Unscoped failure") }, applyDetails: { _ in XCTFail() },
            readSelected: { _ in throw UsageAccountFetchError.loginExpired },
            applySelected: { _, _, _ in XCTFail("An unsuccessful attempt is not quota") },
            applySelectedFailure: { error, owner in
                XCTAssertEqual(owner, account)
                guard case .codexReauthRequired("selected_account_expired") = error else { XCTFail(); return }
                caught.fulfill()
            })
        controller.select(.account(account))
        controller.refresh(force: true)
        await fulfillment(of: [caught], timeout: 3)
        await controller.shutdown()
    }

    func testRefreshingMissingCodexSelectionRediscoversRestoredLogins() throws {
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        let manager = CodexAuthManager(authJsonPath: CodexHomeAccount.authFile(in: fixture.codexHome).path)
        var discoveries = 0
        let controller = CodexRefreshController(
            authManager: manager, apiService: CodexAPIService(authManager: manager), isEnabled: { true },
            prepare: { _ in
                XCTFail("Missing account must not read the default login"); return false
            },
            clearPresentation: {}, applySuccess: { _ in XCTFail() }, applyFailure: { _ in }, applyDetails: { _ in },
            onSelectedAccountChanged: { discoveries += 1 })
        XCTAssertTrue(controller.select(.missing("me|work")))
        controller.refresh(force: true)
        XCTAssertEqual(discoveries, 1)
        XCTAssertFalse(controller.select(.missing("me|work")))
    }

    func testSingleWebCredentialTracksTwoVerifiedOrganizationsWithoutChangingItsRepresentative() async throws {
        let suite = "ClaudeTrackedOrganizations-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let key = "fixture-session"
        let primary = store.upsertWebSessionAccount(sessionKey: key)
        let provider = ClaudeUsageAccountProvider(
            store: store, keychain: .none,
            session: session { request in
                if request.url?.path == "/api/account" {
                    return Self.response(
                        request,
                        body: """
                            {"uuid":"me","email_address":"me@example.com","memberships":[
                            {"organization":{"uuid":"personal","name":"Personal"}},
                            {"organization":{"uuid":"work","name":"Work"}}]}
                            """)
                }
                XCTAssertEqual(request.url?.path, "/api/organizations/work/usage")
                return Self.response(request, body: Self.claudeUsage)
            }, loadSessionKey: { $0 == primary.id ? key : nil })
        let choices = try await provider.availableOrganizations(for: primary.id)
        XCTAssertEqual(choices.compactMap(\.organizationID), ["personal", "work"])
        let personal = try XCTUnwrap(choices.first), work = try XCTUnwrap(choices.last)
        let controller = UsageAccountsController(providers: [], defaults: defaults, isServiceEnabled: { _ in true })
        controller.bindRuntimeAccount(
            .init(source: .init(role: .web, reference: primary.id), identity: personal), for: .claude)
        XCTAssertTrue(controller.setTrackedClaudeOrganization(work, reference: primary.id, enabled: true))
        let saved = UsageAccountPreferences.load(from: defaults)
        XCTAssertTrue(saved[.claude].isMultiAccountEnabled)
        XCTAssertEqual(saved.trackedClaudeOrganizations[primary.id]?["work"], work)
        var input = provider.discoveryInput(directories: [], knownIdentities: saved.knownIdentities)
        input.trackedClaudeOrganizations = saved.trackedClaudeOrganizations
        let rows = UsageAccount.merge(ClaudeUsageAccountProvider.webCandidates(input), service: .claude)
        XCTAssertEqual(rows.count, 2)
        let originalPrimary = try XCTUnwrap(rows.first { $0.identity == personal })
        let secondary = try XCTUnwrap(rows.first { $0.identity == work })
        XCTAssertEqual(rows.filter(provider.isRuntime).map(\.id), [originalPrimary.id])
        let menuTarget = try XCTUnwrap(provider.target(for: secondary))
        let data = try await provider.fetchUsage(for: secondary, interactive: false)
        XCTAssertEqual(data.binding.account.source.organizationID, "work")
        XCTAssertTrue(data.binding.matchesOwner(of: work))
        XCTAssertNil(data.learnedIdentity)
        XCTAssertEqual(data.usage.fiveHour?.usedPercent, 42)
        XCTAssertNil(store.activeWebAccount()?.userSelectedPreferredOrganizationID)

        provider.show(menuTarget)
        XCTAssertEqual(store.activeWebAccount()?.userSelectedPreferredOrganizationID, "work")
        XCTAssertEqual(store.trackedOrganization("personal", for: primary.id), personal)
        XCTAssertTrue(provider.isRuntime(secondary))
        XCTAssertFalse(provider.isRuntime(originalPrimary))
        XCTAssertNotEqual(provider.target(for: originalPrimary), provider.currentTarget)
        let updated = UsageAccountPreferences.load(from: defaults)
        var refreshed = provider.discoveryInput(directories: [], knownIdentities: updated.knownIdentities)
        refreshed.trackedClaudeOrganizations = updated.trackedClaudeOrganizations
        let switched = UsageAccount.merge(ClaudeUsageAccountProvider.webCandidates(refreshed), service: .claude)
        XCTAssertEqual(Set(switched.map(\.id)), Set(rows.map(\.id)))
        XCTAssertEqual(switched.filter(provider.isRuntime).map(\.id), [secondary.id])
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        let strict = ClaudeAPIService(
            accountStore: store, oauthCredentialReader: BindingOAuthReader(),
            sessionKeyLoader: { _ in key },
            cacheStorage: .init(defaults: defaults, profileMetadataDirectory: fixture.root),
            httpRunner: { request in
                let body: String
                switch request.url?.path {
                case "/api/account":
                    body =
                        #"{"uuid":"me","email_address":"me@example.com","memberships":[{"organization":{"uuid":"personal"}}]}"#
                case "/api/organizations":
                    body = #"[{"uuid":"personal","name":"Personal"}]"#
                case "/api/organizations/personal/usage":
                    body = Self.claudeUsage
                default:
                    XCTFail("Unexpected request \(request.url?.path ?? "")")
                    body = "{}"
                }
                let (response, data) = Self.response(request, body: body)
                return (data, response)
            })
        await strict.reloadActiveAccount()
        do {
            _ = try await strict.fetchUsageOutcome()
            XCTFail("Selected work must never substitute the personal quota")
        } catch APIError.permissionDenied {}
        let other = store.upsertWebSessionAccount(
            sessionKey: "another-login", preferredOrganizationID: "work", setActive: false)
        let selection = UsageAccountsController(
            providers: [provider], defaults: defaults, isServiceEnabled: { _ in true })
        var resets = 0
        selection.onClaudeDisplaySelection = { account in
            XCTAssertNil(account, "Automatic mode cannot preview a previously selected organization")
            resets += 1
        }
        XCTAssertTrue(selection.restoreAutomaticClaudeOrganization(reference: other.id, expectedOrganizationID: "work"))
        XCTAssertEqual(resets, 0)
        XCTAssertEqual(store.activeWebAccount()?.userSelectedPreferredOrganizationID, "work")
        XCTAssertFalse(
            selection.restoreAutomaticClaudeOrganization(reference: primary.id, expectedOrganizationID: "personal"))
        XCTAssertTrue(
            selection.restoreAutomaticClaudeOrganization(reference: primary.id, expectedOrganizationID: "work"))
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(store.activeWebAccount()?.id, primary.id)
        XCTAssertNil(store.activeWebAccount()?.userSelectedPreferredOrganizationID)
        XCTAssertEqual(store.trackedOrganization("work", for: primary.id), work)
        var automatic = provider.discoveryInput(directories: [], knownIdentities: updated.knownIdentities)
        automatic.trackedClaudeOrganizations = updated.trackedClaudeOrganizations
        let restoredRows = UsageAccount.merge(ClaudeUsageAccountProvider.webCandidates(automatic), service: .claude)
        XCTAssertEqual(restoredRows.filter(provider.isRuntime).map(\.id), [originalPrimary.id])
        await strict.reloadActiveAccount()
        let restored = try await strict.fetchUsageOutcome()
        XCTAssertEqual(restored.identity?.organizationID, "personal")
        XCTAssertEqual(restored.provenance.accountID, primary.id)
        XCTAssertTrue(store.deleteAccount(id: primary.id))
        XCTAssertNil(UsageAccountPreferences.load(from: defaults).trackedClaudeOrganizations[primary.id])

        let moved = saved.replacingWebConnection(
            oldReference: primary.id, newReference: "new-login",
            previousAccountID: rows[0].id, identity: personal)
        XCTAssertNil(moved.trackedClaudeOrganizations[primary.id])
        XCTAssertEqual(moved.trackedClaudeOrganizations["new-login"]?["work"], work)
    }

    func testClaudeTwoLoginsFetchThreeOwnQuotasAndOneExpiredLoginDoesNotBlockTheOther() async throws {
        let suite = "ClaudeThreeScopes-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let team = UsageAccountIdentity(accountID: "a", organizationID: "team", email: "a@example.com")
        let personalA = UsageAccountIdentity(accountID: "a", organizationID: "personal-a", email: "a@example.com")
        let personalB = UsageAccountIdentity(accountID: "b", organizationID: "personal-b", email: "b@example.com")
        let loginA = store.upsertWebSessionAccount(
            sessionKey: "fixture-a", identity: .init(email: "a@example.com", organizationID: "team"))
        let loginB = store.upsertWebSessionAccount(
            sessionKey: "fixture-b", identity: .init(email: "b@example.com", organizationID: "personal-b"))
        let expireLoginA = BindingRequestCounter()
        let provider = ClaudeUsageAccountProvider(
            store: store, keychain: .none,
            session: session { request in
                let cookie = request.value(forHTTPHeaderField: "Cookie")
                if request.url?.path.hasSuffix("/usage") == true {
                    XCTAssertTrue(request.url?.query?.contains("cedar_ember=1") == true)
                }
                switch (request.url?.path, cookie) {
                case ("/api/account", "sessionKey=fixture-a"):
                    if expireLoginA.count > 0 {
                        let response = try XCTUnwrap(
                            HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil))
                        return (response, Data())
                    }
                    return Self.response(
                        request,
                        body:
                            #"{"uuid":"a","email_address":"a@example.com","memberships":[{"organization":{"uuid":"team"}},{"organization":{"uuid":"personal-a"}}]}"#
                    )
                case ("/api/account", "sessionKey=fixture-b"):
                    return Self.response(
                        request,
                        body:
                            #"{"uuid":"b","email_address":"b@example.com","memberships":[{"organization":{"uuid":"personal-b"}}]}"#
                    )
                case ("/api/organizations/team/usage", "sessionKey=fixture-a"):
                    return Self.response(request, body: #"{"five_hour":{"utilization":12}}"#)
                case ("/api/organizations/personal-a/usage", "sessionKey=fixture-a"):
                    return Self.response(request, body: #"{"five_hour":{"utilization":34}}"#)
                case ("/api/organizations/personal-b/usage", "sessionKey=fixture-b"):
                    return Self.response(request, body: #"{"five_hour":{"utilization":56}}"#)
                default:
                    XCTFail("Unexpected organization or session for \(request.url?.path ?? "unknown path").")
                    throw UsageAccountFetchError.unavailable
                }
            },
            loadSessionKey: { [keys = [loginA.id: "fixture-a", loginB.id: "fixture-b"]] in keys[$0] })
        var input = provider.discoveryInput(directories: [], knownIdentities: [loginA.id: team, loginB.id: personalB])
        input.trackedClaudeOrganizations = [loginA.id: ["personal-a": personalA]]
        let rows = UsageAccount.merge(ClaudeUsageAccountProvider.webCandidates(input), service: .claude)
        XCTAssertEqual(rows.count, 3)

        for (owner, percent) in [(team, 12.0), (personalA, 34.0), (personalB, 56.0)] {
            let row = try XCTUnwrap(rows.first { $0.identity.mergeKey == owner.mergeKey })
            let result = try await provider.fetchUsage(for: row, interactive: false)
            XCTAssertTrue(result.binding.matchesOwner(of: owner))
            XCTAssertEqual(result.usage.fiveHour?.usedPercent, percent)
        }

        expireLoginA.increment()
        for owner in [team, personalA] {
            let row = try XCTUnwrap(rows.first { $0.identity.mergeKey == owner.mergeKey })
            do {
                _ = try await provider.fetchUsage(for: row, interactive: false)
                XCTFail("An expired shared session must report expiry for its own organizations.")
            } catch {
                XCTAssertEqual(error as? UsageAccountFetchError, .loginExpired)
            }
        }
        let rowB = try XCTUnwrap(rows.first { $0.identity.mergeKey == personalB.mergeKey })
        let resultB = try await provider.fetchUsage(for: rowB, interactive: false)
        XCTAssertTrue(resultB.binding.matchesOwner(of: personalB))
        XCTAssertEqual(resultB.usage.fiveHour?.usedPercent, 56)
    }

    func testSelectingDiscoveredDefaultClaudeCodeLoginRegistersAndActivatesIt() throws {
        let suite = "ClaudeDefaultLoginSelection-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let web = store.upsertWebSessionAccount(sessionKey: "fixture-web")
        let provider = ClaudeUsageAccountProvider(store: store, keychain: .none)
        let cli = UsageAccountCandidate(
            source: .init(role: .defaultLogin, reference: "/fixture/.claude"),
            identity: .init(accountID: "cli", organizationID: "work"))
        let row = try XCTUnwrap(UsageAccount.merge([cli], service: .claude).first)
        let target = try XCTUnwrap(provider.target(for: row))

        XCTAssertEqual(provider.currentTarget, web.id)
        XCTAssertFalse(provider.discoveryInput(directories: [], knownIdentities: [:]).hasRegisteredDefaultLogin)
        XCTAssertFalse(provider.isRuntime(row))

        provider.show(target)

        XCTAssertEqual(provider.currentTarget, target)
        XCTAssertEqual(store.activeAccount()?.kind, .claudeCodeExternal)
        XCTAssertEqual(store.activeAccount()?.lastValidationState, .detected)
        XCTAssertTrue(provider.isRuntime(row))

        store.updateValidationState(.verified, for: target)
        provider.show(web.id)
        provider.show(target)
        XCTAssertEqual(store.activeAccount()?.lastValidationState, .verified)
    }

    func testOrganizationPickerUsesOrganizationsEndpointForIncompleteProfileOnlyWhenCredentialAndOwnerMatch()
        async throws
    {
        let suite = "OrganizationPicker." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let key = "fixture-organization-credential"
        let login = store.upsertWebSessionAccount(sessionKey: key, preferredOrganizationID: "personal")
        let original = UsageAccountIdentity(accountID: "me", organizationID: "personal", email: "member@example.com")
        var prefs = UsageAccountPreferences.load(from: defaults)
        prefs.knownIdentities[login.id] = original
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        XCTAssertNil(store.verifiedWebIdentity(for: login.id, sessionKey: "another-key"))
        let wrongSlot = ClaudeUsageAccountProvider(
            store: store, keychain: .none,
            session: session { _ in
                XCTFail("Incorrect credential must not start any request"); throw URLError(.badURL)
            },
            loadSessionKey: { _ in "another-key" })
        do {
            _ = try await wrongSlot.availableOrganizations(for: login.id)
            XCTFail("Another stored login must not supply organizations")
        } catch {
            XCTAssertEqual(error as? ClaudeOrganizationListIssue, .credentialUnavailable)
        }
        let listRequests = BindingRequestCounter()
        let client = session { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=" + key)
            XCTAssertFalse(request.httpShouldHandleCookies)
            if request.url?.path.hasSuffix("/usage") != true {
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            }
            switch request.url?.path {
            case "/api/account":
                return Self.response(request, body: #"{"email_address":"MEMBER@example.com"}"#)
            case "/api/organizations":
                listRequests.increment()
                return Self.response(
                    request, body: #"[{"uuid":"personal","name":"Home"},{"uuid":"work","name":"Work"}]"#)
            default: return Self.response(request, body: Self.claudeUsage)
            }
        }
        let provider = ClaudeUsageAccountProvider(
            store: store, keychain: .none, session: client, loadSessionKey: { _ in key })
        let choices = try await provider.availableOrganizations(for: login.id)
        XCTAssertEqual(choices.map(\.organizationID), ["personal", "work"])
        XCTAssertEqual(choices.map(\.accountID), ["me", "me"])
        let work = try XCTUnwrap(choices.last)
        let source = UsageAccountSource(role: .web, reference: login.id, organizationID: "work")
        let row = UsageAccount(
            id: UsageAccount.id(service: .claude, identity: work, source: source),
            service: .claude, identity: work, sources: [source])
        let usage = try await provider.fetchUsage(for: row, interactive: false)
        XCTAssertTrue(usage.binding.matchesOwner(of: work))
        XCTAssertEqual(listRequests.count, 2)
        let validator = ClaudeAPIService(
            sessionKey: key,
            cacheStorage: .init(defaults: defaults, profileMetadataDirectory: FileManager.default.temporaryDirectory),
            validationOwnerStore: store, httpRunner: { req in try await client.data(for: req) })
        await validator.updatePreferredOrganizationID("personal")
        let duplicate = try await validator.validateWebSession()
        XCTAssertEqual(duplicate.identity.mergeKey, original.mergeKey)
        XCTAssertEqual(store.activeWebAccount()?.userSelectedPreferredOrganizationID, "personal")
        let snapshot = try await ClaudeWebAccountClient.membershipSnapshot(
            sessionKey: key, verifiedOwner: original,
            runner: { request in
                XCTAssertEqual(request.url?.path, "/api/account")
                let (response, data) = Self.response(request, body: #"{"email_address":"someone-else@example.com"}"#)
                return (data, response)
            })
        XCTAssertNil(snapshot.accountID)
    }

    func testOrganizationErrorKeepsHTTPFailureAndReconnectTargetsOnlyTheSelectedWebSource() async throws {
        let calls = BindingRequestCounter()
        do {
            _ = try await ClaudeWebAccountClient.membershipSnapshot(
                sessionKey: "fixture",
                runner: { request in
                    calls.increment()
                    XCTAssertEqual(request.url?.path, "/api/account")
                    let response = try XCTUnwrap(
                        HTTPURLResponse(
                            url: request.url!, statusCode: 429,
                            httpVersion: nil, headerFields: ["Retry-After": "12"]))
                    return (Data(), response)
                })
            XCTFail("Rate limits must not launch a fallback lookup")
        } catch {
            XCTAssertEqual(ClaudeOrganizationListIssue(error), .rateLimited(12))
            XCTAssertFalse(ClaudeOrganizationListIssue(error).canReconnect)
        }
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(ClaudeOrganizationListIssue(APIError.invalidSessionKey).canReconnect)
        XCTAssertNotEqual(ClaudeOrganizationListIssue(APIError.permissionDenied("")), .expired)
        XCTAssertNotEqual(ClaudeOrganizationListIssue(APIError.cloudflareBlocked()), .expired)
        let suite = "OrganizationReconnect." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = UsageAccountsController(providers: [], defaults: defaults, isServiceEnabled: { _ in true })
        let identity = Self.claudeIdentity("me")
        for reference in ["first", "second"] {
            controller.bindRuntimeAccount(
                .init(source: .init(role: .web, reference: reference), identity: identity), for: .claude)
        }
        var target: UsageAccount?
        controller.onWebReconnect = { target = $0 }
        XCTAssertTrue(controller.reconnectClaudeWebLogin(reference: "first"))
        XCTAssertEqual(target?.sources, [.init(role: .web, reference: "first")])
        XCTAssertFalse(controller.reconnectClaudeWebLogin(reference: "deleted"))
    }

    func testComparisonChecksRetryAfterForResolvedWebOrganizationBeforeUsageRequest() async throws {
        let suite = "FallbackOrganizationRetry." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        store.upsertWebSessionAccount(sessionKey: "active-fixture")
        let key = "fallback-fixture"
        let otherKey = "other-login-fixture"
        let login = store.upsertWebSessionAccount(
            sessionKey: key, identity: .init(organizationID: "old-A"), setActive: false)
        let otherLogin = store.upsertWebSessionAccount(
            sessionKey: otherKey, identity: .init(organizationID: "actual-B"), setActive: false)
        let limitedUsageRequests = BindingRequestCounter()
        let membershipRequests = BindingRequestCounter()
        let client = session { request in
            let isOtherLogin = request.value(forHTTPHeaderField: "Cookie") == "sessionKey=" + otherKey
            switch request.url?.path {
            case "/api/account":
                membershipRequests.increment()
                if isOtherLogin {
                    return Self.response(
                        request,
                        body: #"{"uuid":"another","memberships":[{"organization":{"uuid":"actual-B"}}]}"#)
                }
                return Self.response(
                    request,
                    body:
                        #"{"uuid":"owner","memberships":[{"organization":{"uuid":"actual-B","plan":"team"}},{"organization":{"uuid":"C"}}]}"#
                )
            case "/api/organizations/actual-B/usage" where !isOtherLogin:
                limitedUsageRequests.increment()
                let response = try XCTUnwrap(
                    HTTPURLResponse(
                        url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "120"]))
                return (response, Data())
            case "/api/organizations/actual-B/usage", "/api/organizations/C/usage":
                return Self.response(request, body: Self.claudeUsage)
            default:
                XCTFail("Unexpected request: \(request.url?.path ?? "")")
                throw URLError(.badURL)
            }
        }
        let keys = [login.id: key, otherLogin.id: otherKey]
        let provider = ClaudeUsageAccountProvider(
            store: store, keychain: .none, session: client, loadSessionKey: { keys[$0] })
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isServiceEnabled: { $0 == .claude })
        let fallback = UsageAccountCandidate(
            source: .init(role: .web, reference: login.id),
            identity: .init(accountID: "owner", organizationID: "old-A"))
        let otherOrganization = UsageAccountCandidate(
            source: .init(role: .web, reference: login.id, organizationID: "C"),
            identity: .init(accountID: "owner", organizationID: "C"))
        let anotherLogin = UsageAccountCandidate(
            source: .init(role: .web, reference: otherLogin.id, organizationID: "actual-B"),
            identity: .init(accountID: "another", organizationID: "actual-B"))
        controller.bindRuntimeAccount(fallback, for: .claude)
        controller.bindRuntimeAccount(nil, for: .claude)
        let automatic = try XCTUnwrap(controller.accounts[.claude]?.first(where: { $0.matches(fallback) }))
        controller.setMultiAccountEnabled(true, for: .claude)
        let firstAttempt = try await awaitComparisonState(controller, rowID: automatic.id) {
            $0.consecutiveFailures == 1
        }
        let scope = ServerRetryScope.claudeWeb(reference: login.id, organization: "actual-B")
        XCTAssertNotNil(controller.serverRetryDeadline(for: scope))
        XCTAssertNil(controller.serverRetryDeadline(for: .claudeWeb(reference: login.id, organization: nil)))

        controller.bindRuntimeAccount(otherOrganization, for: .claude)
        controller.bindRuntimeAccount(anotherLogin, for: .claude)
        controller.bindRuntimeAccount(nil, for: .claude)
        let sameLogin = try XCTUnwrap(controller.accounts[.claude]?.first(where: { $0.matches(otherOrganization) }))
        let differentLogin = try XCTUnwrap(controller.accounts[.claude]?.first(where: { $0.matches(anotherLogin) }))
        controller.refresh(soon: automatic)
        controller.refresh(soon: sameLogin)
        controller.refresh(soon: differentLogin)
        _ = try await awaitComparisonState(controller, rowID: differentLogin.id) { $0.usage != nil }
        _ = try await awaitComparisonState(controller, rowID: sameLogin.id) { $0.usage != nil }
        XCTAssertEqual(controller.states[automatic.id], firstAttempt)
        XCTAssertEqual(limitedUsageRequests.count, 1)
        XCTAssertEqual(membershipRequests.count, 4)

        store.setActiveAccountID(login.id)
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        let organizationsRequests = BindingRequestCounter()
        let apiService = ClaudeAPIService(
            accountStore: store, oauthCredentialReader: BindingOAuthReader(), sessionKeyLoader: { keys[$0] },
            cacheStorage: .init(defaults: defaults, profileMetadataDirectory: fixture.root),
            httpRunner: { request in
                if request.url?.path == "/api/organizations" {
                    organizationsRequests.increment()
                    let organization = store.activeWebAccount()?.userSelectedPreferredOrganizationID ?? "actual-B"
                    let body = try JSONSerialization.data(withJSONObject: [["uuid": organization]])
                    return (body, Self.response(request, body: "").0)
                }
                return try await client.data(for: request)
            })
        let deadline = try XCTUnwrap(controller.serverRetryDeadline(for: scope))
        let requestID = UUID()
        var requests = 0
        var releases = 0
        var deferred: ClaudeWebUsageDeferred?
        let runtimeController = ClaudeRefreshController(
            apiService: apiService,
            host: .init(
                isEnabled: { true }, prepare: { _ in true },
                beginRequest: {
                    requests += 1; return requestID
                }, currentRequest: { requestID },
                releaseUnfinishedRequest: { _ in true },
                inputs: { .init(lastOverageAttemptAt: nil, overageOwnerKey: nil, knownIdentities: [:]) },
                applySuccess: { _, _, _ in XCTFail("A deferred lookup cannot publish usage") },
                applyFailure: { _, _, _ in XCTFail("An existing deadline is not a new server failure") },
                didReleaseRequest: { releases += 1 },
                webUsageRetryDeadline: { controller.serverRetryDeadline(for: $0) },
                applyWebUsageDeferral: { deferred = $0 }))
        await runtimeController.refresh(force: true)?.value
        XCTAssertEqual(deferred?.scope, scope)
        XCTAssertEqual(deferred?.deadline, deadline)
        XCTAssertEqual(organizationsRequests.count, 1)
        XCTAssertEqual(limitedUsageRequests.count, 1)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(releases, 1)

        // The real request's local cooldown is also scoped to its organization.
        do {
            _ = try await apiService.fetchUsageWithRetryOutcome()
            XCTFail("Expected the fixture's actual 429")
        } catch {
            guard case .rateLimited(let retryAfter)? = error as? APIError else {
                return XCTFail("Expected a usage rate limit, received \(error)")
            }
            XCTAssertEqual(retryAfter, 120)
        }
        XCTAssertEqual(limitedUsageRequests.count, 2)
        store.updatePreferredOrganizationID("C", for: login.id)
        let switched = try await apiService.fetchUsageWithRetryOutcome(
            webUsageRetryDeadline: { controller.serverRetryDeadline(for: $0) })
        XCTAssertEqual(switched.identity?.organizationID, "C")
        XCTAssertEqual(switched.usage.fiveHour?.utilization, 42)

        store.setActiveAccountID(otherLogin.id)
        let unaffected = try await apiService.fetchUsageWithRetryOutcome(
            webUsageRetryDeadline: { controller.serverRetryDeadline(for: $0) })
        XCTAssertEqual(unaffected.provenance.accountID, otherLogin.id)
        XCTAssertEqual(unaffected.usage.fiveHour?.utilization, 42)
    }

    func testRuntimeAutomaticOrganizationCanLeaveItsPreviousOrganizationsRetryDeadlineBehind() async throws {
        let suite = "RuntimeAutomaticRetryScope." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try BindingAccountFixture()
        defer { fixture.remove() }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let key = "runtime-automatic-fixture"
        let login = store.upsertWebSessionAccount(sessionKey: key, identity: .init(organizationID: "A"))
        let organizationRequests = BindingRequestCounter()
        let aUsageRequests = BindingRequestCounter()
        let bUsageRequests = BindingRequestCounter()
        let service = ClaudeAPIService(
            accountStore: store, oauthCredentialReader: BindingOAuthReader(), sessionKeyLoader: { _ in key },
            cacheStorage: .init(defaults: defaults, profileMetadataDirectory: fixture.root),
            httpRunner: { request in
                let body: String
                switch request.url?.path {
                case "/api/organizations":
                    organizationRequests.increment()
                    body = organizationRequests.count == 1 ? #"[{"uuid":"A"}]"# : #"[{"uuid":"B"}]"#
                case "/api/account":
                    body =
                        organizationRequests.count == 1
                        ? #"{"uuid":"owner","memberships":[{"organization":{"uuid":"A"}}]}"#
                        : #"{"uuid":"owner","memberships":[{"organization":{"uuid":"B"}}]}"#
                case "/api/organizations/A/usage":
                    aUsageRequests.increment()
                    body = Self.claudeUsage
                case "/api/organizations/B/usage":
                    bUsageRequests.increment()
                    body = Self.claudeUsage
                default:
                    XCTFail("Unexpected request: \(request.url?.path ?? "")")
                    throw URLError(.badURL)
                }
                let (response, data) = Self.response(request, body: body)
                return (data, response)
            })
        let first = try await service.fetchUsageWithRetryOutcome()
        XCTAssertEqual(first.identity?.organizationID, "A")
        let controller = UsageAccountsController(providers: [], defaults: defaults, isServiceEnabled: { _ in true })
        let oldScope = ServerRetryScope.claudeWeb(reference: login.id, organization: "A")
        controller.recordServerRetry(120, for: oldScope)
        let selected = try XCTUnwrap(store.activeWebAccount())
        XCTAssertEqual(selected.identity.organizationID, "A")
        let initialScope = ServerRetryScope.claudeWeb(account: selected)
        XCTAssertNil(controller.serverRetryDeadline(for: initialScope))
        let newScope = ServerRetryScope.claudeWeb(reference: login.id, organization: "B")
        XCTAssertTrue(initialScope.admitsClaudeWebUsage(at: newScope))
        XCTAssertFalse(oldScope.admitsClaudeWebUsage(at: newScope))

        let next = try await service.fetchUsageWithRetryOutcome(
            webUsageRetryDeadline: { controller.serverRetryDeadline(for: $0) })
        XCTAssertEqual(next.identity?.organizationID, "B")
        XCTAssertEqual(aUsageRequests.count, 1)
        XCTAssertEqual(bUsageRequests.count, 1)
        XCTAssertEqual(organizationRequests.count, 2)
        XCTAssertNotNil(controller.serverRetryDeadline(for: oldScope))
    }

    private func awaitComparisonState(
        _ controller: UsageAccountsController, rowID: String, matching: (UsageAccountState) -> Bool
    ) async throws -> UsageAccountState {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if let state = controller.states[rowID], matching(state) { return state }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Comparison state did not arrive")
        throw URLError(.timedOut)
    }

    func testPreferredWebOrganizationChangedWhileReadingMembershipsPreventsUsageRequest() async throws {
        let suite = "ChangedWebOrganization." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(
            defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
        let key = "changed-preference-fixture"
        let login = store.upsertWebSessionAccount(sessionKey: key, preferredOrganizationID: "old-A")
        let requests = BindingRequestCounter()
        let client = session { request in
            requests.increment()
            XCTAssertEqual(request.url?.path, "/api/account")
            store.updatePreferredOrganizationID("new-B", for: login.id)
            return Self.response(
                request, body: #"{"uuid":"owner","memberships":[{"organization":{"uuid":"old-A"}}]}"#)
        }
        let provider = ClaudeUsageAccountProvider(
            store: store, keychain: .none, session: client, loadSessionKey: { _ in key })
        let source = UsageAccountSource(role: .web, reference: login.id)
        let identity = UsageAccountIdentity(accountID: "owner", organizationID: "old-A")
        let row = UsageAccount(
            id: UsageAccount.id(service: .claude, identity: identity, source: source),
            service: .claude, identity: identity, sources: [source])
        do {
            _ = try await provider.fetchUsage(for: row, interactive: false)
            XCTFail("A superseded preferred organization cannot start a usage request")
        } catch { XCTAssertEqual(error as? UsageAccountFetchError, .accountChanged) }
        XCTAssertEqual(requests.count, 1)
    }

    func testExplicitWebOrganizationNeverFallsBackToAnotherMembershipOrOwner() async throws {
        for organization in ["removed", "work"] {
            let requests = BindingRequestCounter()
            let client = session { request in
                requests.increment()
                XCTAssertEqual(request.url?.path, "/api/account")
                return Self.response(
                    request, body: #"{"uuid":"different-user","memberships":[{"organization":{"uuid":"work"}}]}"#)
            }
            do {
                _ = try await ClaudeWebUsageFetcher.fetch(
                    sessionKey: "fixture", organizationID: organization,
                    requiredOwner: .init(accountID: "me", organizationID: organization), session: client)
                XCTFail("An explicitly tracked organization must match both the owner and membership")
            } catch { XCTAssertEqual(error as? UsageAccountFetchError, .unavailable) }
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testRejectedResetCreditQueryFallsBackToPlainUsageOnce() async throws {
        let counter = BindingRequestCounter()
        let usage = try await ClaudeWebUsageFetcher.fetchOAuthUsage(
            accessToken: "token",
            session: session { request in
                counter.increment()
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(
                    HTTPURLResponse(
                        url: url, statusCode: url.query == nil ? 200 : 400, httpVersion: nil, headerFields: nil))
                return (response, Data(#"{"five_hour":{"utilization":12,"resets_at":null}}"#.utf8))
            })
        XCTAssertEqual(usage.usage.fiveHourPercentage, 12)
        XCTAssertFalse(usage.allowsCreditRead)
        XCTAssertEqual(counter.count, 2)

        let cloudflare = BindingRequestCounter()
        do {
            _ = try await ClaudeWebUsageFetcher.fetchOAuthUsage(
                accessToken: "token",
                session: session { request in
                    cloudflare.increment()
                    let response = try XCTUnwrap(
                        HTTPURLResponse(
                            url: try XCTUnwrap(request.url), statusCode: 403, httpVersion: nil, headerFields: nil))
                    return (response, Data("<title>Just a moment...</title>".utf8))
                })
            XCTFail("A challenge page is not a usage response")
        } catch {
            XCTAssertEqual(error as? UsageAccountFetchError, .rateLimited(retryAfter: nil))
        }
        XCTAssertEqual(cloudflare.count, 1, "A challenge is not retried without the query")
    }

    func testCreditOnlyOAuthQueryUsesInstalledCLIVersionAndKeepsPrimaryWindows() async throws {
        let lookup = ClaudeOAuthResetCreditLookup(cliVersion: { "2.1.294" })
        let requests = BindingRequestCounter()
        let client = session { request in
            requests.increment()
            if request.url?.query?.contains("skip_spend=1") == true {
                XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "claude-cli/2.1.294 (external, cli)")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer scoped-fixture")
                return Self.response(
                    request,
                    body:
                        #"{"five_hour":{},"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":2}]}}"#
                )
            }
            return Self.response(
                request,
                body:
                    #"{"five_hour":{"utilization":12},"cedar_ember":{"eligible":false,"ineligible_reason":"surface"}}"#)
        }
        let first = try await ClaudeWebUsageFetcher.fetchOAuthUsage(
            accessToken: "scoped-fixture", session: client)
        XCTAssertEqual(first.usage.fiveHourPercentage, 12)
        XCTAssertTrue(first.allowsCreditRead)
        XCTAssertEqual(requests.count, 1, "Quota completes before the optional credit request starts")
        let result = await lookup.read(owner: "fixture-owner", accessToken: "scoped-fixture") {
            try await client.data(for: $0)
        }
        guard case .verified(let grants, let observedAt) = result else { return XCTFail("Expected inventory") }
        XCTAssertEqual(grants.availableCount(at: observedAt), 2)
        let repeated = try await ClaudeWebUsageFetcher.fetchOAuthUsage(
            accessToken: "scoped-fixture", session: client)
        XCTAssertEqual(repeated.usage.fiveHourPercentage, 12)
        XCTAssertNil(repeated.usage.resetGrants?.availableCount())
        XCTAssertEqual(requests.count, 3, "The credit-only request is throttled independently of quota reads")
    }

    func testCreditOnlyOAuthRateLimitDoesNotFailQuotaOrDelayOtherLogin() async throws {
        let clock = CreditFixtureClock()
        let lookup = ClaudeOAuthResetCreditLookup(cliVersion: { "2.1.294" }, clock: { clock.now })
        let firstLogin = BindingRequestCounter()
        let secondLogin = BindingRequestCounter()
        let send: @Sendable (URLRequest) throws -> (Data, URLResponse) = { request in
            let isFirst = request.value(forHTTPHeaderField: "Authorization") == "Bearer login-one"
            if isFirst { firstLogin.increment() } else { secondLogin.increment() }
            if isFirst { clock.advance(by: 4) }
            let http = try XCTUnwrap(
                HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: isFirst ? 429 : 200, httpVersion: nil,
                    headerFields: isFirst ? ["Retry-After": "7200"] : nil))
            let data = Data(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":0}]}}"#.utf8)
            return (data, http)
        }

        let limited = await lookup.read(owner: "org-one", accessToken: "login-one", send: send)
        guard case .unavailable = limited else { return XCTFail("Expected a rejected credit request") }
        clock.advance(by: 7198)
        let early = await lookup.read(owner: "org-one", accessToken: "rotated-token", send: send)
        guard case .skipped = early else { return XCTFail("Retry-After begins at the response time") }
        XCTAssertEqual(firstLogin.count, 1)
        let other = await lookup.read(owner: "org-two", accessToken: "login-two", send: send)
        guard case .verified(let grants, let observedAt) = other else { return XCTFail("Expected other inventory") }
        XCTAssertEqual(grants.availableCount(at: observedAt), 0)
        XCTAssertEqual(secondLogin.count, 1)
    }

    func testMissingCLIVersionDoesNotConsumeCreditRetry() async throws {
        let probes = BindingRequestCounter()
        let sends = BindingRequestCounter()
        let lookup = ClaudeOAuthResetCreditLookup(cliVersion: {
            probes.increment()
            return probes.count == 1 ? nil : "2.1.294"
        })
        let send: @Sendable (URLRequest) throws -> (Data, URLResponse) = { request in
            sends.increment()
            let (response, data) = Self.response(
                request, body: #"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":0}]}}"#)
            return (data, response)
        }
        let first = await lookup.read(owner: "owner", accessToken: "token", send: send)
        guard case .skipped = first else { return XCTFail("Expected an unsent probe") }
        XCTAssertEqual(sends.count, 0)
        let vetoed = await lookup.read(owner: "owner", accessToken: "token") { _ in
            throw ClaudeOAuthResetCreditLookup.NotDispatched()
        }
        guard case .skipped = vetoed else { return XCTFail("Expected a request blocked before dispatch") }
        let second = await lookup.read(owner: "owner", accessToken: "token", send: send)
        guard case .verified = second else { return XCTFail("Unsent probe blocked the retry") }
        XCTAssertEqual(sends.count, 1)
    }

    func testIndependentCreditsSurviveAnotherQuotaReadWithTheSameVerifiedBinding() async throws {
        let suite = "IndependentClaudeCredits." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = FakeAccountProvider(service: .claude, accounts: [("default", .defaultLogin)])
        let identity = Self.claudeIdentity("owner")
        provider.identities = ["default": identity]
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { $0 == .claude })
        await controller.discoverAndWait()
        let account = try XCTUnwrap(controller.accounts[.claude]?.first)
        let candidate = UsageAccountCandidate(source: try XCTUnwrap(account.sources.first), identity: identity)
        let first = Date().addingTimeInterval(-20)
        let creditDate = first.addingTimeInterval(1)
        let later = first.addingTimeInterval(10)
        let binding = UsageAccountFetchBinding(account: candidate, credentialRevision: "exact-credential")
        let quota = ClaudeUsageResponse(fiveHour: .init(utilization: 12, resetsAt: nil), sevenDay: nil)
        let grants = try XCTUnwrap(
            ClaudeResetCreditDiagnostics.decodeGrants(
                from: Data(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"two","resets_left":2}]}}"#.utf8)))
        controller.rememberRuntimeUsage(
            .init(claude: quota), account: candidate, for: .claude, now: first,
            credentialRevision: binding.credentialRevision)
        controller.recordClaudeCreditReading(
            candidate, payload: .claude(quota), now: first,
            credentialRevision: binding.credentialRevision)
        let firstTask = controller.scheduleClaudeCreditRead(
            usage: quota, binding: binding, fetchedAt: first, read: { _ in .verified(grants, observedAt: creditDate) },
            isLegacyCurrent: { true })
        await firstTask?.value
        XCTAssertEqual(
            controller.freshClaudeCredits(candidate, fetchedAt: first, now: later)?.summary.availableCount, 2)

        controller.rememberRuntimeUsage(
            .init(claude: quota), account: candidate, for: .claude, now: later,
            credentialRevision: binding.credentialRevision)
        controller.recordClaudeCreditReading(
            candidate, payload: .claude(quota), now: later,
            credentialRevision: binding.credentialRevision)
        XCTAssertEqual(
            controller.freshClaudeCredits(candidate, fetchedAt: later, now: later)?.summary.availableCount, 2)
        XCTAssertEqual(controller.lastClaudeCreditObservation(for: account, now: later)?.observedAt, creditDate)

        controller.rememberRuntimeUsage(
            .init(claude: quota), account: candidate, for: .claude, now: later, credentialRevision: "other-credential")
        controller.recordClaudeCreditReading(
            candidate, payload: .claude(quota), now: later,
            credentialRevision: "other-credential")
        XCTAssertNil(controller.freshClaudeCredits(candidate, fetchedAt: later, now: later))
        XCTAssertEqual(controller.lastClaudeCreditObservation(for: account, now: later)?.observedAt, creditDate)
    }

    func testManagedClaudeWebCreditsLeaveOAuthQuotaAndItsTimestampIntact() async throws {
        for outcome in ["success", "wrong-owner", "removed-during-usage"] {
            let suite = "ManagedWebCredits." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = ClaudeAccountStore(
                defaults: defaults, keychainVault: BindingEmptyVault(), postsNotifications: false)
            let key = "credit-fallback-fixture"
            let identity = Self.claudeIdentity("owner")
            let login = store.upsertWebSessionAccount(sessionKey: key, preferredOrganizationID: "team")
            let folder = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
            var preferences = UsageAccountPreferences.load(from: defaults)
            preferences.knownIdentities[login.id] = identity
            preferences.managedClaudeLogins[folder] = identity
            XCTAssertTrue(preferences.save(to: defaults).accepted)
            let requestedUsage = BindingRequestCounter()
            let expiry = Date().addingTimeInterval(60)
            let expiresAt = ISO8601DateFormatter().string(from: expiry)
            let client = session { request in
                switch request.url?.path {
                case "/api/account":
                    let owner = outcome == "wrong-owner" ? "somebody-else" : "owner"
                    return Self.response(
                        request,
                        body:
                            #"{"uuid":"\#(owner)","memberships":[{"organization":{"uuid":"team"}},{"organization":{"uuid":"personal"}}]}"#
                    )
                case "/api/organizations/team/usage":
                    requestedUsage.increment()
                    if outcome == "removed-during-usage" {
                        XCTAssertTrue(store.deleteAccount(id: login.id, removeLocalData: { _ in }))
                    }
                    return Self.response(
                        request,
                        body:
                            #"{"five_hour":{"utilization":97},"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":2,"ends_at":"\#(expiresAt)"}]}}"#
                    )
                default:
                    XCTFail("Only the verified organization may supply credits")
                    throw URLError(.badURL)
                }
            }
            let oauth = FakeAccountProvider(service: .claude, accounts: [(folder, .directory), (login.id, .web)])
            oauth.identities = [folder: identity, login.id: identity]
            let web = ClaudeUsageAccountProvider(
                store: store, keychain: .none, session: client, loadSessionKey: { _ in key })
            let controller = UsageAccountsController(
                providers: [oauth], defaults: defaults, isAutomaticRefreshEnabled: { false },
                isServiceEnabled: { $0 == .claude })
            await controller.discoverAndWait()
            let account = try XCTUnwrap(controller.accounts[.claude]?.first(where: { $0.identity == identity }))
            let webSource = try XCTUnwrap(account.source(.web))
            let candidate = UsageAccountCandidate(
                source: try XCTUnwrap(account.source(.directory)), identity: identity)
            let fetchedAt = Date().addingTimeInterval(-10)
            let primary = ClaudeUsageResponse(fiveHour: .init(utilization: 12, resetsAt: nil), sevenDay: nil)
            controller.rememberRuntimeUsage(
                .init(claude: primary), account: candidate, for: .claude, now: fetchedAt,
                credentialRevision: oauth.revision)
            controller.recordClaudeCreditReading(candidate, payload: .claude(primary), now: fetchedAt)

            await controller.refreshManagedClaudeWebCredits(
                for: account, oauthBinding: .init(account: candidate, credentialRevision: oauth.revision),
                webSource: webSource, oauthFetchedAt: fetchedAt, provider: web)

            XCTAssertEqual(controller.states[account.id]?.usage?.fiveHour?.usedPercent, 12)
            XCTAssertEqual(controller.states[account.id]?.fetchedAt, fetchedAt)
            XCTAssertNil(controller.states[account.id]?.issue)
            let credits = controller.claudeCreditReading(for: account, now: Date())
            if outcome == "success" {
                XCTAssertEqual(credits.current?.availableCount, 2)
                XCTAssertEqual(
                    controller.freshClaudeCredits(candidate, fetchedAt: fetchedAt)?.summary.availableCount, 2)
                XCTAssertNil(controller.freshClaudeCredits(candidate, fetchedAt: fetchedAt.addingTimeInterval(-1)))
                let afterExpiry = controller.freshClaudeCredits(
                    candidate, fetchedAt: fetchedAt, now: expiry.addingTimeInterval(1))
                XCTAssertEqual(afterExpiry?.summary.availableCount, 0)
                let expired = Date().addingTimeInterval(3 * UsageAccountsController.refreshInterval + 1)
                XCTAssertNil(controller.freshClaudeCredits(candidate, fetchedAt: fetchedAt, now: expired))
            } else {
                XCTAssertNil(credits.current)
                XCTAssertNil(credits.historical)
                XCTAssertNil(controller.freshClaudeCredits(candidate, fetchedAt: fetchedAt))
            }
            XCTAssertEqual(requestedUsage.count, outcome == "wrong-owner" ? 0 : 1)
        }
    }

    private func session(_ handler: @escaping BindingURLProtocol.Handler) -> URLSession {
        BindingURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BindingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    nonisolated private static var noClaudeRefresh: ClaudeCodeCredentialReader.CLIRefresher {
        { _ in
            XCTFail("Unexpired fixture credentials must not run an installed CLI"); return .unavailable
        }
    }
    nonisolated private static func claudeIdentity(_ user: String) -> UsageAccountIdentity {
        .init(accountID: user, organizationID: "team", email: user + "@example.com")
    }
    nonisolated private static func codexIdentity(_ user: String) -> UsageAccountIdentity {
        .init(accountID: user + "@example.com", organizationID: "team", email: user + "@example.com")
    }
    nonisolated private static func claudeProfile(_ user: String) -> String {
        "{\"account\":{\"uuid\":\"\(user)\",\"email\":\"\(user)@example.com\"},\"organization\":{\"uuid\":\"team\"}}"
    }
    nonisolated private static var claudeUsage: String { #"{"five_hour":{"utilization":42,"resets_at":null}}"# }
    nonisolated private static func response(_ request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }
    nonisolated private static func codexQuota(email: String, workspace: String) -> CodexOwnedRateLimits {
        .init(
            email: email, accountID: workspace,
            quota: .init(value: [
                "accountId": workspace,
                "rateLimits": ["primary": ["usedPercent": 42, "windowDurationMins": 300, "resetsAt": 1_790_000_000]],
            ]))
    }
}

private nonisolated final class CreditFixtureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()

    var now: Date { lock.withLock { date } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }
}

private actor BindingOAuthReader: ClaudeOAuthCredentialReading {
    func readAccessToken() async throws -> String? { nil }
    func refreshCredentialInventoryWithoutUI() async throws -> ClaudeOAuthCredentialInventoryRefresh {
        .init(accessToken: nil, credentialChanged: false)
    }
    func forceRefreshAccessToken() async throws -> String? { nil }
    func invalidateCache() async {}
    func importActiveCLICredential() async -> ClaudeOAuthCredentialImportResult { .notFound }
}

private nonisolated struct BindingAccountFixture: Sendable {
    let root: URL
    var claudeSlot: ClaudeCodeLoginSlot { .folderSlot(root.appendingPathComponent("claude"), home: root) }
    var codexHome: URL { root.appendingPathComponent("codex") }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("UsageBinding-\(UUID().uuidString)")
        for path in [root.appendingPathComponent("claude"), root.appendingPathComponent("codex")] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
    }
    func writeClaude(token: String, expiresAt: Date? = nil) throws {
        var oauth: [String: Any] = ["accessToken": token]
        if let expiresAt { oauth["expiresAt"] = Int(expiresAt.timeIntervalSince1970 * 1_000) }
        try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
            .write(to: claudeSlot.credentialFiles[0], options: .atomic)
    }
    func writeCodex(email: String?, token: String = "fixture") throws {
        let claims = try JSONSerialization.data(withJSONObject: email.map { ["email": $0] } ?? [:])
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        try JSONSerialization.data(withJSONObject: [
            "tokens": [
                "account_id": "team", "access_token": token, "id_token": "header." + claims + ".signature",
            ]
        ]).write(to: CodexHomeAccount.authFile(in: codexHome), options: .atomic)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private nonisolated struct BindingCodexOwner: CodexOwnedRateLimitsReading {
    let read: @Sendable (URL, String, CodexRequestBudget) async throws -> CodexOwnedRateLimits
    init(_ read: @escaping @Sendable (URL, String, CodexRequestBudget) async throws -> CodexOwnedRateLimits) {
        self.read = read
    }
    func readOwnedRateLimits(sourceURL: URL, expectedAccountID: String, budget: CodexRequestBudget) async throws
        -> CodexOwnedRateLimits
    {
        try await read(sourceURL, expectedAccountID, budget)
    }
}

private nonisolated struct BindingEmptyVault: ClaudeSessionKeyVault {
    func saveString(_ value: String, account: String) throws {}
    func loadString(account: String) throws -> String? { nil }
    func delete(account: String) throws {}
}

private nonisolated final class BindingRequestCounter: @unchecked Sendable {
    private let countLock = NSLock()
    private var value = 0
    var count: Int { countLock.withLock { value } }
    func increment() { countLock.withLock { value += 1 } }
}

private final class BindingURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)
    private static let handlerState = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    static var handler: Handler? {
        get { handlerState.withLock { $0 } }
        set { handlerState.withLock { $0 = newValue } }
    }
    private let loading = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { return }
        let request = request
        let task = Task {
            do {
                let (response, data) = try await handler(request)
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        loading.withLock { $0 = task }
    }
    override func stopLoading() {
        loading.withLock {
            $0?.cancel(); $0 = nil
        }
    }
}
