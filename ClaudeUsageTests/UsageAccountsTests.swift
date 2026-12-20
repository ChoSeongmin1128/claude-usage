import Darwin
import SwiftUI
import XCTest
@testable import ClaudeUsage

final class AccountOrderDragTests: XCTestCase {
    private let frames: [String: CGRect] = [
        "a": CGRect(x: 0, y: 0, width: 200, height: 40),
        "b": CGRect(x: 0, y: 50, width: 200, height: 80),
        "c": CGRect(x: 0, y: 140, width: 200, height: 60),
    ]

    func testDraggingDownMakesRoomOnlyAfterCrossingTheSiblingCenter() {
        var drag = AccountOrderDrag(
            id: "a", originalIDs: ["a", "b", "c"], sourceFrame: frames["a"]!, targetFrames: frames, startY: 10)

        drag.update(at: 79, isInside: true)
        XCTAssertEqual(drag.displayedIDs, ["a", "b", "c"])
        XCTAssertNil(drag.destination)
        XCTAssertEqual(drag.offset(for: "b", gap: 10), 0)

        drag.update(at: 80, isInside: true)
        XCTAssertEqual(drag.centerY, 90)
        XCTAssertEqual(drag.displayedIDs, ["b", "a", "c"])
        XCTAssertEqual(drag.destination?.targetID, "b")
        XCTAssertEqual(drag.destination?.after, true)
        XCTAssertEqual(drag.offset(for: "b", gap: 10), -50)
        XCTAssertEqual(drag.offset(for: "c", gap: 10), 0)

        drag.update(at: 165, isInside: true)
        XCTAssertEqual(drag.displayedIDs, ["b", "c", "a"])
        XCTAssertEqual(drag.destination?.targetID, "c")
        XCTAssertEqual(drag.offset(for: "c", gap: 10), -50)
    }

    func testDraggingUpAndLeavingTheListRestoresTheOriginalRows() {
        var drag = AccountOrderDrag(
            id: "c", originalIDs: ["a", "b", "c"], sourceFrame: frames["c"]!, targetFrames: frames, startY: 150)

        drag.update(at: 55, isInside: true)
        XCTAssertEqual(drag.displayedIDs, ["a", "c", "b"])
        XCTAssertEqual(drag.destination?.targetID, "b")
        XCTAssertEqual(drag.destination?.after, false)
        XCTAssertEqual(drag.offset(for: "b", gap: 10), 70)

        drag.update(at: 55, isInside: false)
        XCTAssertEqual(drag.displayedIDs, ["a", "b", "c"])
        XCTAssertNil(drag.destination)
        XCTAssertEqual(drag.offset(for: "b", gap: 10), 0)
    }
}

final class UsageAccountsTests: XCTestCase {
    private func candidate(
        _ role: UsageAccountSource.Role, _ ref: String, account: String?, org: String?, email: String?
    ) -> UsageAccountCandidate {
        UsageAccountCandidate(
            source: .init(role: role, reference: ref),
            identity: .init(accountID: account, organizationID: org, email: email))
    }

    private func account(_ id: String, service: PopoverService = .claude, role: UsageAccountSource.Role = .web)
        -> UsageAccount
    {
        UsageAccount(id: id, service: service, identity: .init(), sources: [.init(role: role, reference: id)])
    }

    func testSameAccountAndOrganizationMergeIntoOneRowKeyedByAccount() {
        let accounts = UsageAccount.merge(
            [
                candidate(.defaultLogin, "/home/.claude", account: "a", org: "team", email: "work@example.com"),
                candidate(.web, "web-1", account: "a", org: "team", email: nil),
                candidate(.web, "web-2", account: "a", org: "personal", email: "work@example.com"),
                candidate(.web, "web-3", account: nil, org: nil, email: "work@example.com"),
            ], service: .claude)

        XCTAssertEqual(accounts.count, 3)
        XCTAssertEqual(accounts[0].roles, [.defaultLogin, .web])
        XCTAssertEqual(accounts[0].id, "claude:a|team", "계정이 확인되면 기본 로그인을 전환해도 id가 계정을 따라갑니다")
        XCTAssertEqual(accounts[2].id, "claude:web:web-3", "확인하지 못한 계정만 출처 기준입니다")
    }

    func testPinnedAccountIsPerServiceAndComesFirst() {
        let a = account("a"), b = account("b"), c = account("c", service: .codex)
        var preferences = UsageAccountPreferences()
        preferences.remember([a, b, c])
        XCTAssertEqual(preferences.ordered([a, b], service: .claude).map(\.id), ["a", "b"])
        preferences[.claude].pinnedTop = "b"
        preferences[.codex].pinnedTop = "c"
        XCTAssertEqual(preferences.ordered([a, b], service: .claude).map(\.id), ["b", "a"])
        XCTAssertEqual(preferences[.claude].pinnedTop, "b", "다른 서비스 고정이 Claude 고정을 풀지 않습니다")
    }

    func testRememberIgnoresDuplicatesAndOrderingSurvivesDuplicateSavedIDs() throws {
        let saved = #"{"order":["a","a","b"]}"#
        var preferences = try JSONDecoder().decode(UsageAccountPreferences.self, from: Data(saved.utf8))
        preferences.remember([account("b"), account("c")])
        XCTAssertEqual(preferences.order, ["a", "a", "b", "c"])
        XCTAssertEqual(preferences.ordered([account("c"), account("a")], service: .claude).map(\.id), ["a", "c"])
    }

    func testDisplayOrderFollowsAccountIdentityUpgradeWithoutDuplicateRows() {
        var preferences = UsageAccountPreferences()
        preferences[.claude].displayOrder = ["unverified", "personal", "verified"]
        preferences[.codex].displayOrder = ["work"]

        let merged = preferences.mergingAccountID(
            from: "unverified", into: "verified", service: .claude, inheritVisibility: true, keepVisible: false)

        XCTAssertEqual(merged[.claude].displayOrder, ["verified", "personal"])
        XCTAssertEqual(merged[.codex].displayOrder, ["work"])
    }

    func testPickSelectionDefaultsToFirstTwoAndRemembersChoicePerService() {
        let accounts = ["live", "a", "b"].map { account($0, service: .codex, role: .directory) }
        var preferences = UsageAccountPreferences()
        XCTAssertEqual(preferences.selection(for: .codex, visible: accounts), ["live", "a"])
        preferences[.codex].selected = ["b", "gone"]
        XCTAssertEqual(preferences.selection(for: .codex, visible: accounts), ["b"])
    }

    func testDisplayNameAddsOrganizationOnlyForSharedEmail() {
        let team = UsageAccount(
            id: "1", service: .claude,
            identity: .init(accountID: "a", organizationID: "t", email: "me@example.com", organizationName: "Acme"),
            sources: [])
        let personal = UsageAccount(
            id: "2", service: .claude,
            identity: .init(accountID: "a", organizationID: "p", email: "me@example.com", organizationName: "개인"),
            sources: [])
        let other = UsageAccount(
            id: "3", service: .claude, identity: .init(email: "you@example.com", organizationName: "Acme"), sources: [])
        var preferences = UsageAccountPreferences()
        let all = [team, personal, other]

        XCTAssertEqual(preferences.displayName(for: team, among: all), "me@example.com (Acme)")
        XCTAssertEqual(preferences.displayName(for: other, among: all), "you@example.com")
        preferences.aliases["3"] = "회사"
        XCTAssertEqual(preferences.displayName(for: other, among: all), "회사")
    }

    func testUnnamedWorkspacesWithMatchingIDSuffixRemainDistinguishable() {
        let accounts = ["work-abc123", "personal-abc123"].map { id in
            UsageAccount(
                id: id, service: .codex,
                identity: .init(organizationID: id, email: "me@example.com"), sources: [])
        }
        let labels = accounts.map { UsageAccountPreferences().displayName(for: $0, among: accounts) }
        XCTAssertEqual(labels, ["me@example.com (work-abc123)", "me@example.com (personal-abc123)"])
    }

    func testOrganizationTableGroupsClaudeByOwnerAndOnlyUsesVerifiedUnambiguousEmails() throws {
        let email = "person@example.com"
        func row(_ id: String, owner: String?, org: String?) -> UsageAccount {
            UsageAccount(
                id: id, service: .claude,
                identity: .init(accountID: owner, organizationID: org, email: email, organizationName: "Team"),
                sources: [.init(role: .web, reference: id)])
        }
        let a = row("primary", owner: "owner-1", org: "first-abc123")
        let b = row("work", owner: "owner-1", org: "other-abc123")
        let unknown = row("unconfirmed", owner: nil, org: nil)
        let another = row("different", owner: "owner-2", org: "first-abc123")
        let labels = UsageAccountTableLabel.labels(for: [a, b, unknown], aliases: [:], verifiedEmailRows: [])
        XCTAssertEqual(labels[a.id]?.loginGroupID, labels[b.id]?.loginGroupID)
        XCTAssertNotEqual(labels[a.id]?.loginGroupID, labels[unknown.id]?.loginGroupID)
        XCTAssertEqual(labels[a.id]?.scopeName, "Team (first-abc123)")
        XCTAssertEqual(labels[b.id]?.scopeName, "Team (other-abc123)")
        let verified = UsageAccountTableLabel.labels(
            for: [a, b, unknown], aliases: [b.id: "회사"],
            verifiedEmailRows: [unknown.id])
        XCTAssertEqual(verified[a.id]?.loginGroupID, verified[unknown.id]?.loginGroupID)
        XCTAssertEqual(verified[b.id]?.scopeName, "회사")
        let ambiguous = UsageAccountTableLabel.labels(
            for: [a, another, unknown], aliases: [:], verifiedEmailRows: [unknown.id])
        XCTAssertEqual(Set(ambiguous.values.map(\.loginGroupID)).count, 3)
    }

    func testStatusSeparatesFirstFailureFromStaleValues() {
        var state = UsageAccountState()
        XCTAssertEqual(state.status(isArchived: false), .checking)
        state.consecutiveFailures = 1
        XCTAssertEqual(state.status(isArchived: false), .failed, "값을 한 번도 못 읽은 실패는 방금 확인한 것으로 보이면 안 됩니다")
        state.usage = UsageAccountUsage(fiveHour: .init(usedPercent: 20, resetsAt: nil))
        XCTAssertEqual(state.status(isArchived: false), .current)
        state.consecutiveFailures = StaleDataPolicy.consecutiveFailures
        XCTAssertEqual(state.status(isArchived: false), .stale)
        state.issue = .loginExpired
        XCTAssertEqual(state.status(isArchived: false), .loginExpired)
        XCTAssertEqual(state.status(isArchived: true), .archived)
    }

    func testOlderSavedPreferencesAndBrokenFieldsFallBackPerField() throws {
        let saved =
            #"{"aliases":{"a":"업무"},"hidden":["b"],"order":["a","b"],"popoverMode":"pick","multiAccountEnabled":true,"services":{"claude":{"popoverMode":"single","isMultiAccountEnabled":"yes","directories":["/x"]}}}"#
        let decoded = try JSONDecoder().decode(UsageAccountPreferences.self, from: Data(saved.utf8))

        XCTAssertEqual(decoded.aliases["a"], "업무")
        XCTAssertEqual(decoded.hidden, ["b"])
        XCTAssertEqual(decoded[.claude].popoverMode, .pick, "모르는 보기 값은 골라 보기로 읽습니다")
        XCTAssertFalse(decoded[.claude].isMultiAccountEnabled, "모양이 다른 값은 기본값입니다")
        XCTAssertEqual(decoded[.claude].directories, ["/x"])
        XCTAssertFalse(decoded[.codex].isMultiAccountEnabled, "기본은 단일 계정입니다")
    }

    func testIdentityMatchesByAccountOrEmail() {
        let a = UsageAccountIdentity(accountID: "1", organizationID: "o", email: "A@example.com")
        XCTAssertTrue(a.isSameAccount(as: .init(accountID: "1", organizationID: "o")))
        XCTAssertFalse(a.isSameAccount(as: .init(accountID: "1", organizationID: "other", email: "a@example.com")))
        XCTAssertTrue(UsageAccountIdentity(email: "A@example.com").isSameAccount(as: .init(email: "a@example.com")))
    }

    func testUnconfirmedIdentityIsNeverKnownToDiffer() {
        let expected = UsageAccountIdentity(accountID: "1", organizationID: "o", email: "a@example.com")
        XCTAssertFalse(expected.isKnownDifferent(from: .init()))
        XCTAssertFalse(expected.isKnownDifferent(from: .init(accountID: "1")))
        XCTAssertFalse(expected.isKnownDifferent(from: .init(email: "A@example.com")))
        XCTAssertTrue(expected.isKnownDifferent(from: .init(email: "b@example.com")))
        XCTAssertTrue(expected.isKnownDifferent(from: .init(accountID: "2", organizationID: "o")))
    }

    func testUsageNormalizesClaudeAndCodexWindows() throws {
        let claude = try JSONDecoder().decode(
            ClaudeUsageResponse.self,
            from: Data(
                #"{"five_hour":{"utilization":40,"resets_at":"2026-10-04T10:00:00Z"},"seven_day":{"utilization":90,"resets_at":null}}"#
                    .utf8))
        let usage = UsageAccountUsage(claude: claude)
        XCTAssertEqual(usage.fiveHour?.usedPercent, 40)
        XCTAssertEqual(usage.fiveHour?.resetsAt, ISO8601DateFormatter().date(from: "2026-10-04T10:00:00Z"))
        XCTAssertEqual(usage.lowestRemainingPercent, 10)

        let codex = try CodexHomeAccount.usageResponse(fromAppServer: [
            "rateLimits": ["primary": ["usedPercent": 30, "windowDurationMins": 300, "resetsAt": 1_790_000_000]]
        ])
        XCTAssertEqual(UsageAccountUsage(codex: codex).fiveHour?.resetsAt, Date(timeIntervalSince1970: 1_790_000_000))
    }
}

