import AppKit
import XCTest
@testable import ClaudeUsage

/// Fixtures/Plans의 요금제별 응답을 디코딩해 화면에 보일 한도 행과 메뉴바 값을 기대 결과와 비교한다.
/// 표시 동작이 바뀌면 fixture의 expected를 고쳐야 하므로 변화가 diff로 드러난다.
@MainActor
final class PlanFixtureTests: XCTestCase {
    private static let plansDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Plans")

    func testClaudePlanFixtures() throws {
        for fixture in try Self.fixtures(provider: "claude") {
            let decoded = Result { try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture.response) }
            if fixture.expectsDecodeError {
                XCTAssertThrowsError(try decoded.get(), fixture.name)
                continue
            }
            let usage = try decoded.get()
            var actual: [String: Any] = [
                "rows": Self.rows(UsageLimitCatalog.claude(usage)),
                "menuBar": Dictionary(
                    uniqueKeysWithValues: Self.displays.map { key, display in
                        (key, Self.claudeMenuBarText(usage, display: display, at: fixture.date))
                    }),
            ]
            if let extra = usage.extraUsage, extra.isEnabled { actual["extraUsage"] = extra.formattedUsageLimitSummary }
            if let credits = ResetCreditSummary.claude(usage.resetGrants) {
                actual["resetCredits"] = ResetCreditRows.make(summary: credits).map { "\($0.count) \($0.title)" }
                    .joined(separator: ", ")
            }
            actual = actual.filter { fixture.expected[$0.key] != nil }
            XCTAssertEqual(NSDictionary(dictionary: actual), NSDictionary(dictionary: fixture.expected), fixture.name)
        }
    }

    func testCodexPlanFixtures() throws {
        for fixture in try Self.fixtures(provider: "codex") {
            let decoded = Result { try JSONDecoder().decode(CodexUsageResponse.self, from: fixture.response) }
            if fixture.expectsDecodeError {
                XCTAssertThrowsError(try decoded.get(), fixture.name)
                continue
            }
            let usage = try decoded.get()
            var actual: [String: Any] = [
                "rows": Self.rows(UsageLimitCatalog.codex(usage)),
                "menuBar": Dictionary(
                    uniqueKeysWithValues: Self.displays.map { key, display in
                        (key, Self.codexMenuBarText(usage, display: display, at: fixture.date))
                    }),
            ]
            if let credits = usage.credits { actual["credits"] = credits.formattedBalance }
            if let percent = usage.spendControl?.individualLimit?.usedPercent { actual["spendLimit"] = Int(percent) }
            if let notice = usage.workspaceLimitNotice { actual["notice"] = notice }
            actual = actual.filter { fixture.expected[$0.key] != nil }
            XCTAssertEqual(NSDictionary(dictionary: actual), NSDictionary(dictionary: fixture.expected), fixture.name)
        }
    }

    private struct Fixture {
        let name: String
        let response: Data
        let expected: [String: Any]
        let date: Date
        var expectsDecodeError: Bool { expected["decodeError"] as? Bool == true }
    }

    private static let displays: [(String, PercentageDisplay)] = [
        ("fiveHour", .fiveHour), ("weekly", .weekly), ("dual", .dual),
    ]

    private static func fixtures(provider: String) throws -> [Fixture] {
        let directory = plansDirectory.appendingPathComponent(provider)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty, "no \(provider) plan fixtures")
        return try files.map { url in
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], url.lastPathComponent)
            let response = try JSONSerialization.data(withJSONObject: XCTUnwrap(object["response"]))
            let expected = try XCTUnwrap(object["expected"] as? [String: Any], url.lastPathComponent)
            let metadata = try XCTUnwrap(object["meta"] as? [String: Any], url.lastPathComponent)
            let date = try XCTUnwrap(metadata["date"] as? String, url.lastPathComponent)
            let instant = try XCTUnwrap(TimeFormatter.parseISO8601(date + "T00:00:00Z"), url.lastPathComponent)
            return Fixture(name: url.lastPathComponent, response: response, expected: expected, date: instant)
        }
    }

    private static func rows(_ limits: [UsageLimit]) -> [String] {
        limits.map { limit in
            "\(limit.title)=\(limit.usedPercentage.map { String(Int($0.rounded())) } ?? "nil")"
        }
    }

    private static func config(_ kind: AppProviderKind, display: PercentageDisplay) -> ProviderMenuBarDisplayConfig {
        ProviderMenuBarDisplayConfig(
            kind: kind, showIcon: false, style: .none, percentageDisplay: display, showBatteryPercent: false,
            resetTimeDisplay: .none, timeFormat: .h24, circularDisplayMode: .usage, iconMetric: .fiveHour,
            colorMode: .always)
    }

    private static func claudeMenuBarText(_ usage: ClaudeUsageResponse, display: PercentageDisplay, at date: Date)
        -> String
    {
        let limits = UsageLimitCatalog.claude(usage)
        return MenuBarStatusComposer.claudeSnapshot(
            config: config(.claude, display: display), usage: usage, error: nil, hasAuthError: false,
            hasCredential: true, secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false,
            availability: QuotaAvailability(limits: limits, now: fixtureObservationDate(date, limits: limits))
        ).text
    }

    private static func codexMenuBarText(_ usage: CodexUsageResponse, display: PercentageDisplay, at date: Date)
        -> String
    {
        let limits = UsageLimitCatalog.codex(usage)
        return MenuBarStatusComposer.codexSnapshot(
            config: config(.codex, display: display), usage: usage, error: nil, hasAuthError: false,
            isAuthenticated: true, secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false,
            availability: QuotaAvailability(
                limits: limits, accountRestriction: usage.workspaceLimitNotice,
                now: fixtureObservationDate(date, limits: limits))
        ).text
    }

    // Synthetic responses can use reset timestamps earlier than their documentation date.
    private static func fixtureObservationDate(_ date: Date, limits: [UsageLimit]) -> Date {
        guard let reset = limits.compactMap(\.resetAt).min() else { return date }
        return min(date, reset.addingTimeInterval(-1))
    }
}
