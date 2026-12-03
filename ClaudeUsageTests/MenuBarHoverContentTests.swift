import AppKit
import SwiftUI
import XCTest
@testable import ClaudeUsage

@MainActor
final class MenuBarHoverContentTests: XCTestCase {
    func testDefaultTableUsesTheActualBasisAndAgyDoesNotBreakColumns() throws {
        try withSettings { settings, _ in
            settings.usageDisplayMode = .remaining
            let provider = try XCTUnwrap(
                MenuBarHoverUsageContent.catalogProvider(snapshot: self.snapshot(), settings: settings))
            XCTAssertEqual(provider.items.map(\.value), ["75%", "60%"])
            XCTAssertTrue(MenuBarHoverUsageContent(providers: [provider]).usesCommonColumns)
            let agy = MenuBarHoverUsageContent.Provider(
                kind: .antigravity, basis: .remaining,
                items: [
                    .init(id: "gemini.5h", title: "Gemini 5시간", compactTitle: "Gemini 5시간", value: "42%")
                ])
            let combined = MenuBarHoverUsageContent(providers: [provider, agy])
            XCTAssertTrue(combined.usesCommonColumns)
            XCTAssertEqual(combined.catalogProviders, [provider])
            XCTAssertEqual(combined.listProviders, [agy])
            settings.usageDisplayMode = .used
            XCTAssertEqual(
                MenuBarHoverUsageContent.catalogProvider(snapshot: self.snapshot(), settings: settings)?.items.map(
                    \.value), ["25%", "40%"])
        }
    }

    func testMissingFieldStaysUnknownAndCustomOrderStaysInAList() throws {
        try withSettings { settings, _ in
            let onlyWeekly = ClaudeUsageResponse(fiveHour: nil, sevenDay: UsageWindow(utilization: 40, resetsAt: nil))
            let provider = try XCTUnwrap(
                MenuBarHoverUsageContent.catalogProvider(snapshot: self.snapshot(usage: onlyWeekly), settings: settings)
            )
            XCTAssertEqual(provider.items[0].value, "미확인")
            XCTAssertTrue(provider.items[0].isUnknown)
            XCTAssertNotEqual(provider.items[0].value, provider.items[1].value)
            let reordered = [
                PopoverItemConfig(id: "weeklyLimit", visible: true), .init(id: "currentSession", visible: true),
            ]
            try settings.setDisplayItems(reordered, for: .claude, surface: .hover)
            let custom = try XCTUnwrap(
                MenuBarHoverUsageContent.catalogProvider(snapshot: self.snapshot(), settings: settings))
            XCTAssertEqual(custom.items.map(\.id), ["weeklyLimit", "currentSession"])
            XCTAssertFalse(MenuBarHoverUsageContent(providers: [custom]).usesCommonColumns)
        }
    }