@MainActor
final class MultiAccountPresentationTests: XCTestCase {
    private func row(
        _ id: String, runtime: Bool = false, five: Double = 20, status: UsageAccountState.Status = .current
    ) -> PopoverAccountRowData {
        PopoverAccountRowData(
            id: id, service: .claude, name: id, status: status,
            usage: UsageAccountUsage(
                fiveHour: .init(usedPercent: five, resetsAt: nil), weekly: .init(usedPercent: 30, resetsAt: nil)),
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), isRuntime: runtime, basis: .used)
    }

    private func withSettings(_ test: (AppSettings) throws -> Void) rethrows {
        let suite = "MultiAccountPresentationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try test(AppSettings(defaults: defaults, hasExistingAccountStorage: false))
    }

    private func groups(
        for rows: [PopoverAccountRowData], density: PopoverDensity = .standard, settings: AppSettings
    ) -> [PopoverAccountGroup] {
        let service = rows[0].service
        let model = PopoverViewModel()
        model.multiAccount[service] = .init(service: service, rows: rows)
        return model.displaySections(for: service, density: density, settings: settings).compactMap {
            guard case .accountGroup(let group) = $0.payload else { return nil }
            return group
        }
    }

    private func credits(in group: PopoverAccountGroup) -> PopoverResetCreditsSectionData? {
        group.sections.compactMap {
            guard case .resetCredits(let credits) = $0.payload else { return nil }
            return credits
        }.first
    }

    func testVerifiedClaudePayloadKeepsEachModelLimitAndRuntimeOverageWithItsOwner() throws {
        try withSettings { settings in
            let overage = OverageSpendLimitResponse(
                monthlyCreditLimitCents: 500, usedCreditsCents: 100, isEnabled: true,
                outOfCredits: false, currency: "USD")
            @MainActor func account(_ id: String, percent: Double, runtime: Bool) -> PopoverAccountRowData {
                var account = row(id, runtime: runtime)
                account.displayPayload = .claude(
                    .init(
                        fiveHour: .init(utilization: percent, resetsAt: nil), sevenDay: nil,
                        scopedLimits: [
                            .init(kind: "weekly_scoped", percent: percent, modelID: "fable", modelName: "Fable")
                        ]))
                account.claudeOverage = runtime ? overage : nil
                return account
            }
            for selectedID in ["live", "other"] {
                let rows = [
                    account("live", percent: 14, runtime: selectedID == "live"),
                    account("other", percent: 78, runtime: selectedID == "other"),
                ]
                let projected = groups(for: rows, settings: settings)
                XCTAssertEqual(projected.map(\.title), ["live", "other"])
                for (group, expected) in zip(projected, [14.0, 78.0]) {
                    let modelLimit = try XCTUnwrap(
                        group.sections.compactMap { section -> PopoverUsageSectionData? in
                            guard case .usage(let usage) = section.payload, usage.title.contains("Fable") else {
                                return nil
                            }
                            return usage
                        }.first)
                    XCTAssertEqual(modelLimit.percentage, expected)
                    XCTAssertEqual(group.sections.contains { $0.kind == .overage }, group.row.id == selectedID)
                }
            }
        }
    }

    func testCodexWorkspaceKeepsItsModelLimitAndCreditBalanceInBothViews() throws {
        let work = try JSONDecoder().decode(
            CodexUsageResponse.self,
            from: Data(
                """
                {"rate_limit":{"primary_window":{"used_percent":22,"limit_window_seconds":18000}},
                 "additional_rate_limits":[{"metered_feature":"spark","limit_name":"Spark",
                   "rate_limit":{"primary_window":{"used_percent":37,"limit_window_seconds":604800}}}],
                 "credits":{"has_credits":true,"unlimited":false,"balance":"18.50"}}
                """.utf8))
        let personal = try JSONDecoder().decode(
            CodexUsageResponse.self,
            from: Data(
                """
                {"rate_limit":{"primary_window":{"used_percent":6,"limit_window_seconds":18000}}}
                """.utf8))
        try withSettings { settings in
            let items = ["codexPrimary", "codexModelLimits", "codexCredits"].map {
                PopoverItemConfig(id: $0, visible: true)
            }
            settings.setPopoverItems(items, for: .codex)
            settings.setCompactPopoverItems(items, for: .codex)
            try settings.setDisplayItems(items, for: .codex, surface: .hover)
            for selected in ["work", "personal"] {
                let rows = [("work", work), ("personal", personal)].map { id, response in
                    var row = PopoverAccountRowData(
                        id: id, service: .codex, name: id, status: .current,
                        usage: .init(codex: response), fetchedAt: Date(), isRuntime: id == selected, basis: .used)
                    row.displayPayload = .codex(response)
                    return row
                }
                for density in [PopoverDensity.compact, .standard] {
                    let ids = PopoverViewModel.comparisonDisplayItemIDs(
                        for: .init(service: .codex, rows: rows), density: density, settings: settings)
                    for surface: ProviderDisplaySurface in [density.isCompact ? .compact : .standard, .hover] {
                        let editor = try XCTUnwrap(
                            CatalogDisplayAdapter.editorModel(
                                service: .codex, surface: surface, settings: settings, codexUsage: personal,
                                comparisonItemIDs: ids))
                        XCTAssertEqual(editor.items.contains { $0.id == "codexModelLimits" }, surface != .hover)
                        XCTAssertEqual(editor.items.contains { $0.id == "codexCredits" }, surface != .hover)
                    }
                    let displayed = groups(for: rows, density: density, settings: settings)
                    XCTAssertEqual(displayed.map(\.title), ["work", "personal"])
                    let workRows = try XCTUnwrap(displayed.first).sections
                    XCTAssertTrue(
                        workRows.contains { section in
                            if case .usage(let value) = section.payload {
                                return value.title.contains("Spark") && value.percentage == 37
                            }
                            return false
                        })
                    let balance = try XCTUnwrap(
                        workRows.compactMap { section -> Double? in
                            guard case .credits(let value) = section.payload else { return nil }
                            return value.credits.balance
                        }.first)
                    XCTAssertEqual(balance, 18.5)
                    XCTAssertEqual(displayed.last?.sections.filter { $0.kind == .usage }.map(\.id), ["codexPrimary"])
                    XCTAssertFalse(displayed.last?.sections.contains { $0.kind == .credits } ?? true)
                }
            }
        }
    }

    func testArchiveOnlyQuotaRemainsConfigurableWhenItIsDisplayed() {
        withSettings { settings in
            let archived = PopoverAccountRowData(
                id: "archived", service: .codex, name: "보관 계정", status: .archived,
                usage: .init(fiveHour: .init(usedPercent: 71, resetsAt: nil)),
                fetchedAt: Date(), isRuntime: false, basis: .used)
            let comparison = MultiAccountPresentation(service: .codex, rows: [archived])
            let supported = PopoverViewModel.comparisonDisplayItemIDs(
                for: comparison, density: .standard, settings: settings)
            XCTAssertTrue(supported.contains("codexPrimary"))
            XCTAssertFalse(supported.contains("codexModelLimits"))
        }
    }

    func testEachAccountKeepsItsCreditInventoryAndMissingDiffersFromVerifiedZero() throws {
        try withSettings { settings in
            var live = row("live", runtime: true)
            live.scopeName = "공용"
            live.email = "live@example.com"
            live.resetCreditSummary = .init(items: [], availableCount: 2)
            live.resetCreditIsNew = true
            live.resetCreditReceipt = .init(service: .claude, accountKey: live.id, revision: 2)

            var detailed = row("details", status: .stale)
            detailed.scopeName = "공용"
            detailed.email = "details@example.com"
            detailed.resetCreditSummary = .init(
                items: [.init(id: "grant", serverTitle: nil, scope: .fiveHourAndWeekly, expiresAt: nil)],
                availableCount: 1)
            var zero = row("zero")
            zero.resetCreditSummary = .init(items: [], availableCount: 0)
            let missing = row("missing", status: .failed)
            let projected = groups(for: [live, detailed, zero, missing], settings: settings)

            XCTAssertEqual(
                projected.map(\.title), ["공용 / live@example.com", "공용 / details@example.com", "zero", "missing"])
            let data = projected.map { credits(in: $0) }
            XCTAssertEqual(data.map { $0?.summary.availableCount }, [2, 1, 0, nil])
            XCTAssertEqual(data.map { $0?.receipt }, [live.resetCreditReceipt, nil, nil, nil])
            XCTAssertEqual(data[0]?.rows.first?.title, "초기화권 상세 미확인")
            XCTAssertEqual(data[1]?.rows.first?.expiryText, "만료 정보 없음")
            XCTAssertEqual(projected[1].row.fetchedAt, detailed.fetchedAt)
            XCTAssertEqual(projected[1].row.status, .stale)
            let unavailable = try XCTUnwrap(projected.last?.sections.first { $0.id == "claudeResetCredits" })
            guard case .status(let status) = unavailable.payload else { return XCTFail("Expected unavailable credit") }
            XCTAssertEqual(status.statusText, "미확인")
        }
    }

    func testAllUnknownCreditsKeepOneStatusPerOrganizationWhenOnlyCreditsAreVisible() {
        withSettings { settings in
            settings.setPopoverItems(
                ClaudeItemCatalog().defaultItems.map { .init(id: $0.id, visible: $0.id == "claudeResetCredits") },
                for: .claude)
            let rows = [row("first"), row("second")]
            let displayed = groups(for: rows, settings: settings)
            XCTAssertEqual(displayed.map(\.row.id), rows.map(\.id))
            for group in displayed {
                XCTAssertEqual(group.sections.map(\.id), ["claudeResetCredits"])
                guard case .status(let status) = group.sections.first?.payload else {
                    return XCTFail("Unknown credits should retain their own organization row")
                }
                XCTAssertEqual(status.statusText, "미확인")
            }
        }
    }

    func testCreditRowsFollowConfiguredOrderAndDensityForEitherMenuBarSelection() {
        withSettings { settings in
            settings.separateCompactConfig = true
            let items: [PopoverItemConfig] = [
                .init(id: "claudeResetCredits", visible: true), .init(id: "currentSession", visible: true),
                .init(id: "weeklyLimit", visible: false), .init(id: "modelUsage", visible: false),
                .init(id: "overageUsage", visible: false),
            ]
            settings.setPopoverItems(items, for: .claude)
            settings.setCompactPopoverItems(
                items.map { .init(id: $0.id, visible: $0.id == "currentSession") }, for: .claude)

            for selectedID in ["runtime", "other"] {
                var first = row("runtime", runtime: selectedID == "runtime")
                var second = row("other", runtime: selectedID == "other")
                first.resetCreditSummary = .init(items: [], availableCount: 8)
                second.resetCreditSummary = .init(items: [], availableCount: 3)
                let standard = groups(for: [first, second], settings: settings)
                XCTAssertEqual(
                    standard.map { $0.sections.map(\.id) },
                    Array(repeating: ["claudeResetCredits", "currentSession"], count: 2))
                XCTAssertEqual(standard.map { credits(in: $0)?.summary.availableCount }, [8, 3])
                let compact = groups(for: [first, second], density: .compact, settings: settings)
                XCTAssertEqual(compact.map { $0.sections.map(\.id) }, Array(repeating: ["currentSession"], count: 2))
            }
        }
    }

}

