import AppKit
import XCTest
@testable import ClaudeUsage

@MainActor
final class RuntimeOwnershipReviewTests: XCTestCase {
    private func codex(_ email: String?, workspace: String?) throws -> CodexUsageSnapshot {
        let claims = try JSONSerialization.data(withJSONObject: email.map { ["email": $0] } ?? [:])
        let jwt = "header.\(claims.base64EncodedString()).signature"
        let usage = try JSONDecoder().decode(CodexUsageResponse.self, from: Data("{}".utf8))
        return CodexUsageSnapshot(
            usage: usage,
            credential: .init(
                token: .init(accessToken: "fixture", idToken: jwt, accountID: workspace),
                generation: UUID(), sourceURL: URL(fileURLWithPath: "/fixture/.codex/auth.json")))
    }

    func testResetCreditsAreOwnedByValidatedUserAndWorkspaceRatherThanDiscovery() throws {
        let suite = "RuntimeOwnershipReviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = CodexUsageAccountProvider.runtimeAccount(for: try codex("a@example.com", workspace: "team"))
        let b = CodexUsageAccountProvider.runtimeAccount(for: try codex("b@example.com", workspace: "team"))
        let aKey = try XCTUnwrap(RuntimeProviderFetchMetadata(account: a).resetCreditAccountKey(for: .codex))
        let bKey = try XCTUnwrap(RuntimeProviderFetchMetadata(account: b).resetCreditAccountKey(for: .codex))
        XCTAssertNotEqual(aKey, bKey)
        XCTAssertEqual(aKey, "codex:a@example.com|team")
        ResetCreditSeenStore.observe(summary: nil, count: 1, accountKey: aKey, defaults: defaults)
        ResetCreditSeenStore.observe(summary: nil, count: 3, accountKey: bKey, defaults: defaults)
        XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: aKey, defaults: defaults))
        XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: bKey, defaults: defaults))
        ResetCreditSeenStore.observe(summary: nil, count: 2, accountKey: aKey, defaults: defaults)
        XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: aKey, defaults: defaults))
        XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: bKey, defaults: defaults))
    }

    func testMissingUserOrWorkspaceDoesNotMakeResetCreditOwner() throws {
        for (email, workspace) in [(nil, "team"), ("a@example.com", nil)] {
            let candidate = CodexUsageAccountProvider.runtimeAccount(for: try codex(email, workspace: workspace))
            XCTAssertNil(RuntimeProviderFetchMetadata(account: candidate).resetCreditAccountKey(for: .codex))
        }
    }

    func testClaudeAndCodexMenuBarAccessibilityIncludesBothServicesAndResetCredits() throws {
        let config = ProviderMenuBarDisplayConfig(
            kind: .claude, showIcon: false, style: .batteryBar, percentageDisplay: .none,
            showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
            circularDisplayMode: .usage, iconMetric: .fiveHour)
        let claude = MenuBarStatusComposer.claudeSnapshot(
            config: config, usage: .init(fiveHour: .init(utilization: 42, resetsAt: nil), sevenDay: nil),
            error: nil, hasAuthError: false, hasCredential: true, secondaryColor: .secondaryLabelColor,
            icon: nil, renderImages: false
        ).withResetCreditBadge(.init(count: 2, tone: .new))
        let codex = MenuBarStatusComposer.codexSnapshot(
            config: .init(
                kind: .codex, showIcon: false, style: .batteryBar, percentageDisplay: .none,
                showBatteryPercent: false, resetTimeDisplay: .none, timeFormat: .h24,
                circularDisplayMode: .usage, iconMetric: .fiveHour),
            usage: try codex("b@example.com", workspace: "team").usage,
            error: nil, hasAuthError: false, isAuthenticated: true,
            secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false)
        let content = MenuBarStatusComposer.multipleProviderContent(
            snapshots: [claude, codex], secondaryColor: .secondaryLabelColor,
            appearance: try XCTUnwrap(NSAppearance(named: .aqua)))
        XCTAssertTrue(content.accessibilityLabel?.contains("Claude") == true)
        XCTAssertTrue(content.accessibilityLabel?.contains("Codex") == true)
        XCTAssertTrue(content.accessibilityValue?.contains("42%") == true)
        XCTAssertTrue(content.accessibilityValue?.contains("신규 초기화권 2개") == true)
        XCTAssertNotNil(codex.accessibilityValue)
    }

    func testAntigravityTypedQuotaDrivesLowLimitRefreshAndResetFollowUp() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(300)
        let quota = AntigravityQuotaSnapshot(
            identity: nil, plan: nil,
            lanes: [
                .init(
                    id: .geminiWeekly, upstreamGroupID: "gemini", upstreamBucketID: "weekly",
                    scope: .gemini, cadence: .weekly, remainingFraction: 0.05,
                    resetAt: reset, resetDescription: nil, availability: .available)
            ], decodeIssues: [],
            provenance: AntigravityQuotaProvenance(transport: .cliUsageReport, accountIdentity: nil), fetchedAt: now)
        for state in [
            AntigravityPresentationState.ready(quota), .partial(quota, issues: []), .refreshing(previous: quota),
        ] {
            let snapshot = AntigravityRuntimeSnapshot(
                readiness: .ready, settings: nil, presentationState: state,
                quotaPresentation: .unavailable(.disabled),
                managedRuntimeAvailability: .unavailable(reason: .executableNotFound),
                lastAttemptAt: now, lastSuccessfulAt: now)
            XCTAssertEqual(snapshot.adaptiveUsageLimits.first?.usedPercentage, 95)
            XCTAssertEqual(
                AdaptiveRefreshPolicy.interval(
                    .init(
                        now: now, isPopoverOpen: false, lastPopoverOpenedAt: nil, lastActivityAt: nil,
                        hasLowRemainingLimit: snapshot.adaptiveUsageLimits.contains { ($0.usedPercentage ?? 0) >= 90 })),
                120)
            XCTAssertEqual(
                AdaptiveRefreshPolicy.nextResetFollowUp(
                    resetDates: snapshot.adaptiveUsageLimits.compactMap(\.resetAt), now: now),
                reset.addingTimeInterval(5))
        }
    }
}