    func testSingleAccountPopoverAndCustomHoverShareResetCreditStates() throws {
        try withSettings { settings, _ in
            settings.separateCompactConfig = true
            let id = "claudeResetCredits"
            let order = ["weeklyLimit", id, "currentSession"]
            let items =
                order.map { PopoverItemConfig(id: $0, visible: true) } + [
                    .init(id: "modelUsage", visible: false), .init(id: "overageUsage", visible: false),
                ]
            settings.setPopoverItems(items, for: .claude)
            settings.setCompactPopoverItems(items, for: .claude)
            try settings.setDisplayItems(items, for: .claude, surface: .hover)

            let lastConfirmedAt = Date(timeIntervalSince1970: 1_764_000_000)
            let historical = ClaudeResetCreditPresentation.lastConfirmed(count: 3, at: lastConfirmedAt)
            let historyText = "마지막 확인 3개 / \(lastConfirmedAt.formatted(date: .abbreviated, time: .shortened))"
            let fixtures: [(presentation: ClaudeResetCreditPresentation, text: String, isUnknown: Bool)] = [
                (.unknown, "미확인", true),
                (.current(.init(items: [], availableCount: 3)), "3개", false),
                (historical, historyText, false),
                (.current(.init(items: [], availableCount: 0)), "0개", false),
            ]
            let model = PopoverViewModel()
            let runtime = snapshot(usage: usageWithCredits(8))
            for fixture in fixtures {
                model.update(snapshots: [runtime], claudeResetCredits: fixture.presentation)
                for density in [PopoverDensity.standard, .compact] {
                    let sections = model.displaySections(for: .claude, density: density, settings: settings)
                    XCTAssertEqual(sections.map(\.id), order)
                    switch try XCTUnwrap(sections.first { $0.id == id }).payload {
                    case .resetCredits(let credits):
                        XCTAssertEqual("\(credits.summary.availableCount)개", fixture.text)
                    case .status(let status):
                        XCTAssertEqual(status.statusText, fixture.text)
                    default:
                        XCTFail("Expected one reset-credit section")
                    }
                }
                let provider = try XCTUnwrap(
                    MenuBarHoverUsageContent.catalogProvider(
                        snapshot: runtime, settings: settings, claudeResetCredits: fixture.presentation))
                XCTAssertEqual(provider.items.map(\.id), order)
                let item = try XCTUnwrap(provider.items.first { $0.id == id })
                XCTAssertEqual(item.value, fixture.text)
                XCTAssertEqual(item.isUnknown, fixture.isUnknown)
            }

            let hidden = items.map { PopoverItemConfig(id: $0.id, visible: $0.visible && $0.id != id) }
            settings.setPopoverItems(hidden, for: .claude)
            settings.setCompactPopoverItems(hidden, for: .claude)
            try settings.setDisplayItems(hidden, for: .claude, surface: .hover)
            for density in [PopoverDensity.standard, .compact] {
                XCTAssertFalse(
                    model.displaySections(for: .claude, density: density, settings: settings)
                        .contains { $0.id == id })
            }
            XCTAssertFalse(
                try XCTUnwrap(
                    MenuBarHoverUsageContent.catalogProvider(
                        snapshot: runtime, settings: settings, claudeResetCredits: historical)
                ).items.contains { $0.id == id })
        }
    }