/// 서비스 종류와 관계없는 컨트롤러 규칙을 가짜 서비스로 확인한다.
@MainActor
final class UsageAccountsControllerTests: XCTestCase {
    private func controller(
        _ providers: [FakeAccountProvider], enabled: Set<PopoverService> = [.claude, .codex],
        automatic: @escaping () -> Bool = { true }, now: @escaping () -> Date = Date.init
    )
        -> UsageAccountsController
    {
        let suiteName = "UsageAccountsControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        return UsageAccountsController(
            providers: providers, defaults: defaults, isAutomaticRefreshEnabled: automatic, now: now,
            isServiceEnabled: { enabled.contains($0) })
    }

    func testClaudeCreditsKeepTheirObservationTimeAcrossScopesAndMissingFields() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        let person = UsageAccountIdentity(accountID: "a", organizationID: "personal", email: "a@example.com")
        var company = person
        company.organizationID = "company"
        provider.identities = ["cli": person, "web": company]
        let sut = controller([provider], automatic: { false })
        await sut.discoverAndWait()
        let personalRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == person })
        let companyRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == company })
        let personal = UsageAccountCandidate(source: try XCTUnwrap(personalRow.source(.defaultLogin)), identity: person)
        let team = UsageAccountCandidate(source: try XCTUnwrap(companyRow.source(.web)), identity: company)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func usage(_ count: Int?) -> RuntimeProviderPayload {
            .claude(
                .init(
                    fiveHour: .init(utilization: 20, resetsAt: nil), sevenDay: .init(utilization: 24, resetsAt: nil),
                    resetGrants: count.map { count in
                        .init(
                            eligible: true,
                            grants: [
                                .init(
                                    id: "grant", label: nil, resetsLeft: count, startsAt: nil, endsAt: nil, clears: [],
                                    paused: false)
                            ])
                    }))
        }
        XCTAssertNil(sut.claudeCreditReading(for: personalRow, now: now).current)
        XCTAssertNil(sut.claudeCreditReading(for: companyRow, now: now).historical)

        sut.recordClaudeCreditReading(personal, payload: usage(3), now: now)
        sut.recordClaudeCreditReading(team, payload: usage(2), now: now)
        sut.recordClaudeCreditReading(personal, payload: usage(nil), now: now.addingTimeInterval(20))
        sut.recordClaudeCreditReading(team, payload: nil, now: now.addingTimeInterval(30))
        sut.showInMenuBar(companyRow)
        sut.recordClaudeCreditReading(team, payload: usage(1), now: now.addingTimeInterval(40))
        sut.recordClaudeCreditReading(personal, payload: usage(4), now: now.addingTimeInterval(10))

        let last = sut.claudeCreditReading(for: personalRow, now: now.addingTimeInterval(45))
        XCTAssertNil(last.current)
        XCTAssertEqual(last.historical?.count, 3)
        XCTAssertEqual(last.historical?.observedAt, now)
        XCTAssertEqual(
            sut.claudeCreditReading(for: companyRow, now: now.addingTimeInterval(45)).current?.availableCount, 1)
        XCTAssertNil(sut.freshClaudeCredits(personal, fetchedAt: now))

        sut.recordClaudeCreditReading(personal, payload: usage(0), now: now.addingTimeInterval(50))
        let zero = sut.claudeCreditReading(for: personalRow, now: now.addingTimeInterval(52))
        XCTAssertEqual(zero.current?.availableCount, 0)
        XCTAssertNil(zero.historical)
        XCTAssertNil(sut.claudeCreditReceipt(for: personalRow, summary: zero.current))
    }

    func testManagedClaudeSelectionKeepsLegacyLoginAndUsesIndependentRetryScope() async throws {
        let suiteName = "managed-selection-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let path = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
        let user = UsageAccountIdentity(accountID: "a", organizationID: "personal", email: "a@example.com")
        var team = user
        team.organizationID = "company"
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web), (path, .directory)],
            menuBarTarget: "cli")
        provider.identities = ["cli": user, "web": team, path: team]
        var prefs = UsageAccountPreferences()
        prefs.managedClaudeLogins = [path: team]
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { _ in true })
        await controller.discoverAndWait()
        let company = try XCTUnwrap(controller.accounts[.claude]?.first { $0.identity == team })
        XCTAssertEqual(company.sources.count, 2)
        controller.recordServerRetry(600, for: .claudeWeb(reference: "web", organization: nil))
        controller.showInMenuBar(company)
        try await waitUntil { controller.states[company.id]?.fetchedAt != nil }
        XCTAssertEqual(provider.fetches, [path])
        XCTAssertEqual(provider.menuBarTarget, "cli")
        XCTAssertTrue(controller.isMenuBarSelected(company))

        controller.recordServerRetry(500, for: .claudeCode(source: path, identity: team))
        XCTAssertNotNil(controller.managedClaudeSnapshot()?.nextRefreshAllowedAt)
        XCTAssertNil(controller.refreshManagedClaudeSelection(force: true))
        let personal = try XCTUnwrap(controller.accounts[.claude]?.first { $0.isDefaultLogin })
        controller.showInMenuBar(personal)
        XCTAssertNil(controller.managedClaudeSnapshot())
        XCTAssertTrue(controller.isMenuBarSelected(personal))
    }

    func testConnectingTheSelectedLegacyOrganizationUsesTheNewManagedSlot() async throws {
        let path = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
        let owner = UsageAccountIdentity(accountID: "a", organizationID: "personal", email: "a@example.com")
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin)], menuBarTarget: "cli")
        provider.identities = ["cli": owner, path: owner]
        provider.displayPayload = .claude(.init(fiveHour: .init(utilization: 17, resetsAt: nil), sevenDay: nil))
        let sut = controller([provider], automatic: { false })
        await sut.discoverAndWait()
        let legacy = try XCTUnwrap(sut.accounts[.claude]?.first)
        var legacyCancellations = 0
        var acceptedSources: [String] = []
        sut.onEnterManagedClaudeDisplay = { legacyCancellations += 1 }
        sut.onSelectedManagedClaudeUsage = { _, metadata in
            if let reference = metadata.account?.source.reference { acceptedSources.append(reference) }
        }

        provider.accountRoles.append((path, .directory))
        sut.commitManagedClaudeLogin(.init(source: .init(role: .directory, reference: path), identity: owner))
        try await waitUntil { !acceptedSources.isEmpty }

        XCTAssertEqual(sut.managedClaudeSelection?.id, legacy.id)
        XCTAssertEqual(sut.managedClaudeSelection?.roles, [.defaultLogin, .directory])
        XCTAssertEqual(provider.menuBarTarget, "cli")
        XCTAssertEqual(legacyCancellations, 1)
        XCTAssertEqual(provider.fetches, [path])
        XCTAssertEqual(acceptedSources, [path])
    }

    func testAComparisonResponseCannotOverwriteTheRuntimeReadingAfterSwitchBack() async throws {
        for fails in [false, true] {
            let personal = UsageAccountIdentity(accountID: "a", organizationID: "personal")
            let company = UsageAccountIdentity(accountID: "a", organizationID: "company")
            let provider = FakeAccountProvider(
                service: .claude, accounts: [("cli", .defaultLogin), ("web", .web), ("sentinel", .directory)],
                menuBarTarget: "cli")
            provider.identities = ["cli": personal, "web": company]
            let sut = controller([provider], automatic: { false })
            await sut.discoverAndWait()
            var prefs = sut.preferences
            prefs[.claude].isMultiAccountEnabled = true
            XCTAssertTrue(sut.commitPreferences(prefs, intent: .user).accepted)
            let a = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == personal })
            let b = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == company })
            let sentinel = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory) != nil })
            let bCandidate = UsageAccountCandidate(source: try XCTUnwrap(b.source(.web)), identity: company)
            let gate = UsageAccountFetchGate()
            provider.beforeFetch = { reference in if reference == "web" { await gate.wait() } }
            if fails { provider.failuresByReference["web"] = UsageAccountFetchError.loginExpired }

            sut.refresh(soon: b)
            try await waitUntil { provider.fetches == ["web"] }
            sut.showInMenuBar(b)
            let verifiedAt = Date()
            let verified = ClaudeUsageResponse(fiveHour: .init(utilization: 42, resetsAt: nil), sevenDay: nil)
            sut.rememberRuntimeUsage(
                .init(claude: verified), account: bCandidate, for: .claude, now: verifiedAt,
                payload: .claude(verified), credentialRevision: "fresh")
            sut.showInMenuBar(a)
            sut.refresh(soon: sentinel)
            await gate.resume()
            try await waitUntil { sut.states[sentinel.id]?.fetchedAt != nil && !sut.isComparisonPending(b) }

            XCTAssertEqual(sut.states[b.id]?.fetchedAt, verifiedAt)
            XCTAssertEqual(sut.states[b.id]?.usage?.fiveHour?.usedPercent, 42)
            XCTAssertNil(sut.states[b.id]?.issue)
        }
    }

    func testASelectionMadeDuringManagedDisconnectWinsOverTheFallback() async throws {
        let suite = "managed-disconnect-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let path = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
        let owner = UsageAccountIdentity(accountID: "a", organizationID: "managed")
        let source = UsageAccountSource(role: .directory, reference: path)
        let provider = FakeAccountProvider(
            service: .claude,
            accounts: [("cli", .defaultLogin), ("web", .web), ("web-next", .web), (path, .directory)],
            menuBarTarget: "cli")
        provider.identities = [path: owner]
        var prefs = UsageAccountPreferences()
        prefs.managedClaudeLogins = [path: owner]
        prefs[.claude].menuBarAccountID = UsageAccount.id(service: .claude, identity: owner, source: source)
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        let sut = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { _ in true })
        await sut.discoverAndWait()
        let managed = try XCTUnwrap(sut.managedClaudeSelection)
        let next = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web)?.reference == "web-next" })
        provider.accountRoles.removeAll { $0.0 == path }
        var switched = false
        sut.onChange = {
            guard !switched, !sut.hasManagedClaudeSelection else { return }
            switched = true
            sut.showInMenuBar(next)
        }
        let disconnected = await sut.disconnectManagedClaude(managed)

        XCTAssertTrue(disconnected)
        XCTAssertTrue(switched)
        XCTAssertEqual(provider.menuBarTarget, "web-next")
        XCTAssertTrue(sut.isMenuBarSelected(next))
        sut.onChange = nil
    }

    func testExplicitManagedRefreshCanPassUnrelatedComparisonAndWaitsForItsOwnSlot() async throws {
        let suite = "managed-manual-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = AppStoragePaths.claudeAccountsDirectory()
        let first = root.appendingPathComponent(UUID().uuidString).path
        let second = root.appendingPathComponent(UUID().uuidString).path
        let person = UsageAccountIdentity(accountID: "a", organizationID: "personal")
        let company = UsageAccountIdentity(accountID: "a", organizationID: "company")
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), (first, .directory), (second, .directory)],
            menuBarTarget: "cli")
        provider.identities = [first: person, second: company]
        var prefs = UsageAccountPreferences()
        prefs.managedClaudeLogins = [first: person, second: company]
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        let sut = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { _ in true })
        let gate = UsageAccountFetchGate()
        provider.beforeFetch = { reference in if reference == first { await gate.wait() } }
        await sut.discoverAndWait()
        let firstRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == person })
        let secondRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == company })
        sut.refresh(soon: firstRow)
        try await waitUntil { provider.fetches == [first] }

        let firstRecheck = sut.refreshManagedClaudeAccount(firstRow, interactive: true)
        let secondRecheck = sut.refreshManagedClaudeAccount(secondRow, interactive: true)
        await secondRecheck?.value
        XCTAssertEqual(provider.fetches, [first, second])
        XCTAssertEqual(provider.interactiveFetches, [false, true])
        await gate.resume()
        await firstRecheck?.value

        XCTAssertEqual(provider.fetches, [first, second, first])
        XCTAssertEqual(provider.interactiveFetches, [false, true, true])
    }

    func testRapidClaudeSwitchUsesEachOrganizationsVerifiedCacheAndRejectsAnOldVerification() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        let personal = UsageAccountIdentity(accountID: "a", organizationID: "personal", email: "a@example.com")
        var company = personal
        company.organizationID = "company"
        provider.identities = ["cli": personal, "web": company]
        let sut = controller([provider], automatic: { false })
        await sut.discoverAndWait()
        let personalRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == personal })
        let companyRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == company })
        let personalCandidate = UsageAccountCandidate(
            source: try XCTUnwrap(personalRow.source(.defaultLogin)), identity: personal)
        let companyCandidate = UsageAccountCandidate(source: try XCTUnwrap(companyRow.source(.web)), identity: company)
        let measuredAt = Date().addingTimeInterval(-30)
        let oldPersonal = ClaudeUsageResponse(fiveHour: .init(utilization: 29, resetsAt: nil), sevenDay: nil)
        let oldCompany = ClaudeUsageResponse(fiveHour: .init(utilization: 81, resetsAt: nil), sevenDay: nil)
        sut.rememberRuntimeUsage(
            .init(claude: oldPersonal), account: personalCandidate, for: .claude, now: measuredAt,
            payload: .claude(oldPersonal), credentialRevision: "personal-ticket")
        sut.rememberRuntimeUsage(
            .init(claude: oldCompany), account: companyCandidate, for: .claude, now: measuredAt,
            payload: .claude(oldCompany), credentialRevision: "company-ticket")
        var verificationStarted = false
        var releaseVerification: CheckedContinuation<Void, Never>?
        provider.validateBinding = { _ in
            verificationStarted = true
            await withCheckedContinuation { releaseVerification = $0 }
        }

        sut.showInMenuBar(companyRow)
        XCTAssertEqual(sut.historicalClaudeDisplayState(for: companyRow)?.claudeUsage?.fiveHour?.utilization, 81)
        let preview = sut.cachedClaudeDisplayState(for: companyRow)
        let verification = Task { await sut.verifiedDisplay(preview, for: .claude) }
        try await waitUntil { verificationStarted }
        sut.showInMenuBar(personalRow)
        XCTAssertEqual(sut.historicalClaudeDisplayState(for: personalRow)?.claudeUsage?.fiveHour?.utilization, 29)
        XCTAssertEqual(sut.historicalClaudeDisplayState(for: personalRow)?.lastSuccessfulAt, measuredAt)
        XCTAssertNil(sut.historicalClaudeDisplayState(for: companyRow))
        releaseVerification?.resume()
        let result = await verification.value
        XCTAssertNil(result)
    }

    func testExplicitManagedClaudeSwitchRetriesAnAbandonedColdRequestWithAutoRefreshOff() async throws {
        let suiteName = "managed-retry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let path = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
        let personal = UsageAccountIdentity(accountID: "a", organizationID: "personal", email: "a@example.com")
        var company = personal
        company.organizationID = "company"
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), (path, .directory)], menuBarTarget: "cli")
        provider.identities = ["cli": personal, path: company]
        var prefs = UsageAccountPreferences()
        prefs.managedClaudeLogins = [path: company]
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        provider.failure = CancellationError()
        let sut = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { _ in true })
        var entries = 0
        sut.onEnterManagedClaudeDisplay = { entries += 1 }
        await sut.discoverAndWait()
        let personalRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == personal })
        let companyRow = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == company })
        sut.showInMenuBar(companyRow)
        try await waitUntil { provider.fetches.count == 1 && sut.managedClaudeSnapshot()?.isLoading == false }
        XCTAssertNil(sut.managedClaudeSnapshot()?.claudeUsage)

        sut.showInMenuBar(personalRow)
        provider.failure = nil
        provider.displayPayload = .claude(.init(fiveHour: .init(utilization: 61, resetsAt: nil), sevenDay: nil))
        sut.showInMenuBar(companyRow)
        try await waitUntil { sut.managedClaudeSnapshot()?.hasContent == true }
        XCTAssertEqual(provider.fetches, [path, path])
        XCTAssertEqual(sut.managedClaudeSnapshot()?.claudeUsage?.fiveHour?.utilization, 61)
        XCTAssertEqual(entries, 2)
        sut.stop()
    }

    func testMissingManagedClaudeSelectionFinishesLoadingAfterDiscovery() async throws {
        let suiteName = "managed-missing-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var prefs = UsageAccountPreferences()
        prefs[.claude].menuBarAccountID = "claude:missing|organization"
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        let provider = FakeAccountProvider(service: .claude, accounts: [])
        let sut = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { _ in true })
        var loadingAtLastRender: Bool?
        sut.onChange = { loadingAtLastRender = sut.managedClaudeSnapshot()?.isLoading }
        await sut.discoverAndWait()
        XCTAssertEqual(loadingAtLastRender, false)
        XCTAssertNotNil(sut.managedClaudeSnapshot()?.error)
        sut.stop()
    }

    func testDisplayOrderPersistsAcrossRediscoveryAndMenuBarChanges() async throws {
        let suiteName = "UsageAccountsControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let email = "owner@example.com"
        let codex = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("business", .directory), ("team", .directory)])
        codex.identities = [
            "live": .init(accountID: email, organizationID: "personal", email: email),
            "business": .init(accountID: email, organizationID: "business", email: email),
            "team": .init(accountID: email, organizationID: "team", email: email),
        ]
        let teamIdentity = try XCTUnwrap(codex.identities["team"])
        var legacy = UsageAccountPreferences()
        legacy[.codex].pinnedTop = UsageAccount.id(
            service: .codex, identity: teamIdentity, source: .init(role: .directory, reference: "team"))
        XCTAssertEqual(legacy.save(to: defaults), .saved)
        let claude = FakeAccountProvider(service: .claude, accounts: [("web-1", .web), ("web-2", .web)])
        func makeController() -> UsageAccountsController {
            UsageAccountsController(
                providers: [claude, codex], defaults: defaults,
                isAutomaticRefreshEnabled: { false }, isServiceEnabled: { _ in true })
        }
        let sut = makeController()
        await sut.discoverAndWait()
        let original = sut.displayAccounts(for: .codex)
        XCTAssertEqual(original.compactMap(\.identity.organizationID), ["team", "personal", "business"])
        let team = try XCTUnwrap(original.first)
        let personal = try XCTUnwrap(original.first { $0.identity.organizationID == "personal" })
        let business = try XCTUnwrap(original.first { $0.identity.organizationID == "business" })
        let claudeIDs = sut.displayAccounts(for: .claude).map(\.id)
        XCTAssertFalse(sut.canMoveAccount(team, by: -1))
        XCTAssertTrue(sut.canMoveAccount(personal, by: 1))
        sut.moveAccount(personal, by: 1)
        XCTAssertEqual(sut.codexMenuBarTarget, .defaultLogin)
        let reordered = ["team", "business", "personal"]
        XCTAssertEqual(sut.displayAccounts(for: .codex).compactMap(\.identity.organizationID), reordered)
        XCTAssertEqual(sut.comparisonAccounts(for: .codex).compactMap(\.identity.organizationID), reordered)
        XCTAssertEqual(sut.displayAccounts(for: .claude).map(\.id), claudeIDs)
        sut.setArchived(true, business)
        XCTAssertTrue(sut.isArchived(business))
        XCTAssertEqual(sut.comparisonAccounts(for: .codex).compactMap(\.identity.organizationID), reordered)
        let snapshot = RuntimeProviderSnapshot(
            service: .codex, credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false)
        let archivedPresentation = sut.comparisonPresentation(provider: codex, runtime: snapshot, basis: .used)
        XCTAssertEqual(archivedPresentation.rows.first { $0.id == business.id }?.menuBarSelection, .unavailable)

        sut.selectMenuBarAccount(business.id, for: .codex)
        XCTAssertTrue(sut.isArchived(business))
        XCTAssertFalse(sut.isMenuBarSelected(business))
        XCTAssertEqual(sut.codexMenuBarTarget, .defaultLogin)

        sut.showInMenuBar(business)
        XCTAssertFalse(sut.isArchived(business))
        XCTAssertTrue(sut.isMenuBarSelected(business))
        XCTAssertEqual(sut.displayAccounts(for: .codex).compactMap(\.identity.organizationID), reordered)

        codex.accountRoles.removeAll { $0.0 == "team" }
        codex.accountRoles.insert(("new", .directory), at: 0)
        codex.identities["new"] = .init(accountID: email, organizationID: "new", email: email)
        let relaunched = makeController()
        await relaunched.discoverAndWait()
        let remaining = ["business", "personal", "new"]
        XCTAssertEqual(relaunched.displayAccounts(for: .codex).compactMap(\.identity.organizationID), remaining)
        XCTAssertEqual(relaunched.comparisonAccounts(for: .codex).compactMap(\.identity.organizationID), remaining)
        XCTAssertEqual(relaunched.displayAccounts(for: .claude).map(\.id), claudeIDs)
        XCTAssertTrue(relaunched.isMenuBarSelected(business))
    }

    func testDisplayOrderDropMovesAcrossRowsAndKeepsUndiscoveredPositions() async throws {
        let suiteName = "UsageAccountsControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let claude = FakeAccountProvider(
            service: .claude, accounts: ["web-a", "web-b", "web-c", "web-d"].map { ($0, .web) })
        let codex = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin)])
        let a = "claude:web:web-a", b = "claude:web:web-b", c = "claude:web:web-c", d = "claude:web:web-d"
        let missing = "claude:web:web-missing"
        var saved = UsageAccountPreferences()
        saved[.claude].displayOrder = [a, missing, b, c, d]
        saved.hidden.insert(b)
        XCTAssertEqual(saved.save(to: defaults), .saved)
        func makeController() -> UsageAccountsController {
            UsageAccountsController(
                providers: [claude, codex], defaults: defaults,
                isAutomaticRefreshEnabled: { false }, isServiceEnabled: { _ in true })
        }
        let sut = makeController()
        await sut.discoverAndWait()
        var changes = 0
        sut.onChange = { changes += 1 }
        let codexID = try XCTUnwrap(sut.displayAccounts(for: .codex).first?.id)
        let before = defaults.data(forKey: UsageAccountPreferences.key)
        XCTAssertFalse(sut.canMoveAccount(id: a, in: .claude, relativeTo: b))
        XCTAssertFalse(sut.moveAccount(id: a, in: .claude, relativeTo: b))
        XCTAssertFalse(sut.moveAccount(id: a, in: .claude, relativeTo: a, after: true))
        XCTAssertFalse(sut.moveAccount(id: a, in: .claude, relativeTo: missing))
        XCTAssertFalse(sut.moveAccount(id: missing, in: .claude, relativeTo: c))
        XCTAssertFalse(sut.moveAccount(id: codexID, in: .claude, relativeTo: c))
        XCTAssertFalse(sut.moveAccount(id: a, in: .claude, relativeTo: codexID))
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(defaults.data(forKey: UsageAccountPreferences.key), before)

        XCTAssertTrue(sut.canMoveAccount(id: d, in: .claude, relativeTo: a))
        XCTAssertTrue(sut.moveAccount(id: d, in: .claude, relativeTo: a))
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(sut.preferences[.claude].displayOrder, [d, missing, a, b, c])
        XCTAssertTrue(sut.moveAccount(id: d, in: .claude, relativeTo: b, after: true))
        XCTAssertEqual(sut.displayAccounts(for: .claude).map(\.id), [a, b, d, c])
        XCTAssertTrue(sut.moveAccount(id: a, in: .claude, relativeTo: nil))
        XCTAssertEqual(changes, 3)
        XCTAssertEqual(sut.preferences[.claude].displayOrder, [b, missing, d, c, a])
        XCTAssertEqual(sut.comparisonAccounts(for: .claude).map(\.id), [d, c, a])

        claude.accountRoles.append(("web-missing", .web))
        let relaunched = makeController()
        await relaunched.discoverAndWait()
        XCTAssertEqual(relaunched.displayAccounts(for: .claude).map(\.id), [b, missing, d, c, a])
        XCTAssertEqual(relaunched.comparisonAccounts(for: .claude).map(\.id), [missing, d, c, a])
        XCTAssertEqual(relaunched.displayAccounts(for: .codex).map(\.id), [codexID])
    }

    func testCodexMenuBarSelectionUsesWorkspaceAndDoesNotFollowAReusedDirectory() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("team", .directory)])
        let email = "person@example.com"
        provider.identities = [
            "live": .init(accountID: email, organizationID: "personal", email: email),
            "team": .init(accountID: email, organizationID: "company", email: email),
        ]
        let sut = controller([provider])
        await sut.discoverAndWait()
        let account = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        let original = try XCTUnwrap(sut.accounts[.codex]?.first(where: \.isDefaultLogin))
        let originalSource = try XCTUnwrap(original.source(.defaultLogin))
        let previous = UsageAccountCandidate(source: originalSource, identity: original.identity)
        sut.bindRuntimeAccount(previous, for: .codex)
        sut.rememberRuntimeUsage(.init(fiveHour: .init(usedPercent: 19, resetsAt: nil)), account: previous, for: .codex)
        let before = sut.comparisonAccounts(for: .codex).map(\.id)
        let labels = sut.tableLabels(for: sut.visibleAccounts(for: .codex))
        XCTAssertEqual(labels[original.id]?.loginGroupID, labels[account.id]?.loginGroupID)
        XCTAssertNotEqual(labels[original.id]?.scopeName, labels[account.id]?.scopeName)
        sut.selectMenuBarAccount(account.id, for: .codex)
        XCTAssertEqual(sut.comparisonAccounts(for: .codex).map(\.id), before)
        XCTAssertTrue(sut.isMenuBarSelected(account))
        XCTAssertFalse(sut.isMenuBarSelected(original))
        XCTAssertEqual(sut.states[original.id]?.usage?.fiveHour?.usedPercent, 19)
        XCTAssertNil(sut.states[account.id]?.usage)
        XCTAssertEqual(sut.accounts[.codex]?.first(where: \.isDefaultLogin)?.id, original.id)
        let target = try XCTUnwrap(account.source(.directory))
        XCTAssertEqual(sut.codexMenuBarTarget, .account(.init(source: target, identity: account.identity)))
        XCTAssertEqual(sut.orderedAccounts(for: .codex).first?.id, account.id)
        XCTAssertFalse(sut.isMultiAccountEnabled(.codex))
        XCTAssertEqual(
            try JSONDecoder().decode(
                UsageAccountPreferences.self,
                from: JSONEncoder().encode(sut.preferences))[.codex].menuBarAccountID, account.id)

        // Even a validated previous runtime snapshot must not resurrect a directory's old owner.
        sut.bindRuntimeAccount(.init(source: target, identity: account.identity), for: .codex)
        provider.identities["team"] = .init(accountID: email, organizationID: "third", email: email)
        await sut.discoverAndWait()
        XCTAssertEqual(sut.codexMenuBarTarget, .missing(account.id))
        XCTAssertFalse(sut.accounts[.codex]?.contains(where: sut.isRuntime) ?? false)
        sut.showDefaultCodexInMenuBar()
        XCTAssertEqual(sut.codexMenuBarTarget, .defaultLogin)
        XCTAssertEqual(sut.orderedAccounts(for: .codex).first?.identity.organizationID, "personal")
    }

    func testRejectedClaudeMenuBarSwitchKeepsCurrentUsageAndRediscoversAccounts() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        provider.identities = [
            "cli": .init(accountID: "owner", organizationID: "personal", email: "owner@example.com"),
            "web": .init(accountID: "owner", organizationID: "work", email: "owner@example.com"),
        ]
        let sut = controller([provider])
        await sut.discoverAndWait()
        let current = try XCTUnwrap(sut.accounts[.claude]?.first { $0.isDefaultLogin })
        let destination = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web) != nil })
        let source = try XCTUnwrap(current.source(.defaultLogin))
        let owner = UsageAccountCandidate(source: source, identity: current.identity)
        let observedAt = Date()
        sut.bindRuntimeAccount(owner, for: .claude)
        sut.rememberRuntimeUsage(.init(), account: owner, for: .claude, now: observedAt)
        var reportedSelections: [String?] = []
        sut.onClaudeDisplaySelection = { reportedSelections.append($0?.id) }
        let discoveriesBeforeSwitch = provider.discoveries

        provider.rejectMenuBarSwitch = true
        sut.selectMenuBarAccount(destination.id, for: .claude)
        XCTAssertTrue(sut.isMenuBarSelected(current))
        XCTAssertEqual(sut.states[current.id]?.fetchedAt, observedAt)
        XCTAssertTrue(reportedSelections.isEmpty)
        XCTAssertNotNil(sut.preferenceSaveError)
        try await waitUntil { provider.discoveries > discoveriesBeforeSwitch }

        provider.rejectMenuBarSwitch = false
        sut.selectMenuBarAccount(destination.id, for: .claude)
        XCTAssertTrue(sut.isMenuBarSelected(destination))
        XCTAssertEqual(reportedSelections, [destination.id])
        XCTAssertNil(sut.preferenceSaveError)
    }

    func testRejectedLegacyMenuBarSwitchKeepsTheManagedClaudeSelection() async throws {
        let suite = "managed-rejected-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let path = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
        let owner = UsageAccountIdentity(accountID: "owner", organizationID: "managed")
        let source = UsageAccountSource(role: .directory, reference: path)
        let selectedID = UsageAccount.id(service: .claude, identity: owner, source: source)
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web), (path, .directory)],
            menuBarTarget: "cli")
        provider.identities[path] = owner
        var prefs = UsageAccountPreferences()
        prefs.managedClaudeLogins = [path: owner]
        prefs[.claude].menuBarAccountID = selectedID
        prefs[.claude].isMenuBarAccountChosen = true
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        let sut = UsageAccountsController(
            providers: [provider], defaults: defaults, isAutomaticRefreshEnabled: { false },
            isServiceEnabled: { _ in true })
        await sut.discoverAndWait()
        let web = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web) != nil })
        var displaySelections: [String?] = []
        sut.onClaudeDisplaySelection = { displaySelections.append($0?.id) }

        provider.rejectMenuBarSwitch = true
        sut.selectMenuBarAccount(web.id, for: .claude)
        await sut.discoverAndWait()
        XCTAssertEqual(sut.managedClaudeSelection?.id, selectedID)
        XCTAssertEqual(UsageAccountPreferences.load(from: defaults)[.claude].menuBarAccountID, selectedID)
        XCTAssertEqual(provider.menuBarTarget, "cli")
        XCTAssertEqual(displaySelections, [])

        provider.rejectMenuBarSwitch = false
        sut.selectMenuBarAccount(web.id, for: .claude)
        XCTAssertNil(sut.managedClaudeSelection)
        XCTAssertTrue(sut.isMenuBarSelected(web))
        XCTAssertEqual(displaySelections, [web.id])
    }

    func testConnectingClaudeWebLoginPublishesValidatedUsageWithoutAnotherFetch() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        let identity = UsageAccountIdentity(accountID: "web-user", organizationID: "work", email: "web@example.com")
        provider.identities["web"] = identity
        let sut = controller([provider], automatic: { false })
        let usage = try JSONDecoder().decode(
            ClaudeUsageResponse.self, from: Data(#"{"five_hour":{"utilization":42}}"#.utf8))
        let validation = ClaudeValidatedWebSession(usage: usage, identity: identity)
        let observedAt = Date()
        let savedRevision = try UsageAccountCredentialRevision.web(sessionKey: "verified", organizationID: "work")
        provider.validateBinding = { binding in
            guard binding.credentialRevision == savedRevision else { throw UsageAccountFetchError.accountChanged }
        }

        await sut.adoptValidatedClaudeWebUsage(
            reference: "web", validation: validation, sessionKey: "verified", observedAt: observedAt)

        let row = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web) != nil })
        XCTAssertEqual(sut.states[row.id]?.fetchedAt, observedAt)
        guard case .claude(let cached) = sut.cachedComparisonPayload(for: row) else {
            return XCTFail("Expected usage for the verified login")
        }
        XCTAssertEqual(cached.fiveHour?.utilization, 42)
        XCTAssertEqual(provider.menuBarTarget, "cli")
        XCTAssertFalse(sut.isMultiAccountEnabled(.claude))
        XCTAssertTrue(provider.fetches.isEmpty)

        await sut.adoptValidatedClaudeWebUsage(
            reference: "web", validation: validation, sessionKey: "replaced",
            observedAt: observedAt.addingTimeInterval(10))
        await sut.adoptValidatedClaudeWebUsage(
            reference: "web", validation: validation, sessionKey: "verified",
            observedAt: observedAt.addingTimeInterval(-10))
        XCTAssertEqual(sut.states[row.id]?.fetchedAt, observedAt)
        XCTAssertTrue(provider.fetches.isEmpty)
    }

    func testVerifiedClaudeSelectionImmediatelyKeepsRawModelWindowsAndOriginalTimeDuringDetailRefresh() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        let email = "same@example.com"
        provider.identities = [
            "cli": .init(accountID: "me", organizationID: "home", email: email),
            "web": .init(accountID: "me", organizationID: "work", email: email),
        ]
        provider.displayPayload = .claude(
            try JSONDecoder().decode(
                ClaudeUsageResponse.self,
                from: Data(
                    #"{"five_hour":{"utilization":10},"seven_day_opus":{"utilization":62}}"#.utf8)))
        let sut = controller([provider])
        await sut.discoverAndWait()
        let row = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web) != nil })
        XCTAssertNil(sut.cachedClaudeDisplayState(for: row))
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states[row.id]?.fetchedAt != nil }
        let capturedTime = try XCTUnwrap(sut.states[row.id]?.fetchedAt)
        var preview: RuntimeProviderState?
        sut.onClaudeDisplaySelection = { preview = $0.flatMap { sut.cachedClaudeDisplayState(for: $0) } }
        sut.selectMenuBarAccount(row.id, for: .claude)
        var state = try XCTUnwrap(preview)
        XCTAssertEqual(state.cachedAccountObservation, .recent)
        XCTAssertEqual(state.lastSuccessfulAt, capturedTime)
        XCTAssertEqual(state.lastSuccessfulMetadata?.account?.identity.organizationID, "work")
        XCTAssertEqual(state.claudeUsage?.sevenDayOpus?.utilization, 62)
        let maySkip = sut.hasCompleteCachedDisplay(state)
        XCTAssertFalse(maySkip, "Missing detail must be refreshed without blanking the selected account.")
        _ = RuntimeProviderRefreshCoordinator.prepareForRefresh(state: &state, force: true)
        XCTAssertTrue(state.isLoading)
        XCTAssertEqual(state.claudeUsage?.fiveHour?.utilization, 10)
        XCTAssertEqual(state.lastSuccessfulAt, capturedTime)
        sut.onClaudeDisplaySelection = nil
    }

    func testOnlyCurrentCompleteCodexObservationCanSkipForcedRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "CodexDisplay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func writeCredential(workspace: String) throws {
            let token = ["access_token": "fixture-" + workspace, "account_id": workspace]
            try JSONSerialization.data(withJSONObject: ["tokens": token]).write(
                to: CodexHomeAccount.authFile(in: directory), options: .atomic)
        }
        try writeCredential(workspace: "work")
        let provider = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), (directory.path, .directory)])
        provider.identities = [
            "live": .init(accountID: "me", organizationID: "home", email: "me@example.com"),
            directory.path: .init(accountID: "me", organizationID: "work", email: "me@example.com"),
        ]
        provider.revision = try await CodexHomeAccount.currentCredentialRevision(home: directory)
        let realProvider = CodexUsageAccountProvider()
        provider.validateBinding = { try await realProvider.validateFetchBinding($0) }
        let raw = try CodexHomeAccount.usageResponse(fromAppServer: [
            "accountId": "work", "rateLimits": ["primary": ["usedPercent": 10, "windowDurationMins": 300]],
            "rateLimitResetCredits": ["availableCount": 0],
        ])
        provider.displayPayload = .codex(raw)
        let sut = controller([provider])
        await sut.discoverAndWait()
        let row = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        let source = try XCTUnwrap(row.source(.directory))
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { sut.states[row.id]?.fetchedAt != nil }
        sut.selectMenuBarAccount(row.id, for: .codex)
        let preview = try XCTUnwrap(sut.cachedCodexDisplayState(for: sut.codexMenuBarTarget))
        XCTAssertEqual(preview.codexUsage?.sessionWindow?.utilization, 10)
        let capturedTime = try XCTUnwrap(preview.lastSuccessfulAt)
        let verified = await sut.verifiedDisplay(preview, for: .codex)
        XCTAssertTrue(sut.hasCompleteCachedDisplay(try XCTUnwrap(verified)))
        let stale = try XCTUnwrap(
            sut.cachedDisplayState(
                for: row, source: source,
                now: capturedTime.addingTimeInterval(UsageAccountsController.refreshInterval + 1)))
        XCTAssertEqual(stale.cachedAccountObservation, .stale)
        let keepOld = sut.hasCompleteCachedDisplay(stale)
        XCTAssertFalse(keepOld)
        XCTAssertNil(sut.cachedDisplayState(for: row, source: .init(role: .directory, reference: "wrong-folder")))
        try writeCredential(workspace: "replacement")
        let changed = await sut.verifiedDisplay(preview, for: .codex)
        XCTAssertNil(changed, "A replaced CLI credential cannot publish even the first cached frame")
        XCTAssertTrue(
            sut.recordSelectedCodexFailure(
                .codexReauthRequired(reason: "selected_account_expired"),
                account: .init(source: source, identity: row.identity)))
        XCTAssertNil(sut.cachedCodexDisplayState(for: sut.codexMenuBarTarget))
    }

    func testSelectedCodexReadFailureUpdatesOnlyRequestedRowBeforeItsFirstRuntimeSuccess() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        let email = "same@example.com"
        provider.identities = [
            "live": .init(accountID: email, organizationID: "personal", email: email),
            "other": .init(accountID: email, organizationID: "work", email: email),
        ]
        let sut = controller([provider])
        await sut.discoverAndWait()
        let live = try XCTUnwrap(sut.accounts[.codex]?.first(where: \.isDefaultLogin))
        let work = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        let a = UsageAccountCandidate(source: try XCTUnwrap(live.source(.defaultLogin)), identity: live.identity)
        let b = UsageAccountCandidate(source: try XCTUnwrap(work.source(.directory)), identity: work.identity)
        sut.rememberRuntimeUsage(.init(fiveHour: .init(usedPercent: 90, resetsAt: nil)), account: a, for: .codex)
        sut.selectMenuBarAccount(work.id, for: .codex)
        let failure = APIError.codexTokenRefreshTemporary(reason: "owner_refresh_failed")
        func workRow() throws -> PopoverAccountRowData {
            let snapshot = RuntimeProviderSnapshot(
                service: .codex, error: failure, credentialState: .usable,
                isDetected: true, canAttemptRefresh: true, hasAuthError: false,
                lastAttemptMetadata: .init(account: b))
            return try XCTUnwrap(
                sut.comparisonPresentation(provider: provider, runtime: snapshot, basis: .remaining)
                    .rows.first { $0.id == work.id })
        }
        XCTAssertFalse(sut.recordSelectedCodexFailure(failure, account: a))
        XCTAssertTrue(sut.recordSelectedCodexFailure(failure, account: b))
        XCTAssertEqual(try workRow().status, .failed)
        XCTAssertNil(try workRow().usage)
        sut.rememberRuntimeUsage(.init(fiveHour: .init(usedPercent: 14, resetsAt: nil)), account: b, for: .codex)
        XCTAssertTrue(sut.recordSelectedCodexFailure(failure, account: b))
        XCTAssertTrue(sut.recordSelectedCodexFailure(failure, account: b))
        XCTAssertEqual(try workRow().status, .stale)
        XCTAssertEqual(try workRow().usage?.fiveHour?.usedPercent, 14)
        XCTAssertTrue(
            sut.recordSelectedCodexFailure(.codexReauthRequired(reason: "selected_account_expired"), account: b))
        XCTAssertEqual(try workRow().status, .loginExpired)
        XCTAssertNil(try workRow().usage)
        XCTAssertEqual(sut.states[live.id]?.usage?.fiveHour?.usedPercent, 90)
        sut.showDefaultCodexInMenuBar()
        XCTAssertFalse(sut.recordSelectedCodexFailure(failure, account: b))
    }

    func testComparisonQuotasUseOwnWorkspaceBlockersAndDropThemWhenCacheExpires() async throws {
        let provider = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("blocked", .directory), ("healthy", .directory)])
        provider.identities = [
            "live": .init(accountID: "me", organizationID: "live"),
            "blocked": .init(accountID: "me", organizationID: "blocked"),
            "healthy": .init(accountID: "me", organizationID: "healthy"),
        ]
        let sut = controller([provider])
        await sut.discoverAndWait()
        let accounts = try XCTUnwrap(sut.accounts[.codex])
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let reset = now.addingTimeInterval(240)
        let weeklyReset = now.addingTimeInterval(600)
        for name in ["blocked", "healthy"] {
            let account = try XCTUnwrap(accounts.first { $0.identity.organizationID == name })
            let source = try XCTUnwrap(account.source(.directory))
            let isBlocked = name == "blocked"
            let usage = try JSONDecoder().decode(
                CodexUsageResponse.self,
                from: Data(
                    """
                    {
                      "account_id": "\(name)",
                      "plan_type": "business",
                      "rate_limit": {
                        "primary_window": {"used_percent": \(isBlocked ? 100 : 45), "limit_window_seconds": 604800,
                                    "reset_at": \(Int(weeklyReset.timeIntervalSince1970))},
                        "secondary_window": {"used_percent": 18, "limit_window_seconds": 18000,
                                      "reset_at": \(Int(reset.timeIntervalSince1970))}
                      },
                      "rate_limit_reached_type": {"type": "\(isBlocked ? "workspace_member_credits_depleted" : "")"}
                    }
                    """.utf8))
            sut.rememberRuntimeUsage(
                .init(codex: usage), account: .init(source: source, identity: account.identity), for: .codex,
                now: now, payload: .codex(usage))
        }

        let runtime = RuntimeProviderSnapshot(
            service: .codex, credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false)
        func comparison(at date: Date) -> MultiAccountPresentation {
            sut.comparisonPresentation(provider: provider, runtime: runtime, basis: .remaining, now: date)
        }
        let active = comparison(at: now)
        let ageDeadline = now.addingTimeInterval(UsageAccountsController.refreshInterval)
        XCTAssertEqual(active.rows.compactMap(\.comparisonExpiresAt), [ageDeadline, ageDeadline])
        let defaults = UserDefaults(suiteName: #function)!
        defer { defaults.removePersistentDomain(forName: #function) }
        let settings = AppSettings(defaults: defaults, hasExistingAccountStorage: false)
        let model = PopoverViewModel()
        model.multiAccount[.codex] = active
        let sections = model.displaySections(for: .codex, density: .standard, settings: settings)
        let groups = sections.compactMap { section -> PopoverAccountGroup? in
            guard case .accountGroup(let group) = section.payload else { return nil }
            return group
        }
        let blocked = try XCTUnwrap(groups.first { $0.row.quotaAvailability.accountRestriction != nil })
        XCTAssertFalse(blocked.row.isRuntime)
        XCTAssertTrue(blocked.sections.contains { $0.id == "quota-account-restriction" })
        for (item, expected) in [("codexPrimary", 18.0), ("codexSecondary", 100.0)] {
            let section = try XCTUnwrap(blocked.sections.first { $0.id == item })
            guard case .usage(let usage) = section.payload else { return XCTFail("Expected a quota row") }
            XCTAssertEqual(usage.percentage, expected)
            let quota = try XCTUnwrap(usage.quota)
            XCTAssertEqual(quota.isExhausted, item == "codexSecondary")
            XCTAssertTrue(quota.status.blockers.contains { $0.limitID == nil })
            XCTAssertTrue(quota.status.blockers.contains { $0.periodSeconds == UsageWindowLength.weekly })
        }
        XCTAssertTrue(
            groups.filter { $0.row.id != blocked.row.id }.allSatisfy {
                !$0.sections.contains { $0.id == "quota-account-restriction" }
            })

        let afterReset = comparison(at: reset).rows.filter { $0.usage != nil }
        XCTAssertEqual(afterReset.map(\.status), [.current, .current])
        XCTAssertTrue(afterReset.allSatisfy { $0.quota(weekly: false)?.isResetPending == true })
        XCTAssertTrue(afterReset.allSatisfy { $0.quota(weekly: true)?.isResetPending != true })

        let expired = comparison(at: ageDeadline)
        XCTAssertEqual(expired.rows.filter { $0.status == .stale }.count, 2)
        XCTAssertTrue(expired.rows.filter { $0.status == .stale }.allSatisfy { $0.usage != nil })
        XCTAssertTrue(expired.rows.allSatisfy { $0.quota(weekly: true) == nil })
        XCTAssertTrue(
            expired.rows.filter { $0.usage != nil }.allSatisfy { $0.quota(weekly: false)?.isResetPending == true })
    }

    func testAccountObservationAgeExpiresWithoutAResetTimestamp() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let state = UsageAccountState(
            usage: .init(fiveHour: .init(usedPercent: 10, resetsAt: nil)), fetchedAt: now)
        XCTAssertFalse(state.isExpired(at: now.addingTimeInterval(299), maxAge: 300))
        XCTAssertTrue(state.isExpired(at: now.addingTimeInterval(300), maxAge: 300))
    }

    func testGroupedQuotasKeepTwoLoginsAndThreeWorkspacesInPlaceAcrossDisplaySelections() async throws {
        let provider = FakeAccountProvider(
            service: .codex,
            accounts: [
                ("live", .defaultLogin), ("a-personal", .directory), ("b-personal", .directory),
            ])
        let a = "a@example.com", b = "b@example.com"
        provider.identities = [
            "live": .init(accountID: a, organizationID: "a-team", email: a, organizationName: "팀"),
            "a-personal": .init(accountID: a, organizationID: "a-personal", email: a, organizationName: "개인"),
            "b-personal": .init(accountID: b, organizationID: "b-personal", email: b, organizationName: "개인"),
        ]
        let sut = controller([provider])
        await sut.discoverAndWait()
        let snapshot = RuntimeProviderSnapshot(
            service: .codex, credentialState: .usable,
            isDetected: true, canAttemptRefresh: true, hasAuthError: false)
        func presentation() -> MultiAccountPresentation {
            sut.comparisonPresentation(provider: provider, runtime: snapshot, basis: .remaining)
        }
        let initial = presentation()
        XCTAssertEqual(initial.rows.map(\.email), [a, a, b])
        XCTAssertEqual(initial.rows.map(\.scopeName), ["팀", "개인", "개인"])
        XCTAssertEqual(initial.rows.map(\.menuBarSelection), [.selected, .available, .available])
        let order = initial.rows.map(\.id)
        let systemLogin = try XCTUnwrap(sut.accounts[.codex]?.first(where: \.isDefaultLogin))
        for organization in ["b-personal", "a-personal", "a-team"] {
            let chosen = try XCTUnwrap(sut.accounts[.codex]?.first { $0.identity.organizationID == organization })
            sut.selectMenuBarAccount(chosen.id, for: .codex)
            let rows = presentation().rows
            XCTAssertEqual(rows.map(\.id), order)
            XCTAssertEqual(rows.map(\.menuBarSelection), order.map { $0 == chosen.id ? .selected : .available })
            XCTAssertTrue(sut.isMenuBarSelected(chosen))
            XCTAssertEqual(sut.accounts[.codex]?.first(where: \.isDefaultLogin)?.id, systemLogin.id)
        }
    }

    func testManagedLoginsAreDiscoveredWithoutRegisteringThemAsExternalFolders() async {
        let provider = FakeAccountProvider(service: .codex, accounts: [])
        let root = URL(fileURLWithPath: "/fixture/managed", isDirectory: true)
        provider.managedDirectoryRoot = root
        let sut = controller([provider])
        let managed = root.appendingPathComponent("team", isDirectory: true)
        let external = URL(fileURLWithPath: "/fixture/other", isDirectory: true)
        var account = UsageAccount(
            id: "team", service: .codex, identity: .init(), sources: [.init(role: .directory, reference: managed.path)])
        sut.addDirectory(managed, service: .codex)
        XCTAssertTrue(sut.preferences[.codex].directories.isEmpty)
        var oldPreferences = sut.preferences
        oldPreferences[.codex].directories = [managed.path]
        sut.commitPreferences(oldPreferences, intent: .user)
        XCTAssertFalse(sut.isUserAdded(account))
        XCTAssertEqual(sut.managedFolders(of: account).map(\.path), [managed.path])
        sut.addDirectory(external, service: .codex)
        account.sources.append(.init(role: .directory, reference: external.path))
        XCTAssertTrue(sut.isUserAdded(account))
        XCTAssertEqual(sut.managedFolders(of: account).map(\.path), [managed.path])
        await sut.discoverAndWait()
    }

    func testManagedDeletionRejectsChangedOwnerBeforeDiscoveryAndAfterNewOwnerIsListed() async throws {
        let root = URL(fileURLWithPath: "/fixture/managed", isDirectory: true)
        let path = root.appendingPathComponent("shared").path
        let provider = FakeAccountProvider(service: .codex, accounts: [(path, .directory)])
        provider.managedDirectoryRoot = root
        provider.identities[path] = .init(accountID: "first", organizationID: "workspace")
        let sut = controller([provider])
        await sut.discoverAndWait()
        let account = try XCTUnwrap(sut.accounts[.codex]?.first)
        let confirmation = try XCTUnwrap(sut.prepareManagedLoginDeletion(account))

        provider.identities[path] = .init(accountID: "second", organizationID: "workspace")
        XCTAssertEqual(sut.deleteManagedLogin(confirmation) { _ in XCTFail("Moved replacement") }, .changed)
        await sut.discoverAndWait()
        XCTAssertEqual(sut.accounts[.codex]?.first?.identity.accountID, "second")
        XCTAssertEqual(sut.deleteManagedLogin(confirmation) { _ in XCTFail("Moved replacement") }, .changed)
        await sut.discoverAndWait()
    }

    func testManagedDeletionRejectsSameOwnerWithNewRevisionAndNewSource() async throws {
        let root = URL(fileURLWithPath: "/fixture/managed", isDirectory: true)
        let path = root.appendingPathComponent("first").path
        let extra = root.appendingPathComponent("additional").path
        let provider = FakeAccountProvider(service: .codex, accounts: [(path, .directory)])
        provider.managedDirectoryRoot = root
        provider.identities[path] = .init(accountID: "owner", organizationID: "workspace")
        let sut = controller([provider])
        await sut.discoverAndWait()
        let account = try XCTUnwrap(sut.accounts[.codex]?.first)
        let confirmation = try XCTUnwrap(sut.prepareManagedLoginDeletion(account))

        provider.managedRevisions[path] = "changed"
        XCTAssertEqual(sut.deleteManagedLogin(confirmation) { _ in XCTFail("Moved updated folder") }, .changed)
        await sut.discoverAndWait()
        let current = try XCTUnwrap(sut.accounts[.codex]?.first)
        let updatedConfirmation = try XCTUnwrap(sut.prepareManagedLoginDeletion(current))
        provider.identities[extra] = provider.identities[path]
        provider.accountRoles.append((extra, .directory))
        await sut.discoverAndWait()
        XCTAssertEqual(sut.deleteManagedLogin(updatedConfirmation) { _ in XCTFail("Moved changed sources") }, .changed)
        await sut.discoverAndWait()
    }

    func testManagedDeletionPartialFailureUpdatesListAndInvalidatesOnlyAffectedObservation() async throws {
        let root = URL(fileURLWithPath: "/fixture/managed", isDirectory: true)
        let paths = ["first", "second"].map { root.appendingPathComponent($0).path }
        let other = "/fixture/external"
        let provider = FakeAccountProvider(
            service: .codex, accounts: (paths + [other]).map { ($0, .directory) })
        provider.managedDirectoryRoot = root
        let owner = UsageAccountIdentity(accountID: "owner", organizationID: "workspace")
        provider.identities = Dictionary(uniqueKeysWithValues: paths.map { ($0, owner) })
        provider.identities[other] = .init(accountID: "other", organizationID: "workspace")
        let sut = controller([provider])
        await sut.discoverAndWait()
        let account = try XCTUnwrap(sut.accounts[.codex]?.first(where: { $0.identity == owner }))
        let unrelated = try XCTUnwrap(sut.accounts[.codex]?.first(where: { $0.id != account.id }))
        let confirmation = try XCTUnwrap(sut.prepareManagedLoginDeletion(account))
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { sut.states[account.id]?.usage != nil && sut.states[unrelated.id]?.usage != nil }
        let before = provider.discoveries

        let result = sut.deleteManagedLogin(confirmation) { folder in
            guard folder.path == paths[0] else { throw CocoaError(.fileWriteNoPermission) }
            provider.accountRoles.removeAll { $0.0 == folder.path }
        }
        XCTAssertEqual(result, .partial(moved: 1, remaining: 1))
        XCTAssertNil(sut.states[account.id])
        XCTAssertNotNil(sut.states[unrelated.id]?.usage)
        XCTAssertEqual(
            sut.accounts[.codex]?.first(where: { $0.id == account.id })?.sources.map(\.reference), [paths[1]])
        try await waitUntil { provider.discoveries > before }

        let remaining = try XCTUnwrap(sut.accounts[.codex]?.first(where: { $0.id == account.id }))
        let retry = try XCTUnwrap(sut.prepareManagedLoginDeletion(remaining))
        XCTAssertEqual(
            sut.deleteManagedLogin(retry) { folder in
                XCTAssertEqual(folder.path, paths[1])
                provider.accountRoles.removeAll { $0.0 == folder.path }
            }, .deleted)
        await sut.discoverAndWait()
        XCTAssertEqual(sut.accounts[.codex]?.map(\.id), [unrelated.id])
        XCTAssertNotNil(sut.states[unrelated.id]?.usage)
    }

    func testDisabledServiceIsNotDiscoveredOrFetched() async {
        let codex = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        let sut = controller([codex], enabled: [])
        sut.setMultiAccountEnabled(true, for: .codex)
        await sut.discoverAndWait()
        sut.refreshIfNeeded(force: true)
        await Task.yield()

        XCTAssertTrue(sut.orderedAccounts(for: .codex).isEmpty)
        XCTAssertEqual(codex.fetches, [])
    }

    func testMultiAccountSettingIsPerServiceAndOnlyEnabledServiceFetches() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("c-live", .defaultLogin), ("c-other", .directory)])
        let codex = FakeAccountProvider(
            service: .codex, accounts: [("x-live", .defaultLogin), ("x-other", .directory)])
        let sut = controller([claude, codex])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { codex.fetches.count == 1 }

        XCTAssertTrue(sut.isMultiAccount(.codex))
        XCTAssertFalse(sut.isMultiAccount(.claude))
        XCTAssertEqual(codex.fetches, ["x-other"], "메뉴바 계정은 따로 조회하지 않습니다")
        XCTAssertEqual(claude.fetches, [])
    }

    func testRefreshSkipsAccountsAlreadyQueuedAndRecentlyAttempted() async throws {
        let codex = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        codex.fetchDelay = .milliseconds(100)
        let sut = controller([codex])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        sut.refreshIfNeeded(force: true)
        sut.refreshIfNeeded()
        try await waitUntil { sut.states.values.contains { $0.fetchedAt != nil } }
        sut.refreshIfNeeded()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(codex.fetches.count, 1)
    }

    func testComparisonAccountsHaveIndependentDeadlines() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("first", .directory)])
        let start = Date()
        var clock = start
        let sut = controller([provider], now: { clock })
        defer { sut.stop() }
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .claude)
        let first = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory)?.reference == "first" })
        try await waitUntil { sut.states[first.id]?.fetchedAt == start }

        clock = start.addingTimeInterval(40)
        provider.accountRoles.append(("second", .directory))
        await sut.discoverAndWait()
        let second = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory)?.reference == "second" })
        sut.refreshIfNeeded()
        try await waitUntil { sut.states[second.id]?.fetchedAt == clock }

        clock = start.addingTimeInterval(300)
        sut.refreshIfNeeded()
        try await waitUntil { sut.states[first.id]?.fetchedAt == clock }
        XCTAssertEqual(sut.states[second.id]?.fetchedAt, start.addingTimeInterval(40))

        clock = start.addingTimeInterval(340)
        sut.refreshIfNeeded()
        try await waitUntil { sut.states[second.id]?.fetchedAt == clock }
        XCTAssertEqual(provider.fetches, ["first", "second", "first", "second"])
    }

    func testComparisonTimerWakesAfterServerRetryWithoutAnotherUserAction() async throws {
        let provider = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("work", .directory)])
        provider.identities["work"] = .init(accountID: "fixture", organizationID: "work")
        let sut = controller([provider])
        defer { sut.stop() }
        await sut.discoverAndWait()
        let row = try XCTUnwrap(sut.accounts[.codex]?.first { $0.source(.directory)?.reference == "work" })
        let source = try XCTUnwrap(row.source(.directory))
        let scope = try XCTUnwrap(ServerRetryScope.codex(account: .init(source: source, identity: row.identity)))
        sut.recordServerRetry(60, for: scope, now: Date().addingTimeInterval(-59.5))

        sut.setMultiAccountEnabled(true, for: .codex)
        XCTAssertTrue(provider.fetches.isEmpty)
        XCTAssertNotNil(sut.comparisonRetryAt(for: row, now: Date()))
        try await waitUntil { sut.states[row.id]?.fetchedAt != nil }
        XCTAssertEqual(provider.fetches, ["work"])
    }

    func testComparisonTimerUsesResetBeforePeriodicDeadline() async throws {
        let provider = FakeAccountProvider(service: .claude, accounts: [("live", .defaultLogin), ("work", .directory)])
        provider.identities["work"] = .init(accountID: "fixture", organizationID: "work")
        let reset = Date().addingTimeInterval(-3)
        provider.displayPayload = .claude(
            .init(
                fiveHour: .init(utilization: 35, resetsAt: ISO8601DateFormatter().string(from: reset)), sevenDay: nil))
        let sut = controller([provider])
        defer { sut.stop() }
        await sut.discoverAndWait()
        let row = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states[row.id]?.fetchedAt != nil }
        let first = try XCTUnwrap(sut.states[row.id]?.fetchedAt)
        XCTAssertEqual(provider.fetches, ["work"])
        try await waitUntil(timeout: .seconds(5)) { sut.states[row.id]?.fetchedAt != first }
        XCTAssertEqual(provider.fetches, ["work", "work"])
        sut.refreshIfNeeded()
        XCTAssertFalse(sut.isComparisonPending(row), "An echoed reset must not schedule another immediate read")
    }

    func testComparisonResetSurvivesServerBackoffAndAReadStartedBeforeReset() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("work", .directory)])
        provider.identities["work"] = .init(accountID: "fixture", organizationID: "work")
        var instant = Date(timeIntervalSince1970: 2_000_000_000)
        let reset = instant.addingTimeInterval(30)
        let gate = UsageAccountFetchGate()
        provider.displayPayload = .codex(
            try CodexHomeAccount.usageResponse(fromAppServer: [
                "rateLimits": [
                    "primary": [
                        "usedPercent": 42, "windowDurationMins": 300, "resetsAt": Int(reset.timeIntervalSince1970),
                    ]
                ]
            ]))
        provider.beforeFetch = { _ in await gate.wait() }
        let sut = controller([provider], now: { instant })
        defer { sut.stop() }
        await sut.discoverAndWait()
        let row = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        let scope = ServerRetryScope.codex(
            account: .init(source: try XCTUnwrap(row.source(.directory)), identity: row.identity))
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { provider.fetches == ["work"] }
        instant = reset.addingTimeInterval(10)
        sut.recordServerRetry(60, for: scope, now: instant)
        await gate.resume()
        try await waitUntil { sut.states[row.id]?.fetchedAt == instant && !sut.isComparisonPending(row) }
        sut.refreshIfNeeded()
        XCTAssertFalse(sut.isComparisonPending(row))
        instant = instant.addingTimeInterval(60)
        provider.beforeFetch = nil
        sut.refreshIfNeeded()
        try await waitUntil { sut.states[row.id]?.fetchedAt == instant }
        XCTAssertEqual(provider.fetches, ["work", "work"])
    }

    func testManualTabRefreshWithAutomaticOffSkipsRateLimitedAccountAndKeepsOtherServicesIdle() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory)])
        let codex = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("codex-other", .directory)])
        let start = Date()
        var clock = start
        let sut = controller([claude, codex], automatic: { false }, now: { clock })
        defer { sut.stop() }
        claude.failuresByReference["first"] = UsageAccountFetchError.rateLimited(retryAfter: 600)
        await sut.discoverAndWait()
        let first = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory)?.reference == "first" })
        let second = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory)?.reference == "second" })
        sut.setMultiAccountEnabled(true, for: .claude)
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { sut.states[second.id]?.fetchedAt != nil && codex.fetches.count == 1 }
        XCTAssertEqual(sut.states[first.id]?.consecutiveFailures, 1)

        clock = start.addingTimeInterval(25)
        sut.refreshIfNeeded(force: true, service: .claude)
        try await waitUntil { sut.states[second.id]?.fetchedAt == clock }
        XCTAssertEqual(claude.fetches.filter { $0 == "first" }.count, 1)
        XCTAssertEqual(claude.fetches.filter { $0 == "second" }.count, 2)
        XCTAssertEqual(codex.fetches, ["codex-other"])
    }

    func testSlowComparisonDoesNotBlockAnotherAccountOrDuplicateItsOwnRequest() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory)])
        let gate = UsageAccountFetchGate()
        provider.beforeFetch = { if $0 == "first" { await gate.wait() } }
        let sut = controller([provider])
        defer { sut.stop() }
        await sut.discoverAndWait()
        let first = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory)?.reference == "first" })
        let second = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.directory)?.reference == "second" })
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states[second.id]?.fetchedAt != nil }
        XCTAssertNil(sut.states[first.id]?.fetchedAt)
        XCTAssertTrue(sut.isComparisonPending(first))
        sut.refreshIfNeeded(force: true, service: .claude)
        await gate.resume()
        try await waitUntil { sut.states[first.id]?.fetchedAt != nil }
        XCTAssertEqual(provider.fetches.sorted(), ["first", "second"])
    }

    func testManualTabRefreshTakesAnAvailableSlotAheadOfAutomaticComparisons() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory)])
        let codex = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("codex-work", .directory)])
        let first = UsageAccountFetchGate()
        let second = UsageAccountFetchGate()
        claude.beforeFetch = { reference in
            if reference == "first" { await first.wait() } else { await second.wait() }
        }
        var automatic = false
        let sut = controller([claude, codex], automatic: { automatic })
        defer { sut.stop() }
        var prefs = sut.preferences
        prefs[.claude].isMultiAccountEnabled = true
        prefs[.codex].isMultiAccountEnabled = true
        XCTAssertTrue(sut.commitPreferences(prefs, intent: .user).accepted)
        await sut.discoverAndWait()
        let codexRow = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })

        automatic = true
        sut.refreshIfNeeded(force: true, service: .codex)
        try await waitUntil { sut.states[codexRow.id]?.fetchedAt != nil }
        XCTAssertEqual(codex.fetches, ["codex-work"])
        await first.resume()
        await second.resume()
    }

    func testManualTabRefreshCanConfirmAnotherManagedClaudeLogin() async throws {
        let path = AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
        let owner = UsageAccountIdentity(accountID: "fixture", organizationID: "company")
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), (path, .directory)], menuBarTarget: "live")
        provider.identities[path] = owner
        let sut = controller([provider], automatic: { false })
        defer { sut.stop() }
        var preferences = sut.preferences
        preferences.managedClaudeLogins[path] = owner
        XCTAssertTrue(sut.commitPreferences(preferences, intent: .user).accepted)
        provider.failure = UsageAccountFetchError.manualRefreshRequired
        await sut.discoverAndWait()
        let row = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity == owner })
        sut.refresh(soon: row)
        try await waitUntil { sut.states[row.id]?.issue == .manualRefreshRequired && !sut.isComparisonPending(row) }

        provider.failure = nil
        sut.refreshIfNeeded(force: true, service: .claude)
        try await waitUntil { sut.states[row.id]?.fetchedAt != nil }
        XCTAssertEqual(provider.fetches, [path, path])
        XCTAssertEqual(provider.interactiveFetches, [false, true])
    }

    func testAutomaticRefreshOffStillAllowsSingleExplicitAccountRecheck() async throws {
        let codex = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory)])
        var automatic = true
        let sut = controller([codex], automatic: { automatic })
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { codex.fetches.count == 2 }
        codex.fetches.removeAll()
        automatic = false
        codex.accountRoles.append(("third", .directory))
        await sut.discoverAndWait()
        let first = try XCTUnwrap(sut.accounts[.codex]?.first { $0.sources.contains { $0.reference == "first" } })
        sut.refreshIfNeeded()
        sut.refresh(soon: first)
        try await waitUntil { !codex.fetches.isEmpty }
        XCTAssertEqual(codex.fetches, ["first"])

        automatic = true
        sut.refreshIfNeeded()
        try await waitUntil { codex.fetches.count == 2 }
        XCTAssertEqual(codex.fetches, ["first", "third"])
    }

    func testArchivedClaudeAccountRequiresExplicitSettingsSelectionToReturnToMenuBar() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("web", .web)], menuBarTarget: "live")
        let sut = controller([claude])
        await sut.discoverAndWait()
        let web = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web) != nil })
        sut.setArchived(true, web)

        sut.selectMenuBarAccount(web.id, for: .claude)
        XCTAssertTrue(sut.isArchived(web))
        XCTAssertEqual(claude.menuBarTarget, "live")

        sut.showInMenuBar(web)
        XCTAssertFalse(sut.isArchived(web))
        let snapshot = RuntimeProviderSnapshot(
            service: .claude, credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false)
        let presentation = sut.comparisonPresentation(provider: claude, runtime: snapshot, basis: .used)
        XCTAssertEqual(presentation.rows.filter { $0.menuBarSelection == .selected }.map(\.id), [web.id])
    }

    func testClaudeWebRetryAfterFollowsAnOrganizationBetweenComparisonAndMenuBar() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("web-a", .web), ("web-b", .web)])
        claude.identities = [
            "web-a": .init(accountID: "owner", organizationID: "A"),
            "web-b": .init(accountID: "owner", organizationID: "B"),
        ]
        claude.failure = ClaudeWebUsageRateLimit(retryAfter: 120, organizationID: "A")
        let sut = controller([claude])
        await sut.discoverAndWait()
        let a = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity.organizationID == "A" })
        let b = try XCTUnwrap(sut.accounts[.claude]?.first { $0.identity.organizationID == "B" })
        let scopeA = ServerRetryScope.claudeWeb(reference: "web-a", organization: "A")
        let scopeB = ServerRetryScope.claudeWeb(reference: "web-b", organization: "B")

        // A comparison response can delay the same binding on the menu bar.
        sut.setArchived(true, b)
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states[a.id]?.consecutiveFailures == 1 }
        XCTAssertNotNil(sut.serverRetryDeadline(for: scopeA))
        XCTAssertNil(sut.serverRetryDeadline(for: .claudeWeb(reference: "web-a", organization: "B")))
        XCTAssertNil(sut.serverRetryDeadline(for: scopeB))

        // A menu bar response can delay the same binding once it becomes a comparison row.
        sut.recordServerRetry(120, for: scopeB)
        sut.setArchived(false, b)
        sut.refreshIfNeeded(force: true)
        let wait = ContinuousClock.now.advanced(by: .milliseconds(50))
        try await Task.sleep(until: wait, clock: .continuous)
        XCTAssertEqual(claude.fetches, ["web-a"])

        sut.recordServerRetry(180, for: .claudeWeb(reference: "web-a", organization: nil))
        XCTAssertNotNil(sut.serverRetryDeadline(for: .claudeWeb(reference: "web-a", organization: "B")))
        XCTAssertNil(sut.serverRetryDeadline(for: .claudeWeb(reference: "another-login", organization: "A")))
    }

    func testExplicitCLIRecheckReadsOnlyItsRowWhileComparisonIsDisabled() async throws {
        let provider = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory)])
        let sut = controller([provider])
        await sut.discoverAndWait()
        let first = try XCTUnwrap(sut.accounts[.codex]?.first { $0.source(.directory)?.reference == "first" })
        let second = try XCTUnwrap(sut.accounts[.codex]?.first { $0.source(.directory)?.reference == "second" })
        XCTAssertFalse(sut.isMultiAccountEnabled(.codex))
        sut.requestReconnect(service: .codex, accountID: first.id)
        sut.recheckCLILogin(first)
        sut.recheckCLILogin(first)
        sut.refreshIfNeeded()
        sut.refreshIfNeeded(force: true)
        try await waitUntil { sut.states[first.id]?.fetchedAt != nil }

        XCTAssertEqual(provider.fetches, ["first"])
        XCTAssertNil(sut.states[second.id])
        XCTAssertFalse(sut.isMultiAccountEnabled(.codex))
    }

    func testCLIRecheckWhileDisablingComparisonSurvivesAQueuedPeriodicRead() async throws {
        let provider = FakeAccountProvider(
            service: .codex,
            accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory), ("third", .directory)])
        let sut = controller([provider])
        let firstGate = UsageAccountFetchGate()
        let secondGate = UsageAccountFetchGate()
        provider.beforeFetch = { reference in
            if reference == "first" { await firstGate.wait() }
            if reference == "second" { await secondGate.wait() }
        }
        await sut.discoverAndWait()
        let third = try XCTUnwrap(sut.accounts[.codex]?.first { $0.source(.directory)?.reference == "third" })
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { provider.fetches.count == 2 }
        sut.setMultiAccountEnabled(false, for: .codex)
        sut.recheckCLILogin(third)
        await firstGate.resume()
        await secondGate.resume()
        try await waitUntil { sut.states[third.id]?.fetchedAt != nil }

        XCTAssertEqual(provider.fetches.sorted(), ["first", "second", "third"])
        XCTAssertFalse(sut.isMultiAccountEnabled(.codex))
    }

    func testRetryAfterBlocksBulkPermissionAndSingleAccountRecheck() async throws {
        let codex = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("first", .directory)])
        codex.failure = UsageAccountFetchError.rateLimited(retryAfter: 300)
        let sut = controller([codex])
        await sut.discoverAndWait()
        let first = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { sut.states[first.id]?.consecutiveFailures == 1 }

        sut.refreshIfNeeded(force: true)
        sut.grantPermission(for: first)
        sut.refresh(soon: first)

        codex.failure = nil
        codex.accountRoles.append(("second", .directory))
        await sut.discoverAndWait()
        let second = try XCTUnwrap(sut.accounts[.codex]?.first { $0.sources.contains { $0.reference == "second" } })
        sut.refresh(soon: second)
        try await waitUntil { sut.states[second.id]?.fetchedAt != nil }
        XCTAssertEqual(codex.fetches, ["first", "second"])
    }

    func testStopCancelsTheRunningBatchAndAllQueuedRefreshes() async throws {
        let codex = FakeAccountProvider(
            service: .codex, accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory)])
        let firstGate = UsageAccountFetchGate()
        let secondGate = UsageAccountFetchGate()
        var cancelled = Set<String>()
        codex.beforeFetch = { reference in
            if reference == "first" { await firstGate.wait() }
            if reference == "second" { await secondGate.wait() }
            if Task.isCancelled { cancelled.insert(reference) }
        }
        let sut = controller([codex])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { codex.fetches.count == 2 }
        codex.accountRoles.append(("third", .directory))
        await sut.discoverAndWait()
        let third = try XCTUnwrap(sut.accounts[.codex]?.first { $0.sources.contains { $0.reference == "third" } })
        sut.refresh(soon: third)
        sut.stop()
        await firstGate.resume()
        await secondGate.resume()
        try await waitUntil { cancelled.count == 2 }

        XCTAssertEqual(codex.fetches.sorted(), ["first", "second"])
        XCTAssertTrue(sut.states.values.allSatisfy { $0.fetchedAt == nil })
    }

    func testNonRuntimeWebReplacementRefreshesNewReferenceWithoutWaitingForTimer() async throws {
        let owner = UsageAccountIdentity(accountID: "nathan", organizationID: "team")
        let provider = FakeAccountProvider(service: .claude, accounts: [("live", .defaultLogin), ("web-old", .web)])
        provider.identities = ["web-old": owner, "web-new": owner, "web-spare": owner]
        provider.failure = UsageAccountFetchError.loginExpired
        let sut = controller([provider])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states["claude:nathan|team"]?.issue == .loginExpired }
        provider.failure = nil
        provider.accountRoles = [("live", .defaultLogin), ("web-spare", .web), ("web-new", .web)]
        await sut.adoptWebSessionReplacement(oldReference: "web-old", newReference: "web-new")
        XCTAssertEqual(provider.fetches, ["web-old", "web-new"])
        XCTAssertNil(sut.states["claude:nathan|team"]?.issue)
        XCTAssertEqual(sut.states["claude:nathan|team"]?.usage?.fiveHour?.usedPercent, 10)
        XCTAssertFalse(provider.fetches.contains("live"))
    }

    func testReplacementRefreshIsNotLostBehindOldQueuedFetch() async throws {
        let owner = UsageAccountIdentity(accountID: "nathan", organizationID: "team")
        let provider = FakeAccountProvider(service: .claude, accounts: [("live", .defaultLogin), ("web-old", .web)])
        provider.identities = ["web-old": owner, "web-new": owner]
        let gate = ReplacementFetchGate()
        provider.beforeFetch = { reference in if reference == "web-old" { await gate.wait() } }
        let sut = controller([provider])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { provider.fetches == ["web-old"] }
        let previousDiscoveries = provider.discoveries
        provider.accountRoles = [("live", .defaultLogin), ("web-new", .web)]
        let replacement = Task {
            await sut.adoptWebSessionReplacement(oldReference: "web-old", newReference: "web-new")
        }
        try await waitUntil { provider.discoveries > previousDiscoveries }
        await gate.release()
        await replacement.value
        XCTAssertEqual(provider.fetches, ["web-old", "web-new"])
        XCTAssertNil(sut.states["claude:nathan|team"]?.issue)
        XCTAssertNotNil(sut.states["claude:nathan|team"]?.fetchedAt)
    }

    func testAccountMismatchWaitsForTheNextIntervalBeforeFetchingAgain() async throws {
        let codex = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        codex.failure = UsageAccountFetchError.accountChanged
        let sut = controller([codex])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { codex.fetches.count == 1 }
        await sut.discoverAndWait()
        sut.refreshIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(codex.fetches.count, 1)
    }

    func testMissingExecutableKeepsOtherAccountNumbersAndReportsItsCause() async throws {
        let claude = FakeAccountProvider(service: .claude, accounts: [("live", .defaultLogin), ("other", .directory)])
        let sut = controller([claude])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states.values.contains { $0.fetchedAt != nil } }
        let previousDate = try XCTUnwrap(sut.states.values.first?.fetchedAt)
        claude.failure = UsageAccountFetchError.executableNotFound

        sut.refreshIfNeeded(force: true)
        try await waitUntil { sut.states.values.contains { $0.issue == .executableNotFound } }

        let state = try XCTUnwrap(sut.states.values.first)
        XCTAssertEqual(state.status(isArchived: false), .executableNotFound)
        XCTAssertEqual(state.usage?.fiveHour?.usedPercent, 10)
        XCTAssertEqual(state.fetchedAt, previousDate)
    }

    func testFirstFailureWithoutDataIsReportedAsFailed() async throws {
        let codex = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        codex.failure = UsageAccountFetchError.unavailable
        let sut = controller([codex])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { !sut.states.isEmpty }

        let state = try XCTUnwrap(sut.states.values.first)
        XCTAssertEqual(state.status(isArchived: false), .failed)
        XCTAssertNil(state.fetchedAt)
    }

    func testHidingMenuBarAccountMovesMenuBarToReplacement() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("app", .web)], menuBarTarget: "cli")
        let sut = controller([claude])
        await sut.discoverAndWait()
        let cli = try XCTUnwrap(sut.orderedAccounts(for: .claude).first { $0.id.hasSuffix("cli") })

        XCTAssertTrue(sut.canHide(cli))
        sut.setHidden(true, cli)
        try await waitUntil { claude.menuBarTarget == "app" }
        XCTAssertTrue(sut.isHidden(cli))
    }

    func testMenuBarDefaultAppliesUntilUserChoosesAnotherAccountElsewhere() async throws {
        let claude = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("app", .web)], menuBarTarget: "cli")
        claude.preferredDefault = "app"
        let sut = controller([claude])
        await sut.discoverAndWait()
        try await waitUntil { claude.menuBarTarget == "app" }
        // 저장소가 바뀌면 다시 찾기가 불린다. 앱이 바꾼 것이라 사용자 선택으로 보지 않는다.
        await sut.discoverAndWait()

        // 다른 경로(예: Claude Code 다시 연결)로 메뉴바 계정을 바꾸면 그 선택을 지킨다.
        claude.menuBarTarget = "cli"
        await sut.discoverAndWait()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(claude.menuBarTarget, "cli")
    }

    func testLearnedIdentityCarriesNameAndStateToAccountKeyedID() async throws {
        let claude = FakeAccountProvider(service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)])
        let sut = controller([claude])
        await sut.discoverAndWait()
        let web = try XCTUnwrap(sut.orderedAccounts(for: .claude).first { $0.source(.web) != nil })
        sut.rename(web, to: "업무")

        claude.identities["web"] = UsageAccountIdentity(accountID: "u", organizationID: "o", email: "w@example.com")
        await sut.discoverAndWait()

        let renamed = try XCTUnwrap(sut.orderedAccounts(for: .claude).first { $0.source(.web) != nil })
        XCTAssertEqual(renamed.id, "claude:u|o")
        XCTAssertEqual(sut.displayName(for: renamed), "업무")
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("시간 안에 조건을 만족하지 못했습니다") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
final class FakeAccountProvider: UsageAccountProvider, UsageAccountMenuBarPolicy {
    let service: PopoverService
    let cliName = "Fake"
    let configDirectoryVariable = "FAKE_HOME"
    let addMethods: [UsageAccountAddMethod] = [.folder]
    var managedDirectoryRoot: URL?
    var managedRevisions: [String: String] = [:]