extension RuntimeOwnershipReviewTests {
    func testSelectedRowUsesOwnedRuntimeSnapshotInsteadOfComparisonObservation() async throws {
        let suite = "RuntimeOwnershipReviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web-team", .web)], menuBarTarget: "cli")
        provider.identities = [
            "cli": .init(accountID: "me", organizationID: "personal"),
            "web-team": .init(accountID: "me", organizationID: "team"),
        ]
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { $0 == .claude })
        await controller.discoverAndWait()
        let personal = try XCTUnwrap(controller.comparisonAccounts(for: .claude).first(where: \.isDefaultLogin))
        let team = try XCTUnwrap(controller.comparisonAccounts(for: .claude).first { $0.id != personal.id })
        let owner = UsageAccountCandidate(source: try XCTUnwrap(personal.sources.first), identity: personal.identity)
        let other = UsageAccountCandidate(source: try XCTUnwrap(team.sources.first), identity: team.identity)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let cached = ClaudeUsageResponse(
            fiveHour: .init(utilization: 97, resetsAt: "2033-05-18T04:00:00Z"), sevenDay: nil)
        let current = ClaudeUsageResponse(
            fiveHour: .init(utilization: 92, resetsAt: "2033-05-18T04:14:00Z"), sevenDay: nil)
        controller.rememberRuntimeUsage(
            .init(claude: cached), account: owner, for: .claude, now: now, payload: .claude(cached))
        controller.bindRuntimeAccount(other, for: .claude)
        XCTAssertTrue(controller.isMenuBarSelected(personal))
        XCTAssertFalse(controller.isRuntime(personal))
        let presenter = ClaudeUsageAccountProvider(store: .init(defaults: defaults, postsNotifications: false))
        func row(owner: UsageAccountCandidate?) throws -> PopoverAccountRowData {
            let snapshot = RuntimeProviderSnapshot(
                service: .claude, payload: .claude(current), lastUpdated: now,
                credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false,
                lastSuccessfulMetadata: owner.map { .init(account: $0) })
            return try XCTUnwrap(
                controller.comparisonPresentation(
                    provider: presenter, runtime: snapshot, basis: .remaining, now: now
                ).rows.first { $0.id == personal.id })
        }
        let selected = try row(owner: owner)
        XCTAssertEqual(selected.usage?.fiveHour?.usedPercent, 92)
        guard case .claude(let payload) = selected.displayPayload else { return XCTFail("Missing runtime payload") }
        XCTAssertEqual(payload.fiveHour?.resetsAt, "2033-05-18T04:14:00Z")
        for unmatchedOwner in [other, nil] as [UsageAccountCandidate?] {
            let unmatched = try row(owner: unmatchedOwner)
            XCTAssertEqual(unmatched.usage?.fiveHour?.usedPercent, 97)
            guard case .claude(let payload) = unmatched.displayPayload else { return XCTFail("Missing own cache") }
            XCTAssertEqual(payload.fiveHour?.resetsAt, "2033-05-18T04:00:00Z")
        }
    }

    func testGroupedClaudeModelsAndSupplementalOverageUseTheObservedOrganization() async throws {
        let suite = "RuntimeOwnershipReviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web-team", .web), ("web-other", .web)],
            menuBarTarget: "cli")
        provider.identities = [
            "cli": .init(accountID: "me", organizationID: "personal", email: "me@example.com"),
            "web-team": .init(accountID: "me", organizationID: "team", email: "me@example.com"),
            "web-other": .init(accountID: "other", organizationID: "other", email: "other@example.com"),
        ]
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { $0 == .claude })
        await controller.discoverAndWait()
        let accounts = controller.comparisonAccounts(for: .claude)
        let personal = try XCTUnwrap(accounts.first(where: \.isDefaultLogin))
        let team = try XCTUnwrap(accounts.first { $0.identity.organizationID == "team" })
        let unrelated = try XCTUnwrap(accounts.first { $0.identity.organizationID == "other" })
        let personalOwner = UsageAccountCandidate(
            source: try XCTUnwrap(personal.sources.first), identity: personal.identity)
        let teamOwner = UsageAccountCandidate(source: try XCTUnwrap(team.sources.first), identity: team.identity)
        let unrelatedOwner = UsageAccountCandidate(
            source: try XCTUnwrap(unrelated.sources.first), identity: unrelated.identity)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let teamFetchedAt = now.addingTimeInterval(-10)
        func overage(usedCents: Double) -> OverageSpendLimitResponse {
            .init(
                monthlyCreditLimitCents: 2_000, usedCreditsCents: usedCents, isEnabled: true,
                outOfCredits: false, currency: "USD", decimalPlaces: 2)
        }
        let personalUsage = ClaudeUsageResponse(
            fiveHour: nil, sevenDay: nil, sevenDaySonnet: .init(utilization: 12, resetsAt: nil),
            extraUsage: overage(usedCents: 200))
        let teamUsage = ClaudeUsageResponse(
            fiveHour: nil, sevenDay: nil,
            scopedLimits: [.init(kind: "weekly_scoped", percent: 43, modelID: "fable", modelName: "Fable")],
            extraUsage: overage(usedCents: 500))
        let unrelatedUsage = ClaudeUsageResponse(fiveHour: nil, sevenDay: nil)
        for (owner, usage, fetchedAt) in [
            (personalOwner, personalUsage, now), (teamOwner, teamUsage, teamFetchedAt),
            (unrelatedOwner, unrelatedUsage, now),
        ] {
            controller.rememberRuntimeUsage(
                .init(claude: usage), account: owner, for: .claude, now: fetchedAt, payload: .claude(usage))
        }
        let runtime = RuntimeProviderSnapshot(
            service: .claude, payload: .claude(personalUsage), lastUpdated: now,
            credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false,
            lastSuccessfulMetadata: .init(account: personalOwner), claudeOverage: overage(usedCents: 100),
            claudeOverageUpdatedAt: now)
        let presenter = ClaudeUsageAccountProvider(store: .init(defaults: defaults, postsNotifications: false))
        func comparison(at date: Date) -> [PopoverAccountRowData] {
            controller.comparisonPresentation(provider: presenter, runtime: runtime, basis: .remaining, now: date).rows
        }
        let before = comparison(at: now)
        XCTAssertEqual(before.first { $0.id == personal.id }?.claudeOverage?.usedCredits, 1)
        let teamRow = try XCTUnwrap(before.first { $0.id == team.id })
        guard case .claude(let ownUsage) = teamRow.displayPayload else { return XCTFail("Missing team payload") }
        XCTAssertEqual(ownUsage.modelWeeklyWindows.map(\.modelName), ["Fable"])
        XCTAssertEqual(teamRow.claudeOverage?.usedCredits, 5)
        XCTAssertEqual(teamRow.claudeOverageUpdatedAt, teamFetchedAt)
        XCTAssertFalse(teamRow.claudeOverageIsStale)
        let unrelatedRow = try XCTUnwrap(before.first { $0.id == unrelated.id })
        XCTAssertNotNil(unrelatedRow.displayPayload)
        XCTAssertNil(unrelatedRow.claudeOverage)
        XCTAssertNil(unrelatedRow.claudeOverageUpdatedAt)

        controller.selectMenuBarAccount(team.id, for: .claude)
        let cacheExpiration = teamFetchedAt.addingTimeInterval(UsageAccountsController.refreshInterval)
        let after = comparison(at: cacheExpiration)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertEqual(after.first { $0.id == personal.id }?.claudeOverage?.usedCredits, 2)
        let staleTeam = try XCTUnwrap(after.first { $0.id == team.id })
        XCTAssertEqual(staleTeam.claudeOverage?.usedCredits, 5)
        XCTAssertEqual(staleTeam.claudeOverageUpdatedAt, teamFetchedAt)
        XCTAssertTrue(staleTeam.claudeOverageIsStale)
        XCTAssertNil(after.first { $0.id == unrelated.id }?.claudeOverage)
    }

    func testGroupedCodexPayloadsStayWithTheirWorkspacesWhileSelectionChanges() async throws {
        let suite = "RuntimeOwnershipReviewTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("work", .directory), ("other", .directory)])
        let email = "me@example.com"
        provider.identities = [
            "live": .init(accountID: email, organizationID: "personal", email: email),
            "work": .init(accountID: email, organizationID: "work", email: email),
            "other": .init(accountID: "other@example.com", organizationID: "other", email: "other@example.com"),
        ]
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { $0 == .codex })
        await controller.discoverAndWait()
        let accounts = controller.comparisonAccounts(for: .codex)
        let personal = try XCTUnwrap(accounts.first(where: \.isDefaultLogin))
        let work = try XCTUnwrap(accounts.first { $0.identity.organizationID == "work" })
        let other = try XCTUnwrap(accounts.first { $0.identity.organizationID == "other" })
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let candidates = try [personal, work].map { account in
            UsageAccountCandidate(source: try XCTUnwrap(account.sources.first), identity: account.identity)
        }
        func usage(for workspace: String) throws -> CodexUsageResponse {
            try JSONDecoder().decode(CodexUsageResponse.self, from: Data("{\"account_id\":\"\(workspace)\"}".utf8))
        }
        let personalUsage = try usage(for: "personal")
        let workUsage = try usage(for: "work")
        for (owner, payload) in zip(candidates, [personalUsage, workUsage]) {
            controller.rememberRuntimeUsage(
                .init(codex: payload), account: owner, for: .codex, now: now, payload: .codex(payload))
        }
        controller.rename(work, to: "업무")
        let runtime = RuntimeProviderSnapshot(
            service: .codex, payload: .codex(personalUsage), lastUpdated: now,
            credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false,
            lastSuccessfulMetadata: .init(account: candidates[0]))
        let presenter = CodexUsageAccountProvider()
        func comparison(at date: Date) -> [PopoverAccountRowData] {
            controller.comparisonPresentation(provider: presenter, runtime: runtime, basis: .remaining, now: date).rows
        }
        XCTAssertTrue(comparison(at: now).first { $0.id == personal.id }?.isRuntime == true)
        controller.selectMenuBarAccount(work.id, for: .codex)
        let rows = comparison(at: now)
        XCTAssertEqual(rows.map(\.id), accounts.map(\.id))
        XCTAssertFalse(rows.contains(where: \.isRuntime))
        XCTAssertEqual(rows.first { $0.id == work.id }?.name, "업무")
        for account in [personal, work] {
            let row = try XCTUnwrap(rows.first { $0.id == account.id })
            guard case .codex(let payload) = row.displayPayload else { return XCTFail("Missing owned payload") }
            XCTAssertEqual(payload.accountID, account.identity.organizationID)
        }
        XCTAssertNil(rows.first { $0.id == other.id }?.displayPayload)
        let expired = comparison(at: now.addingTimeInterval(UsageAccountsController.refreshInterval))
        let stale = try XCTUnwrap(expired.first { $0.id == work.id })
        XCTAssertEqual(stale.status, .stale)
        XCTAssertNotNil(stale.displayPayload)
        XCTAssertNil(stale.resetCreditReceipt)
        XCTAssertNil(stale.quota(weekly: false))
    }

    func testClaudeWebIdentityMustMatchLoginReferenceAndResolvedOrganization() {
        let known = UsageAccountIdentity(accountID: "user", organizationID: "team", email: "a@example.com")
        let provenance = ClaudeFetchProvenance(source: .webSession, accountID: "web-a", attemptedSources: [.webSession])
        let matched = ClaudeUsageAccountProvider.runtimeAccount(
            provenance: provenance, validatedIdentity: nil, resolvedOrganizationID: "team",
            knownIdentities: ["web-a": known])
        XCTAssertEqual(matched?.identity.mergeKey, "user|team")
        let changedOrganization = ClaudeUsageAccountProvider.runtimeAccount(
            provenance: provenance, validatedIdentity: nil, resolvedOrganizationID: "other",
            knownIdentities: ["web-a": known])
        XCTAssertNil(changedOrganization?.identity.mergeKey)
        let changedLogin = ClaudeUsageAccountProvider.runtimeAccount(
            provenance: .init(source: .webSession, accountID: "web-b", attemptedSources: [.webSession]),
            validatedIdentity: nil, resolvedOrganizationID: "team", knownIdentities: ["web-a": known])
        XCTAssertNil(changedLogin?.identity.mergeKey)
    }

    func testOrganizationPreviewKeepsCurrencyAndMinorUnitPrecision() {
        let overage = OverageSpendLimitResponse(
            monthlyCreditLimitCents: 2000, usedCreditsCents: 1150, isEnabled: true,
            outOfCredits: false, currency: "KWD", decimalPlaces: 3)
        let preview = ClaudeAPIService.OrganizationPreview(
            organization: .init(id: "team", name: "Team"), fiveHourPercentage: nil,
            weeklyPercentage: nil, overage: overage, usageErrorMessage: nil)
        XCTAssertEqual(preview.overage?.currency, "KWD")
        XCTAssertEqual(preview.overage?.usedCredits, 1.15)
        XCTAssertEqual(preview.overage?.formattedUsedCredits, overage.formattedUsedCredits)
        XCTAssertFalse(preview.overage?.formattedUsedCredits.contains("$") == true)
        XCTAssertEqual(preview.overage?.decimalPlaces, 3)
    }
}