    func testSelectedResetCreditsKeepVerifiedBadgeDuringRefreshAndScopeItToTheOwner() throws {
        for managed in [false, true] {
            try withSettings { _, defaults in
                let identity = UsageAccountIdentity(accountID: "one-user", organizationID: "personal")
                let reference =
                    managed
                    ? AppStoragePaths.claudeAccountsDirectory().appendingPathComponent(UUID().uuidString).path
                    : "/fixture/default-claude"
                let owner = UsageAccountCandidate(
                    source: .init(role: managed ? .directory : .defaultLogin, reference: reference), identity: identity)
                if managed {
                    var preferences = UsageAccountPreferences()
                    preferences.managedClaudeLogins[reference] = identity
                    preferences[.claude].menuBarAccountID = UsageAccount.id(
                        service: .claude, identity: owner.identity, source: owner.source)
                    preferences.save(to: defaults)
                }
                let controller = UsageAccountsController(
                    providers: [], defaults: defaults, isServiceEnabled: { _ in true })
                controller.bindRuntimeAccount(owner, for: .claude)
                let observedAt = Date(timeIntervalSince1970: 1_764_000_000)
                let refreshedAt = observedAt.addingTimeInterval(30)
                let other = UsageAccountCandidate(
                    source: .init(role: .defaultLogin, reference: "/fixture/different-claude"),
                    identity: .init(accountID: "one-user", organizationID: "company"))
                @MainActor func runtime(
                    _ account: UsageAccountCandidate, fetchedAt: Date,
                    isLoading: Bool = false, unverified: Bool = false
                ) -> RuntimeProviderSnapshot {
                    .init(
                        service: .claude, payload: .claude(usageWithCredits(8)), isLoading: isLoading,
                        lastUpdated: fetchedAt, credentialState: .usable, isDetected: true,
                        canAttemptRefresh: true, hasAuthError: false, lastSuccessfulMetadata: .init(account: account),
                        cachedAccountObservation: managed && isLoading ? .stale : nil,
                        isClaudeDisplayPreviewUnverified: unverified)
                }
                controller.recordClaudeCreditReading(
                    owner, payload: .claude(usageWithCredits(2)), now: observedAt.addingTimeInterval(-25))
                controller.recordClaudeCreditReading(owner, payload: .claude(usageWithCredits(3)), now: observedAt)
                let reading = controller.selectedClaudeResetCredits(
                    for: runtime(owner, fetchedAt: observedAt, isLoading: true), now: refreshedAt)
                XCTAssertEqual(reading.presentation.currentSummary?.availableCount, 3)
                XCTAssertNotNil(reading.receipt)
                XCTAssertEqual(
                    MenuBarResetCreditBadge.resolve(
                        summary: reading.presentation.currentSummary, isNew: reading.receipt != nil, mode: .always)?
                        .count, 3)

                let unverified = controller.selectedClaudeResetCredits(
                    for: runtime(owner, fetchedAt: observedAt, isLoading: true, unverified: true), now: refreshedAt)
                XCTAssertEqual(unverified.presentation, .lastConfirmed(count: 3, at: observedAt))
                XCTAssertNil(unverified.receipt)
                let wrongOwner = controller.selectedClaudeResetCredits(
                    for: runtime(other, fetchedAt: observedAt, isLoading: true), now: refreshedAt)
                XCTAssertEqual(wrongOwner.presentation, .unknown)
                XCTAssertNil(wrongOwner.receipt)

                controller.recordClaudeCreditReading(owner, payload: nil, now: refreshedAt)
                let failed = controller.selectedClaudeResetCredits(
                    for: runtime(owner, fetchedAt: refreshedAt), now: refreshedAt)
                XCTAssertEqual(failed.presentation, .lastConfirmed(count: 3, at: observedAt))
                XCTAssertNil(failed.receipt)

                controller.recordClaudeCreditReading(owner, payload: .claude(usageWithCredits(0)), now: refreshedAt)
                let zero = controller.selectedClaudeResetCredits(
                    for: runtime(owner, fetchedAt: refreshedAt), now: refreshedAt)
                XCTAssertEqual(zero.presentation.currentSummary?.availableCount, 0)
                XCTAssertNil(zero.receipt)
            }
        }
    }