    func managedLoginRevision(at folder: URL) -> ManagedLoginRevision? {
        guard accountRoles.contains(where: { $0.0 == folder.path }), let identity = identities[folder.path] else {
            return nil
        }
        return ManagedLoginRevision(identity: identity, revision: managedRevisions[folder.path] ?? "original")
    }

    var menuBar: (any UsageAccountMenuBarPolicy)? { hasMenuBar ? self : nil }

    private let hasMenuBar: Bool
    var accountRoles: [(String, UsageAccountSource.Role)]
    var identities: [String: UsageAccountIdentity] = [:]
    var menuBarTarget: String?
    var preferredDefault: String?
    var fetches: [String] = []
    var interactiveFetches: [Bool] = []
    var displayPayload: RuntimeProviderPayload?
    var revision: String?
    var fetchDelay: Duration?
    var beforeFetch: (@MainActor (String) async -> Void)?
    var failure: Error?
    var failuresByReference: [String: Error] = [:]
    var returnedIdentities: [String: UsageAccountIdentity] = [:]
    var learnedIdentities: [String: UsageAccountIdentity] = [:]
    var validateBinding: (@MainActor (UsageAccountFetchBinding) async throws -> Void)?
    private(set) var validations = 0
    private(set) var discoveries = 0

    init(service: PopoverService, accounts: [(String, UsageAccountSource.Role)], menuBarTarget: String? = nil) {
        self.service = service
        self.accountRoles = accounts
        self.menuBarTarget = menuBarTarget
        self.hasMenuBar = menuBarTarget != nil
    }

