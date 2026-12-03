import AppKit
import SwiftUI
import Vision
import XCTest
@testable import ClaudeUsage

@MainActor
final class CompactAccountStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testCurrentKeepsOneRowAndRetainsConfirmationForAccessibility() {
        let presentation = status(.current, age: 720)
        XCTAssertNil(presentation.compactText)
        XCTAssertEqual(presentation.accessibilityState, "현재 값, 마지막 성공 확인 12분 전")
    }

    func testStaleAndArchivedShareStateAndAgeAcrossDensities() {
        for (state, expected) in [
            (UsageAccountState.Status.stale, "이전 값 / 12분 전"),
            (.archived, "보관 / 12분 전"),
        ] {
            let presentation = status(state, age: 720)
            XCTAssertEqual(presentation.compactText, expected)
        }
    }

    func testAgeRetainsExistingElapsedFormattingBoundaries() {
        for (age, expected) in [
            (0.0, "방금"), (59, "방금"), (60, "1분 전"), (3_599, "59분 전"),
            (3_600, "1시간 전"), (86_399, "23시간 전"), (86_400, "1일 전"),
        ] {
            XCTAssertEqual(status(.stale, age: age).lastSuccessAge, expected)
        }
        XCTAssertEqual(status(.stale, age: -60).lastSuccessAge, "방금")
    }

    func testMissingOrInvalidConfirmationDoesNotInventAge() {
        let dates: [Date?] = [
            nil, Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity),
            Date.distantPast.addingTimeInterval(-1),
        ]
        for date in dates {
            for (state, label) in [(UsageAccountState.Status.stale, "이전 값"), (.archived, "보관")] {
                let presentation = OtherAccountStatusPresentation(status: state, fetchedAt: date, now: now)
                XCTAssertNil(presentation.lastSuccessAge)
                XCTAssertEqual(presentation.compactText, label)
                XCTAssertEqual(presentation.accessibilityState, "\(label), 마지막 성공 확인 시각 미확인")
            }
        }
        let invalidClock = OtherAccountStatusPresentation(
            status: .stale, fetchedAt: now, now: Date(timeIntervalSince1970: .nan))
        XCTAssertNil(invalidClock.lastSuccessAge)
    }

    func testExistingActionAndFailureStatesDoNotAddCompactMetadata() {
        for state in [
            UsageAccountState.Status.loginExpired, .needsPermission, .checking, .failed, .executableNotFound,
        ] {
            XCTAssertNil(status(state, age: 720).compactText)
        }
    }

    func testSixNativeGaugeFillsAndAccountAliasesRenderAtBothPopoverWidths() throws {
        let rows = [
            gaugeRow(id: "team", name: "Atlas", five: 32, weekly: 58, state: .current),
            gaugeRow(id: "home", name: "Beacon", five: 7, weekly: 24, state: .current),
            gaugeRow(id: "other", name: "Cedar", five: 72, weekly: 86, state: .stale),
        ]
        let sections = gaugeSections(rows)
        for density in [PopoverDensity.compact, .standard] {
            let spec = PopoverLayoutMetrics.layoutSpec(
                density: density, phase: .content, sections: sections,
                rowCount: sections.reduce(0) { $0 + $1.displayRowCount })
            let content = PopoverCatalogSectionList(sections: sections, density: density)
                .padding(spec.bodyInsets)
                .frame(width: spec.size.width)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .light)
                .environment(\.usagePaceMarkerVisible, false)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 3
            let pixels = try XCTUnwrap(renderer.cgImage)
            let height = CGFloat(pixels.height) / renderer.scale
            XCTAssertEqual(CGFloat(pixels.width) / renderer.scale, spec.size.width, accuracy: 1)
            XCTAssertEqual(height, spec.bodyContentHeight + spec.bodyInsets.top + spec.bodyInsets.bottom, accuracy: 1)
            let image = NSImage(cgImage: pixels, size: CGSize(width: spec.size.width, height: height))
            attach(image, name: "Grouped-account-gauges-\(Int(spec.size.width))pt")
            let text = Self.normalized(try recognize(pixels))
            for marker in ["5시간", "주간", "atlas", "beacon", "cedar", "68", "42", "93", "76", "28", "14"] {
                XCTAssertTrue(text.contains(marker), "Missing \(marker) at \(spec.size.width)pt: \(text)")
            }
            // Sample the left interior of the meter, away from its rounded edge and the value label.
            let railX =
                spec.bodyInsets.leading + AppDesign.Space.control + 4
                + (density.isCompact
                    ? PopoverLayoutMetrics.compactRowLabelWidth + PopoverLayoutMetrics.compactRowSpacing : 0)
            let bitmap = NSBitmapImageRep(cgImage: pixels)
            let x = Int(railX * renderer.scale)
            var lengths: [Int] = []
            var colored = 0
            for y in 0..<bitmap.pixelsHigh {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                if channels.max()! - channels.min()! > 0.30 {
                    colored += 1
                } else if colored > 0 {
                    lengths.append(colored)
                    colored = 0
                }
            }
            if colored > 0 { lengths.append(colored) }
            XCTAssertEqual(
                lengths.filter { $0 >= Int(2 * renderer.scale) }.count, 6,
                "Expected one colored quota rail per organization per period.")
        }
    }

    func testAccountGroupsRenderQuotaModelAndResetCreditsTogetherAtBothPopoverWidths() throws {
        var available = gaugeRow(id: "team", name: "Atlas", five: 32, weekly: 58, state: .current)
        available.resetCreditSummary = .init(items: [], availableCount: 27)
        available.menuBarSelection = .selected
        var empty = gaugeRow(id: "home", name: "Beacon", five: 7, weekly: 24, state: .stale)
        empty.resetCreditSummary = .init(items: [], availableCount: 0)
        empty.menuBarSelection = .available
        let unconfirmed = gaugeRow(
            id: "other", name: "Cedar International Workspace for Account Layout and Verification",
            five: 72, weekly: 86, state: .failed)
        var previous = gaugeRow(id: "previous", name: "Delta", five: 24, weekly: 42, state: .stale)
        previous.previousResetCreditText = "이전 8개 / 12:34"
        let comparison = MultiAccountPresentation(service: .claude, rows: [available, empty, unconfirmed, previous])
        let catalog = try XCTUnwrap(UsageItemCatalogRegistry.catalog(for: .claude))
        let suite = "GroupedAccountCredits.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let items = ["currentSession", "weeklyLimit", "claudeResetCredits"].map {
            PopoverItemConfig(id: $0, visible: true)
        }

        for density in [PopoverDensity.compact, .standard] {
            let sections = PopoverViewModel.accountDisplaySections(
                for: comparison, catalog: catalog, items: items, density: density, settings: settings
            ).map { section -> PopoverDisplaySection in
                guard case .accountGroup(let group) = section.payload else { return section }
                let model = usageSection(id: "opus", title: "Opus", used: 65, reset: nil, isWeekly: true)
                return .init(
                    id: section.id, kind: .accountGroup, importance: .primary,
                    payload: .accountGroup(
                        .init(row: group.row, title: group.title, sections: group.sections + [model])))
            }
            let spec = PopoverLayoutMetrics.layoutSpec(
                density: density, phase: .content, sections: sections,
                rowCount: sections.reduce(0) { $0 + $1.displayRowCount })
            let content = PopoverCatalogSectionList(sections: sections, density: density)
                .padding(spec.bodyInsets)
                .frame(width: spec.size.width)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 3
            let pixels = try XCTUnwrap(renderer.cgImage)
            let height = CGFloat(pixels.height) / renderer.scale
            XCTAssertEqual(CGFloat(pixels.width) / renderer.scale, spec.size.width, accuracy: 1)
            XCTAssertEqual(height, spec.bodyContentHeight + spec.bodyInsets.top + spec.bodyInsets.bottom, accuracy: 1)
            XCTAssertTrue(spec.scrollsBody)
            XCTAssertLessThan(spec.bodyViewportHeight, spec.bodyContentHeight)
            let name = "Grouped-account-details-\(Int(spec.size.width))pt"
            attach(NSImage(cgImage: pixels, size: CGSize(width: spec.size.width, height: height)), name: name)

            let ocr = try recognize(pixels)
            let text = Self.normalized(ocr)
            let accounts = [("atlas", "27개"), ("beacon", "0개"), ("cedar", "미확인"), ("delta", "12:34")]
            var remainingText = text[...]
            for (index, account) in accounts.enumerated() {
                let (alias, resetStatus) = account
                XCTAssertEqual(text.components(separatedBy: alias).count, 2, ocr)
                let aliasRange = try XCTUnwrap(remainingText.range(of: alias), ocr)
                remainingText = remainingText[aliasRange.upperBound...]
                let nextAlias = accounts.indices.contains(index + 1) ? accounts[index + 1].0 : nil
                let groupText = remainingText[
                    ..<(nextAlias.flatMap { remainingText.range(of: $0)?.lowerBound }
                        ?? remainingText.endIndex)]
                for marker in ["5시간", "주간", "opus", resetStatus] {
                    XCTAssertTrue(groupText.contains(marker), "Missing \(marker) for \(alias) in \(name): \(ocr)")
                }
            }
            for marker in ["확인실패", "이전값"] {
                XCTAssertTrue(text.contains(marker), "Missing \(marker) in \(name): \(ocr)")
            }
        }
    }

    func testClaudeCreditVisibilityUsesEachPopoverSettingEvenWhenEveryAccountIsUnconfirmed() throws {
        let suite = "UnconfirmedAccountCredits.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let catalog = try XCTUnwrap(UsageItemCatalogRegistry.catalog(for: .claude))
        let id = "claudeResetCredits"
        let rows = [
            gaugeRow(id: "team", name: "Atlas", five: 32, weekly: 58, state: .current),
            gaugeRow(id: "home", name: "Beacon", five: 7, weekly: 24, state: .checking),
        ]
        let comparison = MultiAccountPresentation(service: .claude, rows: rows)
        for density in [PopoverDensity.standard, .compact] {
            XCTAssertTrue(
                PopoverViewModel.comparisonDisplayItemIDs(for: comparison, density: density, settings: settings)
                    .contains(id))
            for visible in [true, false] {
                let item = PopoverItemConfig(id: id, visible: visible)
                if density.isCompact {
                    settings.setCompactPopoverItems([item], for: .claude)
                } else {
                    settings.setPopoverItems([item], for: .claude)
                }
                let items = settings.effectivePopoverItems(for: .claude, density: density).filter(\.visible)
                let sections = PopoverViewModel.accountDisplaySections(
                    for: comparison, catalog: catalog, items: items, density: density, settings: settings)
                let creditStatuses = sections.compactMap { section -> String? in
                    guard case .accountGroup(let group) = section.payload,
                        let credit = group.sections.first(where: { $0.id == id }),
                        case .status(let status) = credit.payload
                    else { return nil }
                    return status.statusText
                }
                XCTAssertEqual(creditStatuses, visible ? ["미확인", "미확인"] : [])
            }
        }
    }

    func testMenuBarAccountHeadersRenderAtBothPopoverWidthsAndAppearances() throws {
        var selected = gaugeRow(id: "home", name: "Atlas", five: 32, weekly: 58, state: .current)
        selected.menuBarSelection = .selected
        var available = gaugeRow(
            id: "team", name: "Beacon International Workspace for Account Layout", five: 7, weekly: 24, state: .stale)
        available.menuBarSelection = .available
        let archived = gaugeRow(id: "other", name: "Cedar", five: 72, weekly: 86, state: .archived)
        let sections = gaugeSections([selected, available, archived])

        for density in [PopoverDensity.compact, .standard] {
            let spec = PopoverLayoutMetrics.layoutSpec(
                density: density, phase: .content, sections: sections,
                rowCount: sections.reduce(0) { $0 + $1.displayRowCount })
            for scheme in [ColorScheme.light, .dark] {
                let content = PopoverCatalogSectionList(
                    sections: sections, density: density,
                    onSelectMenuBarAccount: { _, _ in
                        XCTFail("Rendering must not select a menu bar account.")
                    }
                )
                .padding(spec.bodyInsets)
                .frame(width: spec.size.width)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme)
                .environment(\.usagePaceMarkerVisible, false)
                let appearance = try XCTUnwrap(NSAppearance(named: scheme == .light ? .aqua : .darkAqua))
                let renderer = ImageRenderer(content: content)
                renderer.scale = 3
                var rendered: CGImage?
                appearance.performAsCurrentDrawingAppearance { rendered = renderer.cgImage }
                let pixels = try XCTUnwrap(rendered)
                let size = CGSize(
                    width: CGFloat(pixels.width) / renderer.scale, height: CGFloat(pixels.height) / renderer.scale)
                let filename = "\(density.isCompact ? "compact" : "standard")-\(scheme == .light ? "light" : "dark")"
                attach(NSImage(cgImage: pixels, size: size), name: filename)

                XCTAssertEqual(size.width, spec.size.width, accuracy: 1)
                XCTAssertEqual(
                    size.height, spec.bodyContentHeight + spec.bodyInsets.top + spec.bodyInsets.bottom, accuracy: 1)
                let ocr = try recognize(pixels)
                let text = Self.normalized(ocr)
                for marker in ["atlas", "beacon", "cedar", "이전값", "보관"] {
                    XCTAssertTrue(text.contains(marker), "Missing \(marker) in \(filename): \(ocr)")
                }
            }
        }
    }

    private func gaugeSections(_ rows: [PopoverAccountRowData]) -> [PopoverDisplaySection] {
        accountSections(rows, sections: quotaSections)
    }

    private func accountSections(
        _ rows: [PopoverAccountRowData], sections: (PopoverAccountRowData) -> [PopoverDisplaySection]
    ) -> [PopoverDisplaySection] {
        rows.map { row in
            .init(
                id: row.id, kind: .accountGroup, importance: .primary,
                payload: .accountGroup(.init(row: row, title: row.name, sections: sections(row))))
        }
    }

    private func quotaSections(_ row: PopoverAccountRowData) -> [PopoverDisplaySection] {
        [
            (id: "session", title: "5시간", window: row.usage?.fiveHour, isWeekly: false),
            (id: "weekly", title: "주간", window: row.usage?.weekly, isWeekly: true),
        ].compactMap { metric in
            guard let window = metric.window else { return nil }
            return usageSection(
                id: metric.id, title: metric.title, used: window.usedPercent, reset: window.resetsAt,
                isWeekly: metric.isWeekly)
        }
    }

    private func usageSection(
        id: String, title: String, used: Double, reset: Date?, isWeekly: Bool
    ) -> PopoverDisplaySection {
        .init(
            id: id, kind: .usage, importance: .primary,
            payload: .usage(
                .init(
                    title: title, compactLabel: title, percentage: used, resetAt: reset?.ISO8601Format(),
                    isWeekly: isWeekly, timeFormatStyle: .h24, basis: .remaining)))
    }

    private func gaugeRow(
        id: String, name: String, five: Double, weekly: Double, state: UsageAccountState.Status
    ) -> PopoverAccountRowData {
        PopoverAccountRowData(
            id: id, service: .claude, name: name, status: state,
            usage: .init(
                fiveHour: .init(usedPercent: five, resetsAt: Date().addingTimeInterval(9600)),
                weekly: .init(usedPercent: weekly, resetsAt: Date().addingTimeInterval(146400))),
            fetchedAt: Date().addingTimeInterval(-720), isRuntime: id == "team", basis: .remaining,
            email: id == "other" ? "b@example.com" : "a@example.com", scopeName: name)
    }

    func testOffscreenActualRowsPreserveStateAndQuotaValuesInBothAppearances() throws {
        let fetchedAt = Date().addingTimeInterval(-720)
        let surfaces: [(PopoverDensity, String)] = [(.compact, "compact"), (.standard, "standard")]
        let states: [(UsageAccountState.Status, String, String?)] = [
            (.current, "current", nil), (.stale, "stale", "이전 값"), (.archived, "archived", "보관"),
        ]

        for scheme in [ColorScheme.light, .dark] {
            for (density, surface) in surfaces {
                for (state, name, marker) in states {
                    let data = fixture(state: state, fetchedAt: fetchedAt)
                    let result = try render(data: data, density: density, scheme: scheme)
                    let appearance = scheme == .light ? "light" : "dark"
                    let filename = "r5-fixed-\(surface)-\(name)-\(appearance).png"
                    attach(result.image, name: filename)
                    let ocr = try recognize(result.pixels)
                    let text = Self.normalized(ocr)
                    let transcript = XCTAttachment(data: Data(ocr.utf8), uniformTypeIdentifier: "public.plain-text")
                    transcript.name = "\(filename) OCR"
                    transcript.lifetime = .keepAlways
                    add(transcript)

                    XCTAssertTrue(text.contains("68") && text.contains("82"), "\(filename): \(ocr)")
                    XCTAssertEqual(
                        result.image.size.width,
                        density.isCompact
                            ? PopoverLayoutMetrics.compactPopoverWidth
                            : PopoverLayoutMetrics.standardPopoverWidth,
                        accuracy: 0.5)
                    if let marker {
                        XCTAssertTrue(text.contains(Self.normalized(marker)), "\(filename): \(ocr)")
                        XCTAssertTrue(text.contains("분전"), "The last-success age must remain visible: \(ocr)")
                    } else {
                        XCTAssertFalse(text.contains("이전값") || text.contains("보관"), "\(filename): \(ocr)")

                    }
                }
            }
        }
    }

    func testOffscreenNativeAXKeepsAccountAndQuotaStateIndependentlyAccessible() async throws {
        try await requireOffscreenNativeAX()
        let states: [(UsageAccountState.Status, String)] = [
            (.current, "현재 값"), (.stale, "이전 값"), (.archived, "보관"),
        ]
        for density in [PopoverDensity.compact, .standard] {
            for (state, label) in states {
                let data = fixture(state: state, fetchedAt: Date().addingTimeInterval(-720))
                let window = nativeAXWindow(content: nativeAXRow(data: data, density: density))
                defer { window.contentView = nil; window.close() }
                await Task.yield()
                let nodes = nativeAXSnapshot(try XCTUnwrap(window.contentView))
                attachNativeAX(nodes, name: "R5 native AX \(density) \(label)")
                let readable = nodes.filter(\.isElement)
                let fiveHour = try XCTUnwrap(
                    readable.first {
                        $0.text.contains("5시간") && !$0.text.contains("주간") && $0.text.contains("68퍼센트 남음")
                    }, "The five-hour quota must not merge with the weekly quota.")
                let weekly = try XCTUnwrap(
                    readable.first {
                        $0.text.contains("주간") && !$0.text.contains("5시간") && $0.text.contains("82퍼센트 남음")
                    }, "The weekly quota must remain independently accessible.")
                XCTAssertNotEqual(fiveHour.id, weekly.id)
                let heading = try XCTUnwrap(readable.first { $0.text.contains(data.name) })
                XCTAssertNotEqual(heading.id, fiveHour.id)
                XCTAssertNotEqual(heading.id, weekly.id)
                XCTAssertTrue(heading.text.contains(label))
                XCTAssertTrue(heading.text.contains("마지막 성공 확인"))
                XCTAssertTrue(Self.normalized(heading.text).contains("분전"))
                XCTAssertFalse(window.isVisible)
                XCTAssertFalse(window.isKeyWindow)
            }
        }
    }

    func testMenuBarAccountHeadersExposeAnActionOnlyForLiveSelectableAccounts() async throws {
        try await requireOffscreenNativeAX()
        var selected = gaugeRow(id: "team", name: "Atlas", five: 32, weekly: 58, state: .current)
        selected.menuBarSelection = .selected
        var available = gaugeRow(id: "home", name: "Beacon", five: 7, weekly: 24, state: .stale)
        available.menuBarSelection = .available
        let archived = gaugeRow(id: "other", name: "Cedar", five: 72, weekly: 86, state: .archived)
        let sections = gaugeSections([selected, available, archived])

        for density in [PopoverDensity.compact, .standard] {
            var activations: [String] = []
            let live = nativeAXWindow(
                content: PopoverCatalogSectionList(
                    sections: sections, density: density,
                    onSelectMenuBarAccount: { id, service in
                        XCTAssertEqual(service, .claude)
                        activations.append(id)
                    }))
            let preview = nativeAXWindow(content: PopoverCatalogSectionList(sections: sections, density: density))
            defer {
                live.contentView = nil
                preview.contentView = nil
                live.close()
                preview.close()
            }
            await Task.yield()
            let liveNodes = nativeAXSnapshot(try XCTUnwrap(live.contentView)).filter(\.isElement)
            let previewNodes = nativeAXSnapshot(try XCTUnwrap(preview.contentView)).filter(\.isElement)
            XCTAssertTrue(liveNodes.contains { $0.role == .button && $0.text.contains("Atlas") })
            let button = try XCTUnwrap(liveNodes.first { $0.role == .button && $0.text.contains("Beacon") })
            XCTAssertTrue(button.press())
            XCTAssertEqual(activations, ["home"])
            XCTAssertFalse(liveNodes.contains { $0.role == .button && $0.text.contains("Cedar") })
            XCTAssertFalse(previewNodes.contains { $0.role == .button })
            for name in ["Atlas", "Beacon", "Cedar"] {
                XCTAssertTrue(previewNodes.contains { $0.text.contains(name) })
            }
        }
    }

    @MainActor private struct NativeAXNode {
        let id: ObjectIdentifier
        let role: NSAccessibility.Role?
        let text: String
        let isElement: Bool
        let isEnabled: Bool
        let children: [Any]
        let press: () -> Bool
    }

    private func nativeAXRow(data: PopoverAccountRowData, density: PopoverDensity) -> some View {
        let width =
            density.isCompact
            ? PopoverLayoutMetrics.compactPopoverWidth : PopoverLayoutMetrics.standardPopoverWidth
        let insets =
            density.isCompact
            ? PopoverLayoutMetrics.compactBodyInsets : PopoverLayoutMetrics.standardBodyInsets
        return PopoverCatalogSectionList(sections: gaugeSections([data]), density: density)
            .frame(width: width - insets.leading - insets.trailing)
            .padding(insets)
            .environment(\.colorScheme, .light)
    }

    private func nativeAXWindow<Content: View>(content: Content) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: PopoverLayoutMetrics.standardPopoverWidth, height: 400),
            styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: content)
        host.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible, "The native AX fixture must never order its window.")
        XCTAssertFalse(window.isKeyWindow)
        return window
    }

    private func requireOffscreenNativeAX() async throws {
        let content = VStack {
            Text("R5 AX probe text")
            Button("R5 AX probe button") {}
        }
        .frame(width: PopoverLayoutMetrics.standardPopoverWidth)
        let window = nativeAXWindow(content: content)
        defer { window.contentView = nil; window.close() }
        await Task.yield()
        let nodes = nativeAXSnapshot(try XCTUnwrap(window.contentView))
        attachNativeAX(nodes, name: "R5 native AX positive control, not VoiceOver")
        let hasText = nodes.contains { $0.isElement && $0.text.contains("R5 AX probe text") }
        let hasButton = nodes.contains { $0.isElement && $0.role == .button && $0.text.contains("R5 AX probe button") }
        guard hasText && hasButton else {
            throw XCTSkip("Offscreen SwiftUI native AX control is unavailable. AX/VoiceOver remains unverified.")
        }
    }

    private func nativeAXSnapshot(_ root: NSView) -> [NativeAXNode] {
        var visited: Set<ObjectIdentifier> = []
        var nodes: [NativeAXNode] = []
        func visit(_ object: AnyObject, depth: Int) {
            guard depth < 16, visited.count < 256, visited.insert(ObjectIdentifier(object)).inserted else { return }
            let node: NativeAXNode
            if let view = object as? NSView {
                node = NativeAXNode(
                    id: ObjectIdentifier(view), role: view.accessibilityRole(),
                    text: [
                        view.accessibilityLabel(), view.accessibilityValue() as? String,
                        view.accessibilityHelp(),
                    ].compactMap { $0 }.joined(separator: ", "),
                    isElement: view.isAccessibilityElement(), isEnabled: view.isAccessibilityEnabled(),
                    children: view.accessibilityChildren() ?? [], press: view.accessibilityPerformPress)
            } else if let element = object as? NSAccessibilityElement {
                node = NativeAXNode(
                    id: ObjectIdentifier(element), role: element.accessibilityRole(),
                    text: [
                        element.accessibilityLabel(), element.accessibilityValue() as? String,
                        element.accessibilityHelp(),
                    ].compactMap { $0 }.joined(separator: ", "),
                    isElement: element.isAccessibilityElement(), isEnabled: element.isAccessibilityEnabled(),
                    children: element.accessibilityChildren() ?? [], press: element.accessibilityPerformPress)
            } else if let element = object as? any NSAccessibilityProtocol {
                node = NativeAXNode(
                    id: ObjectIdentifier(object), role: element.accessibilityRole(),
                    text: [
                        element.accessibilityLabel(), element.accessibilityValue() as? String,
                        element.accessibilityHelp(),
                    ].compactMap { $0 }.joined(separator: ", "),
                    isElement: element.isAccessibilityElement(), isEnabled: element.isAccessibilityEnabled(),
                    children: element.accessibilityChildren() ?? [], press: element.accessibilityPerformPress)
            } else {
                return
            }
            nodes.append(node)
            for child in node.children { visit(child as AnyObject, depth: depth + 1) }
        }
        visit(root, depth: 0)
        return nodes
    }

    private func attachNativeAX(_ nodes: [NativeAXNode], name: String) {
        let text =
            "Automatic in-process native AX only. Actual VoiceOver was not exercised.\n"
            + nodes.map {
                "\($0.id) role=\($0.role?.rawValue ?? "nil") element=\($0.isElement) enabled=\($0.isEnabled) \($0.text)"
            }.joined(separator: "\n")
        let attachment = XCTAttachment(data: Data(text.utf8), uniformTypeIdentifier: "public.plain-text")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func status(_ status: UsageAccountState.Status, age: TimeInterval) -> OtherAccountStatusPresentation {
        OtherAccountStatusPresentation(status: status, fetchedAt: now.addingTimeInterval(-age), now: now)
    }

    private func fixture(state: UsageAccountState.Status, fetchedAt: Date) -> PopoverAccountRowData {
        PopoverAccountRowData(
            id: "r5-fixed-fixture", service: .claude, name: "R5 SAMPLE", status: state,
            usage: UsageAccountUsage(
                fiveHour: .init(usedPercent: 32, resetsAt: nil), weekly: .init(usedPercent: 18, resetsAt: nil)),
            fetchedAt: fetchedAt, isRuntime: false, basis: .remaining)
    }

    private func render(
        data: PopoverAccountRowData, density: PopoverDensity, scheme: ColorScheme
    ) throws -> (image: NSImage, pixels: CGImage) {
        let width =
            density.isCompact
            ? PopoverLayoutMetrics.compactPopoverWidth : PopoverLayoutMetrics.standardPopoverWidth
        let insets =
            density.isCompact
            ? PopoverLayoutMetrics.compactBodyInsets : PopoverLayoutMetrics.standardBodyInsets
        let content = PopoverCatalogSectionList(sections: gaugeSections([data]), density: density)
            .frame(width: width - insets.leading - insets.trailing)
            .padding(insets)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme)
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .light ? .aqua : .darkAqua))
        let renderer = ImageRenderer(content: content)
        renderer.scale = 3
        var pixels: CGImage?
        appearance.performAsCurrentDrawingAppearance { pixels = renderer.cgImage }
        let rendered = try XCTUnwrap(pixels)
        let size = NSSize(
            width: CGFloat(rendered.width) / renderer.scale,
            height: CGFloat(rendered.height) / renderer.scale)
        return (NSImage(cgImage: rendered, size: size), rendered)
    }

    func testMergedAccountDeletionOffersOnlyItsOriginalWebLoginsByStableReference() throws {
        let suite = "ClaudeDeletePicker." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(defaults: defaults, keychainVault: AddSheetVault(), postsNotifications: false)
        let identity = ClaudeAccountIdentity(
            email: "sample@example.com", organizationName: "Team", organizationID: "team")
        let first = store.upsertWebSessionAccount(
            sessionKey: "one", identity: identity, displayName: "One", setActive: true)
        let second = store.upsertWebSessionAccount(
            sessionKey: "two", identity: identity, displayName: "Two", setActive: false)
        let third = store.upsertWebSessionAccount(
            sessionKey: "three", identity: identity, displayName: "Three", setActive: false)
        var account = UsageAccount(
            id: "row", service: .claude, identity: .init(),
            sources: [
                .init(role: .web, reference: third.id, organizationID: "team"),
                .init(role: .web, reference: first.id),
                .init(role: .web, reference: second.id),
            ])
        let logins = [third, first, second]
        let multiple = ClaudeWebLoginOption.originals(for: account, logins: logins)
        XCTAssertEqual(multiple.map(\.id), [first.id, second.id])
        XCTAssertNotEqual(multiple[0].label, multiple[1].label)
        account.sources.removeLast()
        XCTAssertEqual(ClaudeWebLoginOption.originals(for: account, logins: logins).map(\.id), [first.id])
        account.sources.removeLast()
        XCTAssertTrue(ClaudeWebLoginOption.originals(for: account, logins: logins).isEmpty)
    }

    func testClaudeAlternateAddSheetLeavesOrganizationSelectionToAccountRows() async throws {
        let suite = "ClaudeAddSheet." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClaudeAccountStore(defaults: defaults, keychainVault: AddSheetVault(), postsNotifications: false)
        let first = store.upsertWebSessionAccount(
            sessionKey: "first",
            identity: .init(
                email: "same@example.com",
                organizationName: "same@example.com's Organization", organizationID: "home"),
            displayName: "Chrome", source: .chromeProfile, sourceDetail: "Chrome / Personal", setActive: true)
        let second = store.upsertWebSessionAccount(
            sessionKey: "second",
            identity: .init(
                email: "same@example.com",
                organizationName: "Work", organizationID: "work"),
            displayName: "Safari", source: .chromeProfile, sourceDetail: "Safari / Work", setActive: false)
        let third = store.upsertWebSessionAccount(
            sessionKey: "third", identity: .init(email: "other@example.com"),
            displayName: "Firefox", setActive: false)
        let cli = store.upsertClaudeCodeExternalAccount(setActiveIfMissing: false)
        let options = ClaudeWebLoginOption.options(for: [first, first, second, third, cli])
        XCTAssertEqual(options.map(\.id), [first.id, second.id, third.id])
        XCTAssertEqual(options[0].label, "same@example.com / 개인 조직 / Chrome / Personal")
        XCTAssertEqual(options[1].label, "same@example.com / Work / Safari / Work")
        let row = UsageAccount(
            id: "personal", service: .claude,
            identity: .init(
                organizationID: "home", email: first.identity.email, organizationName: first.identity.organizationName),
            sources: [.init(role: .web, reference: first.id)])
        let scope = UsageAccountTableLabel.labels(for: [row], aliases: [:], verifiedEmailRows: [])[row.id]?.scopeName
        let label = SettingsAccountRowLabel(account: row, alias: "", scope: scope, plan: "Pro")
        XCTAssertEqual(label.title, "개인 조직")
        XCTAssertEqual(label.detail, "Pro · same@example.com")
        XCTAssertEqual(store.activeAccount()?.id, first.id)
        let provider = ClaudeUsageAccountProvider(store: store, keychain: .none)
        let controller = UsageAccountsController(
            providers: [provider], defaults: defaults, isServiceEnabled: { _ in true })
        let sheet = AddUsageAccountSheet(controller: controller, provider: provider, onAdd: { _ in }, onDone: {})
            .frame(width: 440, height: 380).background(Color.white).environment(\.colorScheme, .light)
        let window = nativeAXWindow(content: sheet)
        defer { window.contentView = nil; window.close() }
        window.setContentSize(NSSize(width: 440, height: 380))
        await Task.yield()
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage)
        attach(NSImage(cgImage: image, size: host.bounds.size), name: "Claude-account-add")
        let text = Self.normalized(try recognize(image))
        XCTAssertFalse(text.contains("same@example.com"))
        for expected in ["추가할계정이메일", "claude에로그인", "다른연결방법"] {
            XCTAssertTrue(text.contains(expected), "Expected \(expected) in \(text)")
        }
        XCTAssertFalse(text.contains("표시할조직선택"))
        XCTAssertFalse(text.contains("폴더선택"))
        XCTAssertFalse(text.contains("세션키직접입력"))
    }

    private func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? [])
            .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }

    private func attach(_ image: NSImage, name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    nonisolated private static func normalized(_ text: String) -> String {
        String(text.filter { !$0.isWhitespace }).lowercased()
    }
}

private nonisolated struct AddSheetVault: ClaudeSessionKeyVault {
    func saveString(_ value: String, account: String) throws {}
    func loadString(account: String) throws -> String? { nil }
    func delete(account: String) throws {}
}