    func testFetchFailureKeepsPreviousValuesAndHoverDoesNotWrite() throws {
        try withSettings { settings, defaults in
            let before = defaults.dictionaryRepresentation() as NSDictionary
            let previous = try XCTUnwrap(
                MenuBarHoverUsageContent.catalogProvider(
                    snapshot: self.snapshot(error: .networkError("fixture connection failure")), settings: settings))
            XCTAssertEqual(previous.stateText, "조회 실패 / 이전 값")
            XCTAssertEqual(previous.items.count, 2)
            XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, before)
        }
    }

    func testStaleSelectedAccountKeepsUsageWithoutShowingCurrentExhaustion() throws {
        try withSettings { settings, _ in
            let now = Date()
            let usage = ClaudeUsageResponse(
                fiveHour: UsageWindow(utilization: 25, resetsAt: nil),
                sevenDay: UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(900).ISO8601Format()))
            let current = snapshot(usage: usage)
            XCTAssertEqual(current.quotaAvailability(now: now).row(legacyKey: "fiveHour")?.status.indicator, .exhausted)
            for isLoading in [false, true] {
                let cached = RuntimeProviderSnapshot(
                    service: .claude, payload: .claude(usage), isLoading: isLoading,
                    lastUpdated: now.addingTimeInterval(-360), credentialState: .usable,
                    isDetected: true, canAttemptRefresh: true, hasAuthError: false, cachedAccountObservation: .stale)
                XCTAssertNil(cached.quotaAvailability(now: now).row(legacyKey: "fiveHour"))
                XCTAssertNil(cached.quotaAvailability(now: now).row(legacyKey: "weekly"))

                let config = try XCTUnwrap(settings.menuBarDisplayConfig(for: .claude))
                let menu = MenuBarStatusComposer.claudeSnapshot(
                    config: config, isStale: cached.freshness == .stale, usage: cached.claudeUsage,
                    error: nil, hasAuthError: false, hasCredential: true, secondaryColor: .secondaryLabelColor,
                    icon: nil, renderImages: false, availability: cached.quotaAvailability(now: now))
                XCTAssertTrue(menu.tooltip.contains(UsageStatusLabel.previousValue))
                XCTAssertFalse(menu.tooltip.contains("소진"))

                let hover = try XCTUnwrap(
                    MenuBarHoverUsageContent.catalogProvider(snapshot: cached, settings: settings))
                XCTAssertTrue(hover.stateText?.contains(UsageStatusLabel.previousValue) == true)
                XCTAssertNil(hover.quotaNotice)
                XCTAssertTrue(hover.items.contains { $0.id == "weeklyLimit" && !$0.isUnknown })

                let model = PopoverViewModel()
                model.update(snapshots: [cached])
                XCTAssertTrue(
                    model.runtimeServiceState(for: .claude, settings: settings).meta?
                        .contains(UsageStatusLabel.previousValue) == true)
                XCTAssertTrue(
                    model.compactHeaderContext(for: .claude, settings: settings)?.labels
                        .contains(UsageStatusLabel.previousValue) == true)
            }
        }
    }

    func testAccessibilityHelpIncludesEveryHoverItemWithItsUnitAndState() throws {
        try withSettings { settings, _ in
            settings.usageDisplayMode = .remaining
            var provider = try XCTUnwrap(
                MenuBarHoverUsageContent.catalogProvider(
                    snapshot: self.snapshot(error: .networkError("fixture failure")), settings: settings))
            provider.accountLabel = "회사"
            let content = ServiceStatusPanelContent(services: [], usage: .init(providers: [provider]))
            XCTAssertTrue(content.accessibilitySummary.contains("Claude, 회사, 5시간 한도 75% 남음"))
            XCTAssertTrue(content.accessibilitySummary.contains("주간 한도 60% 남음"))
            XCTAssertTrue(content.accessibilitySummary.contains("조회 실패 / 이전 값"))
        }
    }

    func testDisplayedOwnerUsesAnIndependentLineInCompactPopover() throws {
        try withSettings { settings, _ in
            settings.setProviderEnabled(true, for: .codex)
            settings.popoverCompact = true
            let model = PopoverViewModel()
            let single = model.layoutSpec(for: .codex, settings: settings)
            model.displayedAccounts = [
                .codex: .init(name: "averylongaddress@example.com (Workspace A)", hasMultipleAccounts: true)
            ]
            let multiple = model.layoutSpec(for: .codex, settings: settings)
            XCTAssertGreaterThan(multiple.compactIdentityHeight, 0)
            XCTAssertEqual(multiple.bodyViewportHeight, single.bodyViewportHeight)
            XCTAssertEqual(multiple.fittingViewport(multiple.size).bodyRegionHeight, single.bodyRegionHeight)
            XCTAssertEqual(
                model.compactHeaderContext(for: .codex, settings: settings)?.accountLabel,
                model.runtimeServiceState(for: .codex, settings: settings).accountLabel)
            settings.popoverCompact = false
            XCTAssertEqual(model.layoutSpec(for: .codex, settings: settings).compactIdentityHeight, 0)
        }
    }

    func testServicesAlreadyShownAsNormalUsageAddNoDividers() throws {
        let usage = Self.usageFixture()
        let normal = Self.normalStatus
        let usageOnly = ServiceStatusPanelContent(services: [], usage: usage)
        let allNormal = try XCTUnwrap(
            ServiceStatusPanelContent.make(statuses: [.claude: normal, .codex: normal], usage: usage))
        XCTAssertTrue(allNormal.visibleServices.isEmpty)
        XCTAssertEqual(Self.fittingSize(allNormal).height, Self.fittingSize(usageOnly).height)

        let codexOnly = try XCTUnwrap(
            ServiceStatusPanelContent.make(statuses: [.codex: Self.codexDegraded], usage: usage))
        let claudeNormalCodexDegraded = try XCTUnwrap(
            ServiceStatusPanelContent.make(statuses: [.claude: normal, .codex: Self.codexDegraded], usage: usage))
        XCTAssertEqual(claudeNormalCodexDegraded.visibleServices.map(\.kind), [.codex])
        XCTAssertEqual(
            Self.fittingSize(claudeNormalCodexDegraded).height, Self.fittingSize(codexOnly).height)
    }

    func testUsageOnlyHoverFitsItsContentAndIncidentsKeepTheFixedWidth() throws {
        let usage = Self.usageFixture()
        let normal = try XCTUnwrap(
            ServiceStatusPanelContent.make(
                statuses: [.claude: Self.normalStatus, .codex: Self.normalStatus], usage: usage))
        let degraded = try XCTUnwrap(
            ServiceStatusPanelContent.make(
                statuses: [.claude: Self.normalStatus, .codex: Self.codexDegraded], usage: usage))
        let compact = Self.fittingSize(normal).width
        XCTAssertLessThan(compact, AppDesign.Hover.width)
        XCTAssertGreaterThan(compact, AppDesign.Hover.columnWidth * 2)
        XCTAssertEqual(Self.fittingSize(degraded).width, AppDesign.Hover.width)

        let longDetail = MenuBarHoverUsageContent.Provider(
            kind: .claude, basis: .remaining,
            items: [
                .init(
                    id: "resetCredits", title: "초기화권", compactTitle: "초기화권", value: "2개",
                    detail: String(repeating: "만료 시각이 서로 다른 초기화권 ", count: 6))
            ])
        let wide = ServiceStatusPanelContent(services: [], usage: .init(providers: [longDetail]))
        XCTAssertEqual(Self.fittingSize(wide).width, AppDesign.Hover.width)
    }

    func testProductHoverRendersOffscreenInBothAppearances() throws {
        try withSettings { settings, _ in
            settings.usageDisplayMode = .remaining
            var provider = try XCTUnwrap(
                MenuBarHoverUsageContent.catalogProvider(snapshot: self.snapshot(), settings: settings))
            provider.serviceTone = .normal
            let normal = ServiceStatusPanelContent(services: [], usage: .init(providers: [provider]))
            let incident = ProviderSystemStatus.IncidentSummary(
                name: "서비스별 모델의 응답 오류율 증가", status: "monitoring", impact: "major", shortlink: nil,
                latestUpdateBody: nil, latestUpdateAt: Date(), affectedComponents: ["Claude Code", "Claude API"],
                isPriority: true)
            let issue = ProviderSystemStatus(
                indicator: .major, description: "", activeIncidents: [incident], pageUpdatedAt: nil)
            let busy = try XCTUnwrap(
                ServiceStatusPanelContent.make(statuses: [.claude: issue], usage: .init(providers: [provider])))
            let usage = Self.usageFixture()
            let allNormal = try XCTUnwrap(
                ServiceStatusPanelContent.make(
                    statuses: [.claude: Self.normalStatus, .codex: Self.normalStatus], usage: usage))
            let codexDegraded = try XCTUnwrap(
                ServiceStatusPanelContent.make(
                    statuses: [.claude: Self.normalStatus, .codex: Self.codexDegraded], usage: usage))
            let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".work/product-hover-render")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
                for (name, content) in [
                    ("normal", normal), ("incident", busy), ("all-normal", allNormal),
                    ("codex-degraded", codexDegraded),
                ] {
                    let host = NSHostingView(
                        rootView: ServiceStatusPanelView(content: content)
                            .background(Color(nsColor: .windowBackgroundColor))
                            .environment(\.colorScheme, appearance == .aqua ? .light : .dark))
                    host.appearance = NSAppearance(named: appearance)
                    let size = host.fittingSize
                    host.frame = NSRect(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let image = NSImage(size: size)
                    image.addRepresentation(bitmap)
                    XCTAssertEqual(size.width < AppDesign.Hover.width, content.visibleServices.isEmpty)
                    XCTAssertGreaterThan(size.height, 20)
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "Hover \(name) \(appearance.rawValue) offscreen"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(
                        to: directory.appendingPathComponent("\(name)-\(appearance == .aqua ? "light" : "dark").png"))
                }
            }
        }
    }

    private static let normalStatus = ProviderSystemStatus(indicator: .none, description: "", pageUpdatedAt: nil)

    private static let codexDegraded = ProviderSystemStatus(
        indicator: .minor, description: "",
        activeIncidents: [
            .init(
                name: "Delayed Costs data in the Compliance API", status: "monitoring", impact: "minor",
                shortlink: nil, latestUpdateBody: nil, latestUpdateAt: Date().addingTimeInterval(-6 * 3600),
                affectedComponents: [], isPriority: false)
        ],
        componentIssues: [.init(name: "Compliance API", indicator: .minor)], pageUpdatedAt: nil)

    private static func usageFixture() -> MenuBarHoverUsageContent {
        func limits(_ kind: AppProviderKind, _ fiveHour: String, _ weekly: String) -> MenuBarHoverUsageContent.Provider
        {
            MenuBarHoverUsageContent.Provider(
                kind: kind, basis: .remaining,
                items: [
                    .init(
                        id: "fiveHour", title: "5시간 한도", compactTitle: "5시간", value: fiveHour,
                        isUnknown: fiveHour == "미확인"),
                    .init(id: "weekly", title: "주간 한도", compactTitle: "주간", value: weekly),
                ])
        }
        let agy = MenuBarHoverUsageContent.Provider(
            kind: .antigravity, basis: .remaining,
            items: [
                .init(id: "gemini.weekly", title: "Gemini · 주간", compactTitle: "Gemini · 주간", value: "100%"),
                .init(
                    id: "shared.weekly", title: "Claude · GPT · 주간", compactTitle: "Claude · GPT · 주간",
                    value: "100%"),
            ])
        return MenuBarHoverUsageContent(providers: [limits(.claude, "75%", "10%"), limits(.codex, "미확인", "15%"), agy])
    }

    private static func fittingSize(_ content: ServiceStatusPanelContent) -> NSSize {
        NSHostingView(rootView: ServiceStatusPanelView(content: content)).fittingSize
    }

    private func snapshot(usage: ClaudeUsageResponse? = nil, error: APIError? = nil) -> RuntimeProviderSnapshot {
        RuntimeProviderSnapshot(
            service: .claude,
            payload: .claude(
                usage
                    ?? ClaudeUsageResponse(
                        fiveHour: UsageWindow(utilization: 25, resetsAt: nil),
                        sevenDay: UsageWindow(utilization: 40, resetsAt: nil))),
            error: error, credentialState: .usable, isDetected: true, canAttemptRefresh: true, hasAuthError: false)
    }

    private func usageWithCredits(_ count: Int) -> ClaudeUsageResponse {
        .init(
            fiveHour: .init(utilization: 25, resetsAt: nil), sevenDay: .init(utilization: 40, resetsAt: nil),
            resetGrants: .init(
                eligible: true,
                grants: [
                    .init(
                        id: "grant", label: nil, resetsLeft: count, startsAt: nil, endsAt: nil, clears: [],
                        paused: false)
                ]
            ))
    }

    private func withSettings(_ action: (AppSettings, UserDefaults) throws -> Void) throws {
        let suite = "MenuBarHoverContentTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(
            defaults: defaults, hasExistingAccountStorage: false,
            launchAtLoginController: LaunchAtLoginController(service: HoverTestLoginService()))
        try action(settings, defaults)
    }
}

private struct HoverTestLoginService: LoginItemManaging {
    var status: LoginItemStatus { .notRegistered }
    func register() throws { XCTFail("Fixture must not change login items") }
    func unregister() throws { XCTFail("Fixture must not change login items") }
    func openSystemSettings() { XCTFail("Fixture must not open settings") }
}