    func discoveryInput(directories: [String], knownIdentities: [String: UsageAccountIdentity])
        -> UsageAccountDiscoveryInput
    {
        discoveries += 1
        return UsageAccountDiscoveryInput(
            directories: directories,
            webLogins: accountRoles.map {
                UsageAccountWebLogin(id: $0.0, identity: identities[$0.0] ?? knownIdentities[$0.0] ?? .init())
            })
    }

    nonisolated func candidates(_ input: UsageAccountDiscoveryInput) -> [UsageAccountCandidate] {
        let roles: [String: UsageAccountSource.Role] = [
            "cli": .defaultLogin, "live": .defaultLogin, "c-live": .defaultLogin, "x-live": .defaultLogin,
        ]
        return input.webLogins.map { login in
            UsageAccountCandidate(
                source: .init(
                    role: roles[login.id]
                        ?? (login.id == "app" || login.id == "web" || login.id.hasPrefix("web-") ? .web : .directory),
                    reference: login.id),
                identity: login.identity)
        }
    }

    func badgeHelp(for role: UsageAccountSource.Role) -> String { "" }

    func isRuntime(_ account: UsageAccount) -> Bool {
        if hasMenuBar { return account.sources.contains { $0.reference == menuBarTarget } }
        return account.isDefaultLogin
    }

