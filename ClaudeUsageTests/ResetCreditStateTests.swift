import XCTest

@testable import ClaudeUsage

final class ResetCreditStateTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "ResetCreditStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    private func summary(_ count: Int, ids: [String] = [], complete: Bool = false) -> ResetCreditSummary {
        ResetCreditSummary(
            items: ids.map { .init(id: $0, serverTitle: nil, scope: .fiveHourAndWeekly, expiresAt: nil) },
            availableCount: count, identityDetailsComplete: complete)
    }

    func testCountDecreaseAndLateDetailsAreNotNewButIncreaseIs() throws {
        try withDefaults { defaults in
            let account = "codex/a"
            func observe(_ count: Int, ids: [String] = [], complete: Bool = false) {
                ResetCreditSeenStore.observe(
                    summary: summary(count, ids: ids, complete: complete), count: count,
                    accountKey: account, defaults: defaults)
            }
            observe(2)
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
            observe(1)
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
            observe(1, ids: ["one"], complete: true)
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
            observe(2)
            XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
            observe(1)
            XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
            observe(0)
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
            observe(1)
            XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: account, defaults: defaults))
        }
    }

    func testCappedDetailsDoNotCreateNewCreditsDuringEnrichment() throws {
        try withDefaults { defaults in
            ResetCreditSeenStore.observe(
                summary: summary(3, ids: ["a"], complete: false), count: 3,
                accountKey: "a", defaults: defaults)
            ResetCreditSeenStore.observe(
                summary: summary(3, ids: ["a", "b", "c"], complete: true), count: 3,
                accountKey: "a", defaults: defaults)
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: "a", defaults: defaults))
            ResetCreditSeenStore.observe(
                summary: summary(3, ids: ["a", "b", "d"], complete: true), count: 3,
                accountKey: "a", defaults: defaults)
            XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: "a", defaults: defaults))
        }
    }

    func testAccountsAndVisibleRevisionAreIndependentAndLegacyKeyIsPreserved() throws {
        try withDefaults { defaults in
            let legacy = AppIdentifiers.defaultsKey("seenResetCredits")
            defaults.set(["codex": ["old"]], forKey: legacy)
            ResetCreditSeenStore.observe(summary: nil, count: 1, accountKey: "a", defaults: defaults)
            ResetCreditSeenStore.observe(summary: nil, count: 2, accountKey: "a", defaults: defaults)
            let first = try XCTUnwrap(
                ResetCreditSeenStore.receipt(service: .codex, accountKey: "a", defaults: defaults))
            ResetCreditSeenStore.observe(summary: nil, count: 3, accountKey: "a", defaults: defaults)
            ResetCreditSeenStore.observe(summary: nil, count: 3, accountKey: "b", defaults: defaults)
            ResetCreditSeenStore.markSeen(first, defaults: defaults)
            XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: "a", defaults: defaults))
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: "b", defaults: defaults))
            let latest = try XCTUnwrap(
                ResetCreditSeenStore.receipt(service: .codex, accountKey: "a", defaults: defaults))
            ResetCreditSeenStore.markSeen(latest, defaults: defaults)
            XCTAssertFalse(ResetCreditSeenStore.isNew(accountKey: "a", defaults: defaults))
            XCTAssertEqual(defaults.dictionary(forKey: legacy)?["codex"] as? [String], ["old"])
            ResetCreditSeenStore.remove(accountKey: "a", defaults: defaults)
            XCTAssertNil(ResetCreditSeenStore.receipt(service: .codex, accountKey: "a", defaults: defaults))
            XCTAssertNotNil(ResetCreditSeenStore.receipt(service: .codex, accountKey: "b", defaults: defaults))
        }
    }

    func testUnconfirmedAccountAndMissingCountDoNotWriteState() throws {
        try withDefaults { defaults in
            ResetCreditSeenStore.observe(summary: nil, count: 2, accountKey: nil, defaults: defaults)
            ResetCreditSeenStore.observe(summary: nil, count: nil, accountKey: "a", defaults: defaults)
            XCTAssertNil(defaults.object(forKey: ResetCreditSeenStore.key))
        }
    }

    @MainActor
    func testComparisonReceiptsFollowOwnerAndLatestVerifiedObservation() throws {
        let suite = "ResetCreditComparisonTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = UsageAccountsController(providers: [], defaults: defaults, isServiceEnabled: { _ in true })
        let a = "codex:person@example.com|workspace-a"
        let b = "codex:person@example.com|workspace-b"
        let first = Date(timeIntervalSince1970: 1)
        let second = Date(timeIntervalSince1970: 2)
        let third = Date(timeIntervalSince1970: 3)

        func payload(_ count: Int) throws -> RuntimeProviderPayload {
            var usage = try JSONDecoder().decode(CodexUsageResponse.self, from: Data("{}".utf8))
            usage.resetCredits = .init(credits: [], availableCountField: count)
            return .codex(usage)
        }
        let one = try payload(1)
        let two = try payload(2)
        for key in [a, b] {
            controller.observeResetCredits(payload: one, accountKey: key, fetchedAt: first)
            controller.observeResetCredits(payload: two, accountKey: key, fetchedAt: second)
        }
        let displayed = controller.resetCreditPresentation(
            payload: two, service: .codex, accountKey: a, fetchedAt: second, status: .current)
        XCTAssertEqual(displayed.summary?.availableCount, 2)
        XCTAssertEqual(displayed.summary?.items, [])
        XCTAssertTrue(displayed.isNew)
        let stale = controller.resetCreditPresentation(
            payload: two, service: .codex, accountKey: a, fetchedAt: second, status: .stale)
        XCTAssertEqual(stale.summary, displayed.summary)
        XCTAssertFalse(stale.isNew)
        XCTAssertNil(stale.receipt)

        guard case .codex(var fallbackUsage) = two else { return XCTFail("Expected Codex fixture") }
        fallbackUsage.resetCreditMetadata = .init(status: .loading, countIsCurrent: false)
        let fallback = controller.resetCreditPresentation(
            payload: .codex(fallbackUsage), service: .codex, accountKey: a, fetchedAt: second, status: .current)
        XCTAssertNil(fallback.summary)
        XCTAssertFalse(fallback.isNew)
        XCTAssertNil(fallback.receipt)
        let receipt = try XCTUnwrap(displayed.receipt)
        XCTAssertEqual(receipt.accountKey, a)
        ResetCreditSeenStore.markSeen(receipt, defaults: defaults)
        XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: b, defaults: defaults))

        controller.observeResetCredits(payload: nil, accountKey: b, fetchedAt: third)
        controller.observeResetCredits(payload: two, accountKey: b, fetchedAt: second)
        XCTAssertNil(
            controller.resetCreditPresentation(
                payload: two, service: .codex, accountKey: b, fetchedAt: second, status: .current
            ).receipt)
        XCTAssertNil(
            controller.resetCreditPresentation(
                payload: nil, service: .codex, accountKey: b, fetchedAt: third, status: .current
            ).summary)
        XCTAssertTrue(ResetCreditSeenStore.isNew(accountKey: b, defaults: defaults))
    }

    func testReadingOneCreditGroupCannotAcknowledgeTheOtherGroups() throws {
        let receipt = ResetCreditSeenReceipt(service: .claude, accountKey: "team", revision: 3)
        let items: [ResetCreditSummary.Item] = [
            .init(id: "a", serverTitle: nil, scope: .fiveHourAndWeekly, expiresAt: nil),
            .init(id: "b", serverTitle: nil, scope: .unknown, expiresAt: nil),
        ]
        let summary = ResetCreditSummary(items: items, availableCount: 3)
        let rows = ResetCreditRows.make(summary: summary)
        XCTAssertEqual(rows.count, 3)  // Two reported scopes and one count-only group.
        var viewed = Set(rows.map { ResetCreditVisibility.SeenRow(receipt: receipt, reading: $0.reading) })
        XCTAssertTrue(ResetCreditVisibility.hasReadInventory(summary, receipt: receipt, viewed: viewed))
        let missing = try XCTUnwrap(viewed.first)
        viewed.remove(missing)
        for other in [
            ResetCreditSeenReceipt(service: .claude, accountKey: "home", revision: 3),
            ResetCreditSeenReceipt(service: .claude, accountKey: "team", revision: 2),
        ] {
            viewed.insert(.init(receipt: other, reading: missing.reading))
        }
        XCTAssertFalse(ResetCreditVisibility.hasReadInventory(summary, receipt: receipt, viewed: viewed))
    }

    func testOnlyFullyVisibleRowInItsOwnViewportIsAcknowledged() {
        let receipt = ResetCreditSeenReceipt(service: .codex, accountKey: "a", revision: 2)
        let seen = ResetCreditVisibility.SeenRow(receipt: receipt, reading: .init(scope: nil, count: 1))
        let viewport = CGRect(x: 0, y: 10, width: 300, height: 100)
        func visible(_ frame: CGRect, compact: Bool = false) -> Set<ResetCreditVisibility.SeenRow> {
            ResetCreditVisibility.Value(
                viewports: [false: viewport],
                rows: [
                    .init(compact: compact, frame: frame, seen: seen)
                ]
            ).visibleRows
        }
        XCTAssertEqual(visible(CGRect(x: 0, y: 30, width: 300, height: 40)), [seen])
        XCTAssertTrue(visible(CGRect(x: 0, y: 90, width: 300, height: 40)).isEmpty)
        XCTAssertTrue(visible(CGRect(x: 0, y: 130, width: 300, height: 40)).isEmpty)
        XCTAssertTrue(visible(CGRect(x: 0, y: 30, width: 0, height: 40)).isEmpty)
        XCTAssertTrue(visible(CGRect(x: 0, y: 30, width: 300, height: 40), compact: true).isEmpty)
        XCTAssertTrue(ResetCreditVisibility.Value().visibleRows.isEmpty)
    }

    func testExplicitNullExpiryMeansNoExpirationWhileMissingOrCappedDetailsStayUnknown() throws {
        func decode(_ json: String) throws -> ResetCreditSummary {
            var usage = try JSONDecoder().decode(CodexUsageResponse.self, from: Data("{}".utf8))
            usage.resetCredits = try JSONDecoder().decode(CodexResetCreditsResponse.self, from: Data(json.utf8))
            return try XCTUnwrap(ResetCreditSummary.codex(usage))
        }
        XCTAssertEqual(
            try decode(#"{"available_count":1,"credits":[{"id":"a","status":"available","expires_at":null}]}"#)
                .expirationDescription(), "만료 없음")
        XCTAssertEqual(
            try decode(#"{"available_count":1,"credits":[{"id":"a","status":"available"}]}"#).expirationDescription(),
            "만료 정보 없음")
        XCTAssertEqual(
            try decode(#"{"available_count":2,"credits":[{"id":"a","status":"available","expires_at":null}]}"#)
                .expirationDescription(), "만료 정보 없음")
        let converted = try XCTUnwrap(
            CodexOwnerCLI.resetCredits(from: [
                "availableCount": 1, "credits": [["id": "a", "status": "available", "expiresAt": NSNull()]],
            ]))
        XCTAssertTrue(try XCTUnwrap(converted.credits.first).doesNotExpire)
        let roundTrip = try JSONDecoder().decode(CodexResetCreditsResponse.self, from: JSONEncoder().encode(converted))
        XCTAssertEqual(roundTrip, converted)
        XCTAssertTrue(roundTrip.hasCompleteExpirationDetails)
    }
}
