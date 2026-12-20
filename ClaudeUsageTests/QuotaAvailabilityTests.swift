import AppKit
import Foundation
import XCTest
@testable import ClaudeUsage

@MainActor
final class QuotaAvailabilityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_150_000)

    func testStaleAccountDoesNotBecomeCurrentUntilARetrySucceeds() {
        let payload = RuntimeProviderPayload.claude(
            .init(
                fiveHour: .init(utilization: 0, resetsAt: nil), sevenDay: .init(utilization: 100, resetsAt: nil)))
        var state = RuntimeProviderState()
        func snapshot() -> RuntimeProviderSnapshot {
            RuntimeProviderSnapshot(
                service: .claude, payload: state.lastSuccessfulPayload,
                error: state.lastAttemptError, isLoading: state.isLoading, lastUpdated: state.lastSuccessfulAt,
                credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false,
                consecutiveFailures: state.consecutiveFailures)
        }
        RuntimeProviderRefreshCoordinator.applySuccess(state: &state, payload: payload, updatedAt: now)
        for _ in 0..<StaleDataPolicy.consecutiveFailures {
            _ = RuntimeProviderRefreshCoordinator.applyFailure(
                state: &state, error: .serverError(503), minimumInterval: 0)
        }
        XCTAssertEqual(RuntimeProviderRefreshCoordinator.prepareForRefresh(state: &state, force: true), .start)
        XCTAssertTrue(snapshot().isLoading)
        XCTAssertEqual(snapshot().accountRowStatus(hasUsage: true), .stale)
        XCTAssertNil(snapshot().quotaAvailability(now: now).row(legacyKey: "fiveHour"))
        RuntimeProviderRefreshCoordinator.applySuccess(state: &state, payload: payload, updatedAt: now)
        XCTAssertEqual(snapshot().accountRowStatus(hasUsage: true), .current)
        XCTAssertNotNil(snapshot().quotaAvailability(now: now).row(legacyKey: "fiveHour"))
    }

    func testHiddenClaudeWeeklyBlocksSessionAndFableWithoutChangingMeasurements() throws {
        let usage = try decode(
            ClaudeUsageResponse.self,
            """
            {"five_hour":{"utilization":0},"seven_day":{"utilization":100},
             "limits":[{"group":"weekly","kind":"weekly_scoped","percent":11,
                        "scope":{"model":{"display_name":"Fable"}}}]}
            """)
        let limits = UsageLimitCatalog.claude(usage)
        let session = try XCTUnwrap(limits.first { $0.periodSeconds == 18_000 })
        let weekly = try XCTUnwrap(limits.first { $0.scope == "seven_day" })
        let fable = try XCTUnwrap(limits.first(where: \.isModelScoped))
        let availability = QuotaAvailability(limits: limits, now: now)
        let projection = MenuBarQuotaProjection(
            selection: .init(percentageIDs: [session.id], gaugeIDs: [session.id]),
            limits: limits, basis: .remaining, timeFormat: .remaining, availability: availability)
        XCTAssertEqual(projection.gauges.first?.percentage, 100)
        XCTAssertEqual(projection.gauges.first?.indicator, .exhausted)
        XCTAssertEqual(projection.percentageText, "100%")
        XCTAssertEqual(availability[session.id]?.blockers.map(\.limitID), [weekly.id])
        XCTAssertEqual(availability[fable.id]?.indicator, .exhausted)
        XCTAssertEqual(availability.row(for: weekly.id)?.isExhausted, true)
        XCTAssertEqual(availability.row(for: session.id)?.isExhausted, false)
    }

    func testModelOnlyExhaustionDoesNotBlockClaudeSession() throws {
        let usage = try decode(
            ClaudeUsageResponse.self,
            """
            {"five_hour":{"utilization":0},"seven_day":{"utilization":10},
             "limits":[{"group":"weekly","kind":"weekly_scoped","percent":100,
                        "scope":{"model":{"display_name":"Fable"}}}]}
            """)
        let limits = UsageLimitCatalog.claude(usage)
        let availability = QuotaAvailability(limits: limits, now: now)
        XCTAssertNil(availability.row(legacyKey: "fiveHour"))
        XCTAssertEqual(limits.first(where: \.isModelScoped).flatMap { availability[$0.id]?.indicator }, .exhausted)
    }

    func testCodexWeeklyOnlyAndNamedBucketRemainIndependent() throws {
        let usage = try decode(
            CodexUsageResponse.self,
            """
            {"rate_limit":{"primary_window":{"used_percent":100,"limit_window_seconds":604800}},
             "additional_rate_limits":[{"metered_feature":"spark","limit_name":"Spark",
                 "rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":604800}}}]}
            """)
        let limits = UsageLimitCatalog.codex(usage)
        let availability = QuotaAvailability(limits: limits, now: now)
        XCTAssertFalse(usage.hasSessionWindow)
        XCTAssertEqual(availability.row(legacyKey: "base", slot: "primary")?.isExhausted, true)
        let spark = try XCTUnwrap(limits.first(where: \.isModelScoped))
        XCTAssertNil(availability[spark.id])
        let workspace = QuotaAvailability(limits: limits, accountRestriction: "워크스페이스 크레딧 소진", now: now)
        XCTAssertEqual(workspace[spark.id]?.blockers.first?.title, "워크스페이스 크레딧 소진")
        XCTAssertEqual(workspace[spark.id]?.canUsePaidCredits, false)
    }

    func testAntigravityMapperWarnsOnlyWithinAffectedModelFamily() throws {
        let snapshot = AntigravityQuotaSnapshot(
            identity: nil, plan: nil,
            lanes: [
                agyLane(.geminiFiveHour, scope: .gemini, cadence: .fiveHour, remaining: 1),
                agyLane(.geminiWeekly, scope: .gemini, cadence: .weekly, remaining: 0),
                agyLane(.thirdPartyFiveHour, scope: .thirdPartyModels, cadence: .fiveHour, remaining: 0.6),
            ], decodeIssues: [], provenance: .init(transport: .cliUsageReport, accountIdentity: nil), fetchedAt: now)
        let mapped = AntigravityQuotaPresentationMapper.map(snapshot: snapshot, settings: .default, now: now)
        let lanes = mapped.allGroups.flatMap(\.lanes)
        XCTAssertEqual(lanes.first { $0.id == .geminiFiveHour }?.quota?.status.indicator, .exhausted)
        XCTAssertEqual(lanes.first { $0.id == .geminiWeekly }?.quota?.isExhausted, true)
        XCTAssertNil(lanes.first { $0.id == .thirdPartyFiveHour }?.quota)
    }

    func testRefreshingPreviouslyStaleReadingsDoesNotReviveOldWarnings() throws {
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 0, resetsAt: nil),
            sevenDay: .init(utilization: 100, resetsAt: nil))
        let snapshot = RuntimeProviderSnapshot(
            service: .claude, payload: .claude(usage), isLoading: true, lastUpdated: now,
            credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false,
            consecutiveFailures: 2)
        XCTAssertNil(snapshot.quotaAvailability(now: now).row(legacyKey: "fiveHour"))

        let agy = AntigravityQuotaSnapshot(
            identity: nil, plan: nil,
            lanes: [agyLane(.geminiWeekly, scope: .gemini, cadence: .weekly, remaining: 0)],
            decodeIssues: [], provenance: .init(transport: .cliUsageReport, accountIdentity: nil), fetchedAt: now)
        let state = AntigravityPresentationState.refreshing(previous: agy)
        guard
            case .content(let stale) = AntigravityQuotaPresentationMapper.map(
                state: state, settings: .default, marksStale: true, now: now
            ),
            case .content(let current) = AntigravityQuotaPresentationMapper.map(
                state: state, settings: .default, marksStale: false, now: now
            )
        else { return XCTFail("Expected retained AGY readings") }
        XCTAssertNil(stale.allGroups.first?.lanes.first?.quota)
        XCTAssertEqual(current.allGroups.first?.lanes.first?.quota?.status.indicator, .exhausted)
    }

    func testResetBoundaryStaleValueAndRoundingDoNotDeclareExhaustion() throws {
        let reset = ISO8601DateFormatter().string(from: now)
        let usage = try decode(
            ClaudeUsageResponse.self,
            """
            {"five_hour":{"utilization":99.8},"seven_day":{"utilization":100,"resets_at":"\(reset)"}}
            """)
        let limits = UsageLimitCatalog.claude(usage)
        let session = try XCTUnwrap(limits.first)
        let afterReset = QuotaAvailability(limits: limits, now: now)
        XCTAssertNil(afterReset[session.id])
        XCTAssertEqual(afterReset.row(legacyKey: "weekly")?.isResetPending, true)
        XCTAssertNil(QuotaAvailability(limits: limits, isCurrent: false, now: now)[session.id])
        XCTAssertNil(QuotaAvailability(limits: [session], now: now)[session.id])
        let stillExhausted = QuotaAvailability(limits: limits, paidCoverage: .shared, now: now.addingTimeInterval(-1))
        XCTAssertEqual(stillExhausted[session.id]?.indicator, .exhausted)
        XCTAssertEqual(stillExhausted[session.id]?.canUsePaidCredits, true)
    }

    func testElapsedSessionKeepsWeeklyMeasurementAndHidesItsOwnValueInBothMenuBarModes() throws {
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 24, resetsAt: ISO8601DateFormatter().string(from: now)),
            sevenDay: .init(utilization: 8, resetsAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(60))))
        let limits = UsageLimitCatalog.claude(usage)
        let session = try XCTUnwrap(limits.first { $0.legacyKey == "fiveHour" })
        let weekly = try XCTUnwrap(limits.first { $0.legacyKey == "weekly" })
        for current in [true, false] {
            let quota = QuotaAvailability(limits: limits, isCurrent: current, now: now)
            XCTAssertEqual(quota.row(for: session.id)?.isResetPending, true)
            XCTAssertNil(quota.row(for: weekly.id))
            let text = MenuBarQuotaProjection(
                selection: .init(percentageIDs: [session.id, weekly.id]), limits: limits, basis: .remaining,
                timeFormat: .remaining, availability: quota, showsGauges: false)
            XCTAssertEqual(text.percentageText, "?·92%")
            XCTAssertTrue(text.tooltip.contains("5시간: 초기화 확인 중"))
            XCTAssertFalse(text.tooltip.contains("76%"))
            let gauge = MenuBarQuotaProjection(
                selection: .init(gaugeIDs: [session.id, weekly.id]), limits: limits, basis: .remaining,
                timeFormat: .remaining, availability: quota)
            XCTAssertEqual(gauge.gauges.map(\.indicator), [.checking, nil])
        }
    }

    func testClosedPopoverKeepsOnlyTheSelectedAccountPresentationDeadline() {
        let comparisonReset = now.addingTimeInterval(60)
        let selectedReset = now.addingTimeInterval(120)
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 43, resetsAt: ISO8601DateFormatter().string(from: selectedReset)),
            sevenDay: nil)
        let model = PopoverViewModel()
        model.update(snapshots: [
            .init(
                service: .claude, payload: .claude(usage), lastUpdated: now,
                credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false,
            )
        ])
        model.multiAccount[.claude] = .init(
            service: .claude,
            rows: [
                .init(
                    id: "comparison", service: .claude, name: "Comparison", status: .current, usage: nil,
                    fetchedAt: now, isRuntime: false, basis: .used, comparisonExpiresAt: comparisonReset,
                )
            ])
        XCTAssertEqual(model.nextUsagePresentationDeadline(after: now, includesComparisons: true), comparisonReset)
        XCTAssertEqual(model.nextUsagePresentationDeadline(after: now, includesComparisons: false), selectedReset)
    }

    func testSelectedUsageAndResetArePreservedWhenWeeklyQuotaBlocksTheSession() throws {
        let short = "2033-05-18T04:00:00Z"
        let long = "2033-05-21T11:00:00Z"
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 1, resetsAt: short),
            sevenDay: .init(utilization: 100, resetsAt: long))
        let limits = UsageLimitCatalog.claude(usage)
        let session = try XCTUnwrap(limits.first { $0.legacyKey == "fiveHour" })
        let weekly = try XCTUnwrap(limits.first { $0.legacyKey == "weekly" })
        let assessment = QuotaAvailability(limits: limits, now: now)
        let projection = MenuBarQuotaProjection(
            selection: .init(percentageIDs: [session.id], resetIDs: [session.id]),
            limits: limits, basis: .remaining, timeFormat: .h24, availability: assessment, showsGauges: false)
        let sessionReset = try XCTUnwrap(session.resetAt)
        let weeklyReset = try XCTUnwrap(weekly.resetAt)
        let expected = TimeFormatter.formatResetTime(
            from: sessionReset, isWeekly: false, style: .h24, includeDateIfNotToday: false)
        XCTAssertEqual(projection.percentageText, "99%")
        XCTAssertEqual(projection.resetText, try XCTUnwrap(expected))
        XCTAssertNotEqual(
            projection.resetText,
            TimeFormatter.formatResetTime(
                from: weeklyReset, isWeekly: true, style: .h24, includeDateIfNotToday: false))
        XCTAssertEqual(assessment[session.id]?.blockers.first?.resetAt, weeklyReset)
        XCTAssertTrue(projection.tooltip.contains("주간 소진"))
    }

    func testExhaustedQuotaKeepsUsedAndRemainingNumbersWithoutInventingAReset() throws {
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 100, resetsAt: nil), sevenDay: nil)
        let limits = UsageLimitCatalog.claude(usage)
        let session = try XCTUnwrap(limits.first)
        let assessment = QuotaAvailability(limits: limits, now: now)
        for (basis, expected) in [(UsageValueBasis.remaining, "0%"), (.used, "100%")] {
            let projection = MenuBarQuotaProjection(
                selection: .init(percentageIDs: [session.id], resetIDs: [session.id], gaugeIDs: [session.id]),
                limits: limits, basis: basis, timeFormat: .remaining, availability: assessment)
            XCTAssertEqual(projection.percentageText, expected)
            XCTAssertNil(projection.resetText)
            XCTAssertEqual(projection.gauges.first?.indicator, .exhausted)
        }
    }

    func testAnUnchangedNumberRepaintsWhenAHiddenBlockerChanges() {
        let usage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 1, resetsAt: nil), sevenDay: .init(utilization: 100, resetsAt: nil))
        let limits = UsageLimitCatalog.claude(usage)
        let config = ProviderMenuBarDisplayConfig(
            kind: .claude, showIcon: false, style: .batteryBar, percentageDisplay: .none,
            showBatteryPercent: true, resetTimeDisplay: .none, timeFormat: .remaining,
            circularDisplayMode: .usage, iconMetric: .fiveHour, basisOverride: .remaining)
        func snapshot(availability: QuotaAvailability) -> MenuBarProviderSnapshot {
            MenuBarStatusComposer.claudeSnapshot(
                config: config, usage: usage, error: nil, hasAuthError: false, hasCredential: true,
                secondaryColor: .secondaryLabelColor, icon: nil, renderImages: false, availability: availability)
        }
        let before = snapshot(availability: .empty)
        let after = snapshot(availability: QuotaAvailability(limits: limits, now: now))
        XCTAssertEqual(before.text, after.text)
        XCTAssertEqual(before.resetText, after.resetText)
        XCTAssertEqual(before.renderKey.visual, after.renderKey.visual)
        XCTAssertEqual(before.renderKey.quotaIndicators, [nil])
        XCTAssertEqual(after.renderKey.quotaIndicators, [.exhausted])
        XCTAssertFalse(before.renderKey.hasSameImage(as: after.renderKey))
    }

    func testAResetOnlySelectionShowsCheckingAfterTheSelectedResetPasses() throws {
        let resetAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let usage = ClaudeUsageResponse(fiveHour: .init(utilization: 100, resetsAt: resetAt), sevenDay: nil)
        let limits = UsageLimitCatalog.claude(usage)
        let id = try XCTUnwrap(limits.first?.id)
        let projection = MenuBarQuotaProjection(
            selection: .init(resetIDs: [id]), limits: limits, basis: .remaining, timeFormat: .h24,
            availability: QuotaAvailability(limits: limits, now: now), showsGauges: false)
        XCTAssertEqual(projection.resetText, "?")
    }

    func testMenuBarPopoverAndHoverUseTheSameClaudeSnapshot() throws {
        let defaultsName = "QuotaAvailabilityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let settings = AppSettings(defaults: defaults)
        settings.popoverCompact = true
        let usage = try decode(
            ClaudeUsageResponse.self,
            """
            {"five_hour":{"utilization":0},"seven_day":{"utilization":100},
             "cedar_ember":{"eligible":true,"grants":[
                 {"id":"a","clears":["five_hour"],"resets_left":1},
                 {"id":"b","clears":["seven_day"],"resets_left":1}]}}
            """)
        let snapshot = RuntimeProviderSnapshot(
            service: .claude, payload: .claude(usage), lastUpdated: now, credentialState: .usable,
            isDetected: true, canAttemptRefresh: true, hasAuthError: false)
        let credits = ClaudeResetCreditPresentation.current(try XCTUnwrap(ResetCreditSummary.claude(usage, now: now)))
        let model = PopoverViewModel(updateRuntimeState: UpdateRuntimeState(settings: settings))
        model.update(snapshots: [snapshot], claudeResetCredits: credits)
        let layout = model.layoutWithSections(for: .claude, settings: settings)
        let weekly = try XCTUnwrap(layout.sections.first { $0.id == "weeklyLimit" })
        guard case .usage(let measurement) = weekly.payload else { return XCTFail("Expected a usage row") }
        XCTAssertEqual(measurement.percentage, 100)
        XCTAssertEqual(measurement.quota?.isExhausted, true)
        let resetSection = try XCTUnwrap(layout.sections.first { $0.kind == .resetCredits })
        XCTAssertEqual(resetSection.displayRowCount, 2)
        if case .resetCredits(let reset) = resetSection.payload {
            XCTAssertEqual(reset.rows.map(\.title), ["주간 초기화권", "5시간 초기화권"])
        }
        XCTAssertTrue(
            MenuBarHoverUsageContent.catalogProvider(
                snapshot: snapshot, settings: settings, claudeResetCredits: credits)?
                .quotaNotice?.contains("주간 소진") == true)
        let config = ProviderMenuBarDisplayConfig(
            kind: .claude, showIcon: false, style: .batteryBar, percentageDisplay: .none,
            showBatteryPercent: true, resetTimeDisplay: .none, timeFormat: .remaining,
            circularDisplayMode: .usage, iconMetric: .fiveHour, basisOverride: .remaining)
        let menu = MenuBarStatusComposer.claudeSnapshot(
            config: config, usage: usage, error: nil, hasAuthError: false, hasCredential: true,
            secondaryColor: .secondaryLabelColor, icon: nil, availability: snapshot.quotaAvailability(now: now))
        XCTAssertNotNil(menu.styleIcon)
        XCTAssertTrue(menu.accessibilityValue?.contains("주간 소진") == true)
    }

    func testWarningRendersWithinOriginalGaugeBoundsInBothLayouts() throws {
        for design in [MenuBarDesign.modern, .classic] {
            for (style, layout) in [
                (MenuBarStyle.batteryBar, MenuBarGaugeLayout.stacked), (.batteryBar, .horizontal),
                (.circular, .concentric),
            ] {
                let healthy = MenuBarGaugeValue(id: "a", title: "5시간", usedPercentage: 0, basis: .remaining)
                var blocked = healthy
                blocked.indicator = .exhausted
                func render(_ first: MenuBarGaugeValue) throws -> NSImage {
                    try XCTUnwrap(
                        MenuBarIconRenderer.gaugeListIcon(
                            [.init(value: first, color: .systemGreen), .init(value: healthy, color: .systemGreen)],
                            shape: style, layout: layout, showPercent: true, design: design))
                }
                let original = try render(healthy)
                let warning = try render(blocked)
                XCTAssertEqual(original.size, warning.size)
                XCTAssertNotEqual(original.tiffRepresentation, warning.tiffRepresentation)
            }
        }
    }

    func testStatusNumberExhaustionRetainsAReadableNumeralAndGaugeWidth() throws {
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        for basis in [UsageValueBasis.remaining, .used] {
            let gauge = MenuBarIconRenderer.Gauge(
                value: MenuBarGaugeValue(
                    id: "5h", title: "5시간", usedPercentage: 100, basis: basis, indicator: .exhausted),
                color: .labelColor, colorMode: .statusNumber)
            var image: NSImage?
            appearance.performAsCurrentDrawingAppearance {
                image = MenuBarIconRenderer.gaugeListIcon(
                    [gauge], shape: .batteryBar, layout: .horizontal, showPercent: true, design: .modern)
            }
            let rendered = try XCTUnwrap(image)
            XCTAssertEqual(rendered.size, BatteryGeometry.Layout.single.size)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(rendered.tiffRepresentation)))
            let darkFill = try XCTUnwrap(
                bitmap.colorAt(x: bitmap.pixelsWide / 7, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            XCTAssertLessThan(darkFill.redComponent, 0.25)
            let hasRedNumber = (bitmap.pixelsWide / 4..<3 * bitmap.pixelsWide / 4).contains { x in
                (bitmap.pixelsHigh / 4..<3 * bitmap.pixelsHigh / 4).contains { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.redComponent > 0.7 && color.redComponent - color.greenComponent > 0.25
                }
            }
            XCTAssertTrue(hasRedNumber)
        }
    }

    private func agyLane(
        _ id: AntigravityQuotaLaneID, scope: AntigravityQuotaScope, cadence: AntigravityQuotaCadence,
        remaining: Double
    ) -> AntigravityQuotaLane {
        .init(
            id: id, upstreamGroupID: nil, upstreamBucketID: id.rawValue, scope: scope, cadence: cadence,
            remainingFraction: remaining, resetAt: now.addingTimeInterval(3_600),
            resetDescription: nil, availability: .available)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}