    func runtimeUsage(from snapshot: RuntimeProviderSnapshot) -> UsageAccountUsage? { nil }

    func fetchUsage(for account: UsageAccount, interactive: Bool) async throws -> UsageAccountFetchResult {
        fetches.append(account.sources[0].reference)
        interactiveFetches.append(interactive)
        await beforeFetch?(account.sources[0].reference)
        if let fetchDelay { try await Task.sleep(for: fetchDelay) }
        let source = account.sources[0]
        if let failure = failuresByReference[source.reference] ?? failure { throw failure }
        let identity = returnedIdentities[source.reference] ?? account.identity
        return UsageAccountFetchResult(
            usage: UsageAccountUsage(fiveHour: .init(usedPercent: 10, resetsAt: nil)),
            binding: .init(account: .init(source: source, identity: identity), credentialRevision: revision),
            displayPayload: displayPayload,
            learnedIdentity: learnedIdentities[source.reference].map { (source.reference, $0) })
    }

    func validateFetchBinding(_ binding: UsageAccountFetchBinding) async throws {
        validations += 1
        try await validateBinding?(binding)
    }

    var permitsDirectorySwitch = false
    func canSwitch(to account: UsageAccount) -> Bool { permitsDirectorySwitch && account.source(.directory) != nil }
    func switchPlan(for account: UsageAccount, name: String) -> UsageAccountSwitchPlan {
        UsageAccountSwitchPlan(message: "", confirmTitle: "", terminatesRunningApps: false)
    }
    func switchDefault(to account: UsageAccount, plan: UsageAccountSwitchPlan) async throws {}