extension RuntimeOwnershipReviewTests {
    func testRecoverableAndDefinitiveFailureBothMarkRetainedRuntimeQuotaAsPreviousData() {
        for error in [APIError.networkError("fixture"), .parseError] {
            let snapshot = RuntimeProviderSnapshot(
                service: .claude,
                payload: .claude(.init(fiveHour: .init(utilization: 20, resetsAt: nil), sevenDay: nil)),
                error: error, lastUpdated: Date(), credentialState: .usable,
                isDetected: true, canAttemptRefresh: true, hasAuthError: false,
                consecutiveFailures: StaleDataPolicy.consecutiveFailures)
            XCTAssertEqual(snapshot.freshness, .stale)
            XCTAssertEqual(snapshot.accountRowStatus(hasUsage: true), .stale)
            XCTAssertEqual(snapshot.claudeUsage?.fiveHour?.utilization, 20)
            let row = PopoverAccountRowData(
                id: "runtime", service: .claude, name: "fixture",
                status: snapshot.accountRowStatus(hasUsage: true),
                usage: .init(fiveHour: .init(usedPercent: 20, resetsAt: nil)), fetchedAt: snapshot.lastUpdated,
                isRuntime: true, basis: .used)
            XCTAssertEqual(
                OtherAccountStatusPresentation(status: row.status, fetchedAt: row.fetchedAt).stateLabel,
                UsageStatusLabel.previousValue)
        }
    }
}

extension RuntimeOwnershipReviewTests {
    func testVerifiedWebSessionUsesSameRecordOwnerForResetAndAlertsBeforeCloudUUIDIsKnown() {
        let metadata = fixtureClaudeMetadata(accountID: "web-session", organizationID: "team")
        XCTAssertEqual(metadata.resetCreditAccountKey(for: .claude), "claude:web:web-session|team")
        XCTAssertEqual(metadata.notificationAccountKey(for: .claude), metadata.resetCreditAccountKey(for: .claude))
        let known = RuntimeProviderFetchMetadata(
            accountID: "web-session",
            account: .init(
                source: .init(role: .web, reference: "web-session"),
                identity: .init(accountID: "user", organizationID: "team")))
        XCTAssertEqual(known.resetCreditAccountKey(for: .claude), "claude:user|team")
        XCTAssertEqual(
            known.supplementalAccountKey, metadata.supplementalAccountKey,
            "UUID가 확인돼도 같은 세션/조직의 돈 이력과 주기는 유지합니다")
    }
}