    var currentTarget: String? { menuBarTarget }
    func target(for account: UsageAccount) -> String? { account.sources.first?.reference }
    var rejectMenuBarSwitch = false
    func show(_ target: String) {
        if !rejectMenuBarSwitch { menuBarTarget = target }
    }

    func defaultChoice(among visible: [UsageAccount]) -> UsageAccountMenuBarDefault? {
        guard let preferredDefault, let account = visible.first(where: { target(for: $0) == preferredDefault }) else {
            return nil
        }
        return UsageAccountMenuBarDefault(preferred: .init(account: account, origin: "앱"), alternative: nil)
    }

    func replacement(among visible: [UsageAccount]) -> UsageAccount? { visible.first { !isRuntime($0) } }
}

final class UsageAccountSourceTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        // Foundation keeps macOS's /var alias even after resolvingSymlinksInPath().
        let temporaryDirectory = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temporaryDirectory) }
        home = URL(fileURLWithPath: String(cString: temporaryDirectory), isDirectory: true)
            .appendingPathComponent("accounts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func write(_ object: Any, to path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    func testManagedCodexRevisionPinsCredentialContentsAndFileIdentity() throws {
        let root = home.appendingPathComponent("managed", isDirectory: true)
        let folder = root.appendingPathComponent("owner", isDirectory: true)
        let auth = CodexHomeAccount.authFile(in: folder)
        try write(
            ["tokens": ["access_token": "fixture-token", "account_id": "workspace"]], to: "managed/owner/auth.json")
        let original = try XCTUnwrap(CodexHomeAccount.managedLoginRevision(home: folder, root: root))
        XCTAssertEqual(original.identity.organizationID, "workspace")

        let data = try Data(contentsOf: auth)
        try data.write(to: auth, options: .atomic)
        let replacement = try XCTUnwrap(CodexHomeAccount.managedLoginRevision(home: folder, root: root))
        XCTAssertNotEqual(replacement.revision, original.revision)
        XCTAssertEqual(replacement.identity, original.identity)

        try write(
            ["tokens": ["access_token": "updated-token", "account_id": "workspace"]], to: "managed/owner/auth.json")
        XCTAssertNotEqual(
            CodexHomeAccount.managedLoginRevision(home: folder, root: root)?.revision, replacement.revision)
        let link = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertNil(CodexHomeAccount.managedLoginRevision(home: link, root: root))
    }

    func testManagedCodexDeletionRejectsSymlinkedStorageAncestor() throws {
        try write(
            ["tokens": ["access_token": "fixture", "account_id": "workspace"]], to: "external/root/owner/auth.json")
        let external = home.appendingPathComponent("external", isDirectory: true)
        let link = home.appendingPathComponent("channel", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        let root = link.appendingPathComponent("root", isDirectory: true)
        let folder = root.appendingPathComponent("owner", isDirectory: true)
        let realRoot = external.appendingPathComponent("root", isDirectory: true)
        let revision = try XCTUnwrap(
            CodexHomeAccount.managedLoginRevision(
                home: realRoot.appendingPathComponent("owner", isDirectory: true), root: realRoot))

        XCTAssertNil(CodexHomeAccount.managedLoginRevision(home: folder, root: root))
        XCTAssertEqual(
            CodexHomeAccount.trashManagedLogin(
                home: folder, root: root, expected: revision,
                trash: { _ in
                    XCTFail("An external folder must never be sent to Trash")
                }), .changed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: CodexHomeAccount.authFile(in: folder).path))
    }

    func testManagedCodexDeletionRestoresReplacementCapturedAfterLastCheck() throws {
        try write(["tokens": ["access_token": "original", "account_id": "first"]], to: "root/owner/auth.json")
        try write(["tokens": ["access_token": "replacement", "account_id": "second"]], to: "replacement/auth.json")
        let root = home.appendingPathComponent("root", isDirectory: true)
        let folder = root.appendingPathComponent("owner", isDirectory: true)
        let held = home.appendingPathComponent("held", isDirectory: true)
        let replacement = home.appendingPathComponent("replacement", isDirectory: true)
        let revision = try XCTUnwrap(CodexHomeAccount.managedLoginRevision(home: folder, root: root))

        let result = CodexHomeAccount.trashManagedLogin(
            home: folder, root: root, expected: revision,
            beforeCapture: {
                try FileManager.default.moveItem(at: folder, to: held)
                try FileManager.default.moveItem(at: replacement, to: folder)
            },
            trash: { _ in XCTFail("A replacement must never be sent to Trash") })

        XCTAssertEqual(result, .changed)
        XCTAssertEqual(CodexHomeAccount.identity(home: folder)?.organizationID, "second")
        XCTAssertEqual(CodexHomeAccount.identity(home: held)?.organizationID, "first")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["owner"])
    }

    func testManagedCodexRestartRestoresAnInterruptedMoveWhenOriginalSlotIsFree() throws {
        let (root, folder, staged) = try stageInterruptedCodexLogin()
        let newLogin = home.appendingPathComponent("new-login", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: newLogin)

        XCTAssertEqual(CodexHomeAccount.recoverManagedLoginMoves(root: root), [])
        XCTAssertEqual(CodexHomeAccount.identity(home: folder)?.organizationID, "first")
        XCTAssertEqual(CodexHomeAccount.identity(home: newLogin)?.organizationID, "second")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
    }

    func testManagedCodexRestartPreservesBothLoginsWhenOriginalSlotIsOccupied() throws {
        let (root, folder, staged) = try stageInterruptedCodexLogin()

        XCTAssertEqual(CodexHomeAccount.recoverManagedLoginMoves(root: root).map(\.path), [staged.path])
        XCTAssertEqual(CodexHomeAccount.identity(home: folder)?.organizationID, "second")
        XCTAssertEqual(CodexHomeAccount.identity(home: staged)?.organizationID, "first")
    }

    func testManagedCodexRestartIgnoresAnUnmarkedStagingDirectory() throws {
        let stagingName = ".pending-trash-\(UUID().uuidString)"
        try write(
            ["tokens": ["access_token": "unmarked", "account_id": "other"]], to: "root/\(stagingName)/owner/auth.json")
        let root = home.appendingPathComponent("root", isDirectory: true)

        XCTAssertEqual(CodexHomeAccount.recoverManagedLoginMoves(root: root), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("owner").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(stagingName).path))
    }

    private func stageInterruptedCodexLogin() throws -> (root: URL, folder: URL, staged: URL) {
        try write(["tokens": ["access_token": "original", "account_id": "first"]], to: "root/owner/auth.json")
        let root = home.appendingPathComponent("root", isDirectory: true)
        let folder = root.appendingPathComponent("owner", isDirectory: true)
        let revision = try XCTUnwrap(CodexHomeAccount.managedLoginRevision(home: folder, root: root))

        let result = CodexHomeAccount.trashManagedLogin(
            home: folder, root: root, expected: revision,
            trash: { staged in
                XCTAssertNotEqual(staged, folder)
                XCTAssertEqual(CodexHomeAccount.identity(home: staged)?.organizationID, "first")
                try self.write(["tokens": ["access_token": "new", "account_id": "second"]], to: "root/owner/auth.json")
                throw CocoaError(.fileWriteNoPermission)
            })

        let recovery: URL? = if case .retained(let location) = result { location } else { nil }
        let staged = try XCTUnwrap(recovery, "Missing the login recovery location")
        XCTAssertEqual(CodexHomeAccount.identity(home: folder)?.organizationID, "second")
        XCTAssertEqual(CodexHomeAccount.identity(home: staged)?.organizationID, "first")
        return (root, folder, staged)
    }

    func testClaudeSiblingFoldersExposeIdentityFromTheirOwnProfile() throws {
        try write(
            ["oauthAccount": ["accountUuid": "acc", "organizationUuid": "org", "emailAddress": "lab@example.com"]],
            to: ".claude-lab/.claude.json")
        try write(["projects": [:]], to: ".claude-empty/.claude.json")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".claudebar"), withIntermediateDirectories: true)

        let found = ClaudeUsageAccountProvider.siblingConfigDirectories(home: home)
        XCTAssertEqual(found.map(\.lastPathComponent), [".claude-empty", ".claude-lab"])
        XCTAssertNil(ClaudeCodeLoginSlot.folderSlot(found[0], home: home).identity())
        let identity = try XCTUnwrap(ClaudeCodeLoginSlot.folderSlot(found[1], home: home).identity())
        XCTAssertEqual(identity.mergeKey, "acc|org")
        XCTAssertEqual(identity.email, "lab@example.com")
    }

    func testDefaultSlotReadsHomeProfileAndUnscopedKeychainName() throws {
        try write(["oauthAccount": ["accountUuid": "a", "organizationUuid": "o"]], to: ".claude.json")
        let slot = ClaudeCodeLoginSlot.defaultSlot(home: home)

        XCTAssertEqual(slot.identity()?.mergeKey, "a|o")
        XCTAssertEqual(slot.keychainService, ClaudeCodeCredentialReader.defaultKeychainService)
        XCTAssertNil(slot.cliConfigDirectoryValue, "기본 로그인에 CLAUDE_CONFIG_DIR을 주면 Keychain 이름이 달라집니다")
        XCTAssertNotEqual(
            ClaudeCodeLoginSlot.folderSlot(home.appendingPathComponent(".claude-x"), home: home).keychainService,
            ClaudeCodeCredentialReader.defaultKeychainService)
    }

    func testCurrentCredentialPrefersFresherKeychainOverStaleFile() async throws {
        let slot = ClaudeCodeLoginSlot.folderSlot(home.appendingPathComponent(".claude-x"), home: home)
        try write(
            ["claudeAiOauth": ["accessToken": "file-token", "expiresAt": 1_000_000_000_000]],
            to: ".claude-x/.credentials.json")
        let fresh = #"{"claudeAiOauth":{"accessToken":"keychain-token","expiresAt":4102444800000}}"#
        var keychain = ClaudeCodeKeychain.none
        keychain.read = { _ in .payload(fresh) }

        guard case .credential(let credential) = await slot.currentCredential(interactive: false, keychain: keychain)
        else { return XCTFail("로그인을 읽지 못했습니다") }
        XCTAssertEqual(credential.accessToken, "keychain-token")
    }

    func testCurrentCredentialNeverPromptsWhenNotInteractive() async {
        let slot = ClaudeCodeLoginSlot.folderSlot(home.appendingPathComponent(".claude-y"), home: home)
        var keychain = ClaudeCodeKeychain.none
        keychain.read = { _ in .failed }
        keychain.readInteractively = { _, _ in
            XCTFail("자동 조회에서 확인 창을 띄우면 안 됩니다")
            return .cancelled
        }

        let read = await slot.currentCredential(interactive: false, keychain: keychain)
        XCTAssertEqual(read, .needsPermission)
    }

    func testCredentialParsingConvertsMillisecondExpiry() {
        let credential = ClaudeCodeCredentialReader.parseCredential(
            from: #"{"claudeAiOauth":{"accessToken":"token-value","expiresAt":1790000000000}}"#,
            source: .file(URL(fileURLWithPath: "/tmp/x")))
        XCTAssertEqual(credential?.accessToken, "token-value")
        XCTAssertEqual(credential?.expiresAt, Date(timeIntervalSince1970: 1_790_000_000))
        XCTAssertNil(ClaudeCodeCredentialReader.parseCredential(from: "{}", source: .refreshed))
    }

    func testClaudeCLIEnvironmentCarriesUserSoClaudeCodeFindsItsKeychainLogin() {
        let folder = URL(fileURLWithPath: "/tmp/.claude-work")
        let scoped = ClaudeCodeCLI.environment(configDirectoryValue: folder.path + "/", home: home)
        let main = ClaudeCodeCLI.environment(configDirectoryValue: nil, home: home)

        XCTAssertEqual(scoped["USER"], NSUserName())
        XCTAssertEqual(
            scoped["CLAUDE_CONFIG_DIR"], folder.path + "/", "Keychain 이름이 원문으로 정해지므로 끝 '/'를 지키지 않으면 다른 항목을 봅니다")
        XCTAssertEqual(main["USER"], NSUserName())
        XCTAssertNil(main["CLAUDE_CONFIG_DIR"])
        XCTAssertTrue(main["PATH"]?.contains("/opt/homebrew/bin") == true, "npm으로 설치한 CLI가 node를 찾아야 합니다")
    }

    func testCodexHomesNeedAuthFileAndSkipLookalikeFolders() throws {
        let claims = Data(#"{"email":"me@example.com"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        try write(["tokens": ["account_id": "ws-1", "id_token": "x.\(claims).y"]], to: ".codex-work/auth.json")
        try write(["tokens": [:]], to: ".codexbar/auth.json")
        let managed = home.appendingPathComponent("managed")

        let homes = CodexHomeAccount.discoverHomes(home: home, managedRoot: managed)
        XCTAssertEqual(homes.map(\.lastPathComponent), [".codex-work"])
        let identity = try XCTUnwrap(CodexHomeAccount.identity(home: homes[0]))
        XCTAssertEqual(identity.email, "me@example.com")
        XCTAssertEqual(identity.organizationID, "ws-1")
    }

    func testAppServerSnapshotMapsToUsageResponse() throws {
        let usage = try CodexHomeAccount.usageResponse(fromAppServer: [
            "accountId": "ws-1",
            "rateLimits": [
                "primary": ["usedPercent": 42, "windowDurationMins": 300, "resetsAt": 1_790_000_000],
                "secondary": ["usedPercent": 10, "windowDurationMins": 10080, "resetsAt": 1_790_500_000],
                "planType": "plus",
            ],
            "rateLimitResetCredits": ["availableCount": 1, "credits": NSNull()],
        ])
        XCTAssertEqual(usage.sessionWindow?.utilization, 42)
        XCTAssertEqual(usage.weeklyWindow?.utilization, 10)
        XCTAssertEqual(usage.planType, "plus")
        XCTAssertEqual(usage.resetCredits?.availableCount(), 1)
    }
}


extension UsageAccountsControllerTests {
    func testVerifiedRuntimeIdentityStaysWithItsPayloadAcrossDiscovery() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        let original = UsageAccountIdentity(accountID: "a", organizationID: "team", email: "a@example.com")
        provider.identities["live"] = original
        let sut = controller([provider])
        await sut.discoverAndWait()
        let previous = try XCTUnwrap(sut.accounts[.codex]?.first(where: \.isDefaultLogin))
        sut.rename(previous, to: "원래 계정")
        let confirmed = UsageAccountCandidate(
            source: .init(role: .defaultLogin, reference: "live"),
            identity: .init(accountID: "b", organizationID: "team", email: "b@example.com"))

        sut.bindRuntimeAccount(confirmed, for: .codex)
        await sut.discoverAndWait()  // discovery is still reporting A from its earlier credential view

        let runtime = try XCTUnwrap(sut.orderedAccounts(for: .codex).first(where: sut.isRuntime))
        XCTAssertEqual(runtime.id, "codex:b|team")
        XCTAssertEqual(runtime.identity.email, "b@example.com")
        XCTAssertEqual(sut.preferences.aliases[previous.id], "원래 계정")
        XCTAssertNotEqual(sut.alias(for: runtime), "원래 계정")
    }

    func testQueuedArchivedAccountIsSkippedUntilUnarchived() async throws {
        let provider = FakeAccountProvider(
            service: .codex,
            accounts: [("live", .defaultLogin), ("first", .directory), ("second", .directory), ("third", .directory)])
        let firstGate = UsageAccountFetchGate()
        let secondGate = UsageAccountFetchGate()
        provider.beforeFetch = { reference in
            if reference == "first" { await firstGate.wait() }
            if reference == "second" { await secondGate.wait() }
        }
        let sut = controller([provider])
        await sut.discoverAndWait()
        let third = try XCTUnwrap(sut.accounts[.codex]?.first { $0.sources.first?.reference == "third" })
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { provider.fetches.count == 2 }
        sut.setArchived(true, third)
        await firstGate.resume()
        await secondGate.resume()
        try await waitUntil { sut.states.values.contains { $0.fetchedAt != nil } }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(provider.fetches.sorted(), ["first", "second"])
        XCTAssertNil(sut.states[third.id])
        sut.setArchived(false, third)
        try await waitUntil { provider.fetches.contains("third") }
        XCTAssertEqual(provider.fetches.sorted(), ["first", "second", "third"])
    }
}

private actor UsageAccountFetchGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false
    func wait() async {
        guard !resumed else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func resume() {
        resumed = true
        continuation?.resume()
        continuation = nil
    }
}

extension UsageAccountsControllerTests {
    func testSwitchDetectionUsesPhysicalLoginWhileDisplayedPayloadStillBelongsToPreviousAccount() async throws {
        let suite = "UsageAccountsControllerTests.physical.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        let previous = UsageAccountIdentity(accountID: "a", organizationID: "team", email: "a@example.com")
        let next = UsageAccountIdentity(accountID: "b", organizationID: "team", email: "b@example.com")
        provider.identities["live"] = previous
        provider.identities["other"] = next
        var notices: [String] = []
        let sut = UsageAccountsController(
            providers: [provider], defaults: defaults, notifyAccountChange: { _, body in notices.append(body) },
            isServiceEnabled: { _ in true })
        await sut.discoverAndWait()
        sut.bindRuntimeAccount(
            .init(source: .init(role: .defaultLogin, reference: "live"), identity: previous), for: .codex)
        let destination = try XCTUnwrap(sut.accounts[.codex]?.first { $0.identity == next })
        provider.identities["live"] = next
        let switchError = await sut.switchDefault(
            to: destination, plan: .init(message: "fixture", confirmTitle: "fixture", terminatesRunningApps: false))
        XCTAssertNil(switchError)
        XCTAssertEqual(sut.preferences[.codex].expectedDefault, next)
        XCTAssertNil(sut.revertedSwitch[.codex])
        XCTAssertEqual(notices, [])
        XCTAssertEqual(sut.orderedAccounts(for: .codex).first(where: sut.isRuntime)?.identity, previous)
        // 실제 로그인이 다시 A로 바뀐 뒤에만 되돌림을 알린다.
        provider.identities["live"] = previous
        await sut.discoverAndWait()
        XCTAssertNil(sut.preferences[.codex].expectedDefault)
        XCTAssertNotNil(sut.revertedSwitch[.codex])
        XCTAssertEqual(notices.count, 1)
    }
}

extension UsageAccountsControllerTests {
    func testMergedWebAndCLILabelsCannotDetachVerifiedRuntimeQuota() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("app", .web), ("other", .directory)])
        let identity = UsageAccountIdentity(accountID: "user", organizationID: "team")
        provider.identities["live"] = identity
        provider.identities["app"] = .init(
            accountID: "user", organizationID: "team", email: "a@example.com", organizationName: "Team")
        let sut = controller([provider])
        await sut.discoverAndWait()
        let candidate = UsageAccountCandidate(source: .init(role: .defaultLogin, reference: "live"), identity: identity)
        sut.bindRuntimeAccount(candidate, for: .claude)
        await sut.discoverAndWait()
        let merged = try XCTUnwrap(sut.accounts[.claude]?.first { $0.id == "claude:user|team" })
        XCTAssertEqual(merged.identity.email, "a@example.com")
        XCTAssertEqual(merged.identity.organizationName, "Team")
        XCTAssertEqual(merged.roles, [.defaultLogin, .web])
        XCTAssertTrue(sut.isRuntime(merged))
        XCTAssertTrue(merged.matches(candidate))
        XCTAssertFalse(merged.matches(.init(source: candidate.source, identity: .init())))
        XCTAssertFalse(
            merged.matches(
                .init(
                    source: candidate.source,
                    identity: .init(accountID: "user", organizationID: "other", email: "a@example.com"))))
    }
}

extension UsageAccountsControllerTests {
    private var ownerA: UsageAccountIdentity { .init(accountID: "a", organizationID: "team", email: "a@example.com") }
    private var ownerB: UsageAccountIdentity { .init(accountID: "b", organizationID: "team", email: "b@example.com") }

    func testAccountChangedClearsPublishedComparisonUntilOwnershipIsRevalidated() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = ownerA
        let sut = controller([provider])
        await sut.discoverAndWait()
        let account = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { sut.states[account.id]?.status(isArchived: false) == .current }

        provider.validateBinding = { _ in throw UsageAccountFetchError.accountChanged }
        sut.refresh(soon: account)
        try await waitUntil { provider.discoveries >= 2 }
        XCTAssertNil(sut.states[account.id]?.usage)

        let gate = UsageAccountFetchGate()
        provider.validateBinding = { _ in await gate.wait() }
        sut.refresh(soon: account)
        try await waitUntil { provider.validations == 3 }
        XCTAssertNil(sut.states[account.id]?.usage)
        await gate.resume()
        try await waitUntil { sut.states[account.id]?.status(isArchived: false) == .current }
    }

    func testChangedDirectoryOwnerIsNeverAppliedToTheCapturedAccount() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = ownerA
        provider.returnedIdentities["other"] = ownerB
        let sut = controller([provider])
        await sut.discoverAndWait()
        let captured = try XCTUnwrap(sut.accounts[.codex]?.first { !$0.isDefaultLogin })
        provider.beforeFetch = { _ in provider.identities["other"] = self.ownerB }
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil {
            provider.discoveries >= 2 && sut.accounts[.codex]?.contains { $0.identity == self.ownerB } == true
        }
        XCTAssertNil(sut.states[captured.id]?.usage)
        XCTAssertNil(sut.states["codex:b|team"]?.usage)
    }

    func testPartialEmailOwnerCannotAcceptAnotherUsersQuota() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = .init(email: "a@example.com")
        provider.returnedIdentities["other"] = ownerB
        let sut = controller([provider])
        await sut.discoverAndWait()
        let captured = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { provider.discoveries >= 2 }
        XCTAssertNil(sut.states[captured.id]?.usage)
        XCTAssertNil(sut.states["claude:b|team"]?.usage)
    }

    func testLateQuotaIsRejectedWhenDiscoveryChangesTheSourceOwner() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = ownerA
        let oldRead = UsageAccountFetchGate()
        let newRead = UsageAccountFetchGate()
        provider.beforeFetch = { [weak provider] _ in
            if provider?.fetches.count == 1 { await oldRead.wait() } else { await newRead.wait() }
        }
        let sut = controller([provider])
        defer { sut.stop() }
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { provider.fetches.count == 1 }
        provider.identities["other"] = ownerB
        await sut.discoverAndWait()
        await oldRead.resume()
        try await waitUntil { provider.fetches.count == 2 }
        XCTAssertEqual(provider.validations, 1)
        XCTAssertNil(sut.states["codex:a|team"]?.usage)
        XCTAssertNil(sut.states["codex:b|team"]?.usage)
        await newRead.resume()
        try await waitUntil { sut.states["codex:b|team"]?.usage != nil }
    }

    func testSourceOwnerIsCheckedAgainAfterAsynchronousCredentialValidation() async throws {
        let provider = FakeAccountProvider(service: .codex, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = ownerA
        let validation = UsageAccountFetchGate()
        let newRead = UsageAccountFetchGate()
        provider.validateBinding = { _ in await validation.wait() }
        provider.beforeFetch = { [weak provider] _ in
            if provider?.fetches.count == 2 { await newRead.wait() }
        }
        let sut = controller([provider])
        defer { sut.stop() }
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .codex)
        try await waitUntil { provider.validations == 1 }
        provider.identities["other"] = ownerB
        await sut.discoverAndWait()
        await validation.resume()
        try await waitUntil { provider.fetches.count == 2 }
        XCTAssertNil(sut.states["codex:a|team"]?.usage)
        XCTAssertNil(sut.states["codex:b|team"]?.usage)
        await newRead.resume()
        try await waitUntil { sut.states["codex:b|team"]?.usage != nil }
    }

    func testUnknownWebOwnerIsLearnedBeforeItsQuotaAndAliasArePublished() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        provider.returnedIdentities["web"] = ownerB
        provider.learnedIdentities["web"] = ownerB
        let sut = controller([provider])
        await sut.discoverAndWait()
        let unknown = try XCTUnwrap(sut.accounts[.claude]?.first { $0.source(.web) != nil })
        sut.rename(unknown, to: "업무")
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states["claude:b|team"]?.usage != nil }
        let learned = try XCTUnwrap(sut.accounts[.claude]?.first { $0.id == "claude:b|team" })
        XCTAssertEqual(learned.identity, ownerB)
        XCTAssertEqual(sut.displayName(for: learned), "업무")
        XCTAssertEqual(sut.preferences.knownIdentities["web"], ownerB)
        XCTAssertNil(sut.states[unknown.id])
        XCTAssertEqual(sut.states[learned.id]?.usage?.fiveHour?.usedPercent, 10)
    }

    func testFirstLearnedSecondarySourceDoesNotOverwriteSharedRuntimeUsage() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("cli", .defaultLogin), ("web", .web)], menuBarTarget: "cli")
        provider.identities["cli"] = ownerB
        provider.returnedIdentities["web"] = ownerB
        let sut = controller([provider])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { provider.validations == 1 }
        try await waitUntil { sut.accounts[.claude]?.count == 1 }
        XCTAssertEqual(sut.accounts[.claude]?.count, 1)
        XCTAssertTrue(sut.accounts[.claude]?.first.map(sut.isRuntime) == true)
        XCTAssertNil(sut.states["claude:b|team"]?.usage)
    }

    func testKnownIdentityAllowsDisplayEmailChangeButKeepsWorkspaceBoundary() {
        let source = UsageAccountSource(role: .directory, reference: "fixture")
        let changedEmail = UsageAccountFetchBinding(
            account: .init(
                source: source, identity: .init(accountID: "a", organizationID: "team", email: "alias@example.com")),
            credentialRevision: nil)
        XCTAssertTrue(changedEmail.matchesOwner(of: ownerA))
        XCTAssertFalse(
            changedEmail.matchesOwner(of: .init(accountID: "a", organizationID: "other", email: "alias@example.com")))
        XCTAssertFalse(changedEmail.matchesOwner(of: .init(email: "b@example.com")))
        XCTAssertFalse(changedEmail.matchesOwner(of: .init(accountID: "b")))
        XCTAssertTrue(changedEmail.matchesOwner(of: .init()))
    }
}

extension UsageAccountsControllerTests {
    func testPartialDirectoryOwnerChangeClearsTheSameSourceIDCachedQuota() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = .init(email: "a@example.com")
        let sut = controller([provider])
        await sut.discoverAndWait()
        let original = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states[original.id]?.usage != nil }
        provider.identities["other"] = .init(email: "b@example.com")
        await sut.discoverAndWait()
        let changed = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        XCTAssertEqual(changed.id, original.id, "The stored ID format remains source-based for partial owners")
        XCTAssertEqual(changed.identity.email, "b@example.com")
        XCTAssertNil(sut.states[changed.id]?.usage)
    }

    func testCanonicalOwnerDisplayEmailChangePreservesItsCachedQuota() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.identities["other"] = ownerA
        let sut = controller([provider])
        await sut.discoverAndWait()
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states["claude:a|team"]?.usage != nil }
        provider.identities["other"] = .init(accountID: "a", organizationID: "team", email: "alias@example.com")
        await sut.discoverAndWait()
        XCTAssertEqual(sut.states["claude:a|team"]?.usage?.fiveHour?.usedPercent, 10)
    }
}

extension UsageAccountsControllerTests {
    func testUnknownDirectoryFirstLearnKeepsVerifiedOwnerAndQuotaAcrossIncompleteDiscovery() async throws {
        let provider = FakeAccountProvider(
            service: .claude, accounts: [("live", .defaultLogin), ("other", .directory)])
        provider.returnedIdentities["other"] = ownerA
        let sut = controller([provider])
        await sut.discoverAndWait()
        let unknown = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        sut.rename(unknown, to: "업무")
        sut.setMultiAccountEnabled(true, for: .claude)
        try await waitUntil { sut.states["claude:a|team"]?.usage != nil }
        await sut.discoverAndWait()
        let learned = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        XCTAssertEqual(learned.identity, ownerA)
        XCTAssertEqual(sut.displayName(for: learned), "업무")
        XCTAssertEqual(sut.states[learned.id]?.usage?.fiveHour?.usedPercent, 10)
        provider.identities["other"] = .init(email: "b@example.com")
        await sut.discoverAndWait()
        let replaced = try XCTUnwrap(sut.accounts[.claude]?.first { !$0.isDefaultLogin })
        XCTAssertEqual(replaced.identity.email, "b@example.com")
        XCTAssertNil(sut.states[replaced.id]?.usage)
    }
}

private actor ReplacementFetchGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
