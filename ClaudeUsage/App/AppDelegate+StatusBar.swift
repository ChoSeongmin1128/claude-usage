import AppKit

extension AppDelegate {
    // MARK: - Status Item

    func setupStatusItems() {
        rebuildStatusItems()
        setupAccessibilityDisplayObservation()
        Logger.info("메뉴바 아이템 생성 완료")
        let assessment = AppInstallLocationPolicy.currentAssessment()
        StatusItemDiagnosticsLog.record(
            "launch channel=\(AppDistribution.current.channel.rawValue) "
                + "location=\(assessment.kind.rawValue) bundle=\(assessment.bundlePath)"
        )
        StatusItemDiagnosticsLog.record(
            "created name=\(statusItem?.autosaveName ?? "") \(statusItemPlacementSnapshot.description)"
        )
        scheduleStatusItemPlacementCheck()
    }

    private func setupAccessibilityDisplayObservation() {
        guard accessibilityDisplayObservation == nil else {
            return
        }
        accessibilityDisplayObservation =
            NSWorkspace.shared.notificationCenter
                .addObserver(
                    forName:
                        NSWorkspace
                            .accessibilityDisplayOptionsDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                // NotificationCenter delivers this observer on OperationQueue.main.
                MainActor.assumeIsolated {
                    guard let self,
                          let appearance =
                            self.statusItem?.button?
                                .effectiveAppearance
                    else {
                        return
                    }
                    self.handleMenuBarAppearanceChange(
                        appearance
                    )
                }
            }
    }

    // MARK: - Placement Watchdog

    /// macOS 26의 ControlCenter가 상태 아이템 scene을 차단하거나 생성하지
    /// 못하는 경우를 시작 직후 한 번 복구합니다. 반복 재생성은 ControlCenter
    /// 저장 상태를 더 손상시킬 수 있으므로 최대 한 번만 시도합니다.
    func scheduleStatusItemPlacementCheck() {
        statusItemPlacementCheckTask?.cancel()
        statusItemPlacementCheckTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    for:
                        StatusItemPlacementRecoveryPolicy
                            .startupCheckDelay
                )
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }

            let firstPass = self.captureStatusItemPlacement()
            StatusItemDiagnosticsLog.record(
                "check \(firstPass)"
            )
            // 앵커가 화면 밖에 있다는 사실만으로는 사용자 숨김 배치와 장애를
            // 구분할 수 없다. 생성 실패 또는 기존 시스템 지문이 있을 때만 재생성한다.
            guard firstPass.isBlocked else { return }

            Logger.error(
                "메뉴바 아이템의 생성 상태를 복구합니다. "
                    + firstPass.evidence.description
            )
            self.rebuildStatusItems()
            self.updateMenuBar(force: true)

            do {
                try await Task.sleep(
                    for:
                        StatusItemPlacementRecoveryPolicy
                            .recreationSettleDelay
                )
            } catch {
                return
            }
            // 취소와 복구를 같은 분기에 두면 취소가 복구로 기록된다.
            guard !Task.isCancelled else { return }

            let secondPass = self.captureStatusItemPlacement()
            guard secondPass.isBlocked else {
                Logger.info(
                    "메뉴바 아이템 재생성 후 배치가 복구됐습니다."
                )
                StatusItemDiagnosticsLog.record(
                    "recovered after one recreation \(secondPass)"
                )
                return
            }

            Logger.error(
                "메뉴바 아이템이 한 차례 재생성 후에도 표시 확인이 필요한 상태입니다. "
                    + secondPass.evidence.description
            )
            StatusItemDiagnosticsLog.record(
                "still blocked after recreation \(secondPass)"
            )
            self.presentStatusItemPlacementGuidance()
        }
    }

    /// 생성 직후 관측만 남기는 용도다. 판정을 하지 않으므로 CGWindow 조회를
    /// 하지 않고, 판정이 필요한 곳은 `captureStatusItemPlacement()`를 쓴다.
    var statusItemPlacementSnapshot:
        StatusItemPlacementSnapshot
    {
        let button = statusItem?.button
        let screens = NSScreen.screens
        let screen = button?.window?.screen
        return StatusItemPlacementSnapshot(
            // ClaudeUsage는 provider가 비어 있어도 placeholder를 표시하므로
            // status item이 존재하는 동안 항상 표시 의도가 있습니다.
            expectsVisibility: statusItem != nil,
            reportsVisible:
                statusItem?.isVisible == true,
            hasButton: button != nil,
            hasWindow: button?.window != nil,
            hasScreen: screen != nil,
            isOnCurrentScreen:
                screen.map {
                    Self.screens(screens, contain: $0)
                }
                ?? false,
            buttonWidth: button?.frame.width ?? 0
        )
    }

    /// 한 판정 주기의 측정을 여기서 한 번만 한다. 계산 프로퍼티로 나눠 두면 판정,
    /// 로그, 재판정이 각각 다시 측정해 기록과 결정이 어긋나고, 차단 상태에서는
    /// `CGWindowListCopyWindowInfo` 전수 조회가 한 주기에 일곱 번 돈다.
    /// `statusItem`부터 화면 목록까지 같은 참조로 두 스냅샷을 모두 만든다.
    func captureStatusItemPlacement()
        -> StatusItemPlacementAssessment
    {
        let item = statusItem
        let button = item?.button
        let window = button?.window
        let screen = window?.screen
        let screens = NSScreen.screens
        let thickness = NSStatusBar.system.thickness
        let autosaveName = item?.autosaveName ?? ""

        let snapshot = StatusItemPlacementSnapshot(
            // ClaudeUsage는 provider가 비어 있어도 placeholder를 표시하므로
            // status item이 존재하는 동안 항상 표시 의도가 있습니다.
            expectsVisibility: item != nil,
            reportsVisible: item?.isVisible == true,
            hasButton: button != nil,
            hasWindow: window != nil,
            hasScreen: screen != nil,
            isOnCurrentScreen:
                screen.map {
                    Self.screens(screens, contain: $0)
                }
                ?? false,
            buttonWidth: button?.frame.width ?? 0
        )

        return StatusItemPlacementAssessment(
            evidence: StatusItemPlacementEvidence(
                autosaveName: autosaveName,
                visibilityDefault:
                    StatusItemPlacementRecoveryPolicy
                    .visibilityDefault(
                        defaults:
                            UserDefaults.standard,
                        autosaveName: autosaveName
                    ),
                snapshot: snapshot,
                windowSnapshots:
                    StatusItemWindowProbe.snapshots(
                        matching: Set([autosaveName])
                    )
            ),
            anchorSnapshot: StatusItemAnchorSnapshot(
                windowFrame: window?.frame,
                menuBarBands: screens.map {
                    CGRect(
                        x: $0.frame.minX,
                        y: $0.frame.maxY - thickness,
                        width: $0.frame.width,
                        height: thickness
                    )
                }
            ),
            detectTahoeBlockedStatusItem:
                ProcessInfo.processInfo
                .operatingSystemVersion
                .majorVersion >= 26
        )
    }

    private static func screens(
        _ screens: [NSScreen],
        contain screen: NSScreen
    ) -> Bool {
        let key =
            NSDeviceDescriptionKey(
                "NSScreenNumber"
            )
        let screenNumber =
            screen.deviceDescription[key]
                as? NSNumber
        return screens.contains {
            let candidateNumber =
                $0.deviceDescription[key]
                    as? NSNumber
            if let screenNumber,
               let candidateNumber
            {
                return screenNumber
                    == candidateNumber
            }
            return $0 === screen
        }
    }

    func presentStatusItemPlacementGuidance(
        force: Bool = false
    ) {
        let defaults = UserDefaults.standard
        guard force
            || StatusItemPlacementRecoveryPolicy
                .shouldShowGuidance(
                    defaults: defaults
                )
        else {
            return
        }
        StatusItemPlacementRecoveryPolicy
            .markGuidanceShown(
                defaults: defaults
            )

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "메뉴바 아이콘이 보이지 않을 수 있습니다"
        alert.informativeText = "시스템 설정의 메뉴 막대 항목과 메뉴바 관리 앱의 숨김 설정을 확인하세요."
        alert.alertStyle = .warning
        alert.addButton(
            withTitle: "메뉴 막대 설정 열기"
        )
        alert.addButton(
            withTitle: "앱 설정 열기"
        )
        alert.addButton(
            withTitle: "닫기"
        )

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let url = URL(
                string:
                    "x-apple.systempreferences:com.apple.MenuBarSettings"
            ) {
                NSWorkspace.shared.open(url)
            }
        case .alertSecondButtonReturn:
            showSettingsWindow(
                settingsPanelRawValue: SettingsProviderPanel.updates.rawValue
            )
        default:
            break
        }
    }

    // 라벨은 표시 서비스와 사용량에 따라 바뀌므로, 외부 식별에는 바뀌지 않는 제목을 생성 직후부터 준다.
    static func makeStatusItem(autosaveName: String) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = autosaveName
        if let button = item.button {
            button.setAccessibilityTitle(AppIdentifiers.statusItemAccessibilityTitle)
            button.title = "..."
        }
        return item
    }

    func rebuildStatusItems() {
        serviceStatusHover.detach()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItem = nil
        appearanceObservation = nil
        menuBarUpdateRequestState.reset()
        menuBarContentApplicationState.reset()
        menuBarAppearanceChangeState =
            MenuBarAppearanceChangeState()

        let autosaveName =
            AppDistribution.current.channel
                == .staging
            ? AppIdentifiers.stagingStatusItemAutosaveName
            : AppIdentifiers.productionStatusItemAutosaveName
        let repairedKeys =
            StatusItemPlacementRecoveryPolicy
                .clearInvalidPreferredPosition(
                    defaults:
                        UserDefaults.standard,
                    autosaveName: autosaveName,
                    legacyDefaultItemIndex: 0,
                    maximumPreferredPosition:
                        NSScreen.screens
                            .map {
                                Double(
                                    $0.frame.maxX
                                )
                            }
                            .max()
                )
        if !repairedKeys.isEmpty {
            Logger.warning(
                "잘못된 메뉴바 위치 기본값을 정리했습니다: "
                    + repairedKeys.joined(
                        separator: ", "
                    )
            )
        }

        let item = Self.makeStatusItem(autosaveName: autosaveName)
        statusItem = item
        if let button = item.button {
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self
            serviceStatusHover.attach(to: button)
            menuBarAppearanceChangeState =
                MenuBarAppearanceChangeState(
                    initialKey:
                        MenuBarAppearanceKey(
                            button.effectiveAppearance
                        )
                )
            appearanceObservation = button.observe(
                \.effectiveAppearance,
                options: [.new]
            ) { [weak self, weak button] _, _ in
                DispatchQueue.main.async {
                    guard let self,
                          let button,
                          self.statusItem?.button === button
                    else {
                        return
                    }
                    self.handleMenuBarAppearanceChange(
                        button.effectiveAppearance
                    )
                }
            }
        }
    }

    func handleMenuBarAppearanceChange(
        _ appearance: NSAppearance
    ) {
        let key = MenuBarAppearanceKey(appearance)
        guard menuBarAppearanceChangeState
            .shouldRequestUpdate(for: key)
        else {
            return
        }
        updateMenuBar()
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        serviceStatusHover.hide()
        // VoiceOver can invoke the primary action without a mouse event.
        if NSApp.currentEvent?.type == .rightMouseUp {
            if popover?.isShown == true, !isPopoverPinned { closePopover() }
            showUnifiedContextMenu()
        } else {
            toggleUnifiedPopover()
        }
    }

    func showUnifiedContextMenu() {
        let settings = AppSettings.shared
        let runtimeServices =
            ServiceSelectionHelper.exposedServices(
                settings: settings
            )
        let menu = StatusContextMenuBuilder.build(
            settings: settings,
            runtimeServices: runtimeServices,
            refreshableServiceSet: Set(refreshableServices),
            styleConfigurations:
                statusContextStyleConfigurations(
                    for: runtimeServices,
                    settings: settings
                ),
            actions: StatusContextMenuActions(
                refreshAll: #selector(refreshClicked),
                openSettingsPanel: #selector(settingsPanelClicked(_:)),
                settings: #selector(settingsClicked),
                openProviderExternalAction:
                    #selector(openProviderExternalActionClicked(_:)),
                quit: #selector(quitClicked),
                toggleProvider: #selector(toggleProviderClicked(_:)),
                refreshProvider: #selector(refreshProviderClicked(_:)),
                changeProviderStyle: #selector(changeProviderStyleClicked(_:))
            )
        )
        applyContextMenuTarget(self, to: menu)

        // performClick은 메뉴가 닫힐 때까지 돌아오지 않는다.
        isShowingStatusContextMenu = true
        defer { isShowingStatusContextMenu = false }
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    private func applyContextMenuTarget(_ target: AppDelegate, to menu: NSMenu) {
        for item in menu.items {
            if item.action != nil {
                item.target = target
            }
            if let submenu = item.submenu {
                applyContextMenuTarget(target, to: submenu)
            }
        }
    }

    @objc func changeProviderStyleClicked(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ProviderStyleMenuSelection else { return }
        applyMenuBarStyle(payload.style, for: payload.service.providerKind)
    }

    func applyMenuBarStyle(_ style: MenuBarStyle, for kind: AppProviderKind) {
        if kind == .antigravity {
            guard let typedStyle =
                    antigravityMenuBarStyle(
                        from: style
                    )
            else {
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let runtime =
                        await antigravityRuntimeTask
                            .value
                    _ = try await runtime
                        .runtimeController
                        .updateMenuBarStyle(
                            typedStyle
                        )
                } catch {
                    Logger.warning(
                        "Antigravity 메뉴바 스타일 저장 실패: \(error.localizedDescription)"
                    )
                }
            }
            return
        }
        AppSettings.shared.setMenuBarStyle(style, for: kind)
        updateMenuBar()
    }

    @objc func refreshProviderClicked(_ sender: NSMenuItem) {
        guard let service = menuService(from: sender) else { return }
        refresh(service: service, force: true)
    }

    @objc func toggleProviderClicked(_ sender: NSMenuItem) {
        guard let service = menuService(from: sender) else { return }
        toggleProviderEnabled(service)
    }

    func toggleProviderEnabled(_ service: PopoverService) {
        let settings = AppSettings.shared
        let kind = ServiceSelectionHelper.providerKind(for: service)
        settings.setProviderEnabled(!settings.isProviderEnabled(kind), for: kind)
    }

    func menuService(from item: NSMenuItem) -> PopoverService? {
        guard let rawValue = item.representedObject as? String else { return nil }
        return PopoverService(rawValue: rawValue)
    }

    // MARK: - Menu Bar Update

    func updateMenuBar(force: Bool = false) {
        guard menuBarUpdateRequestState
            .request(force: force)
        else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.performScheduledMenuBarUpdate()
        }
    }

    private func performScheduledMenuBarUpdate() {
        guard let force =
                menuBarUpdateRequestState.consume()
        else {
            return
        }
        renderMenuBar(force: force)
        refreshServiceStatusPresentation()
    }

    private func renderMenuBar(force: Bool) {
        PopoverGeometryDiagnostics.log(
            "MenuBar update force=\(force) popoverShown=\(popover?.isShown == true) presenting=\(isPresentingPopover)"
        )

        let settings = AppSettings.shared
        guard let button = statusItem?.button else { return }
        let appearance = button.effectiveAppearance
        let appearanceKey =
            MenuBarAppearanceKey(appearance)
        let highContrast = AppSettings.shared.menuBarTextHighContrast
        let secondaryColor = MenuBarIconFactory.secondaryTextColor(highContrast: highContrast)

        let runtimeKinds = ServiceSelectionHelper
            .enabledRuntimeProviderKinds(settings: settings)
            .filter(isRuntimeProviderVisibleInMenuBar)
        PopoverGeometryDiagnostics.log(
            "MenuBar decision enabled=\(ServiceSelectionHelper.enabledRuntimeProviderKinds(settings: settings)) "
                + "rendered=\(runtimeKinds) claudeStyle=\(settings.menuBarStyle.rawValue) "
                + "claudePct=\(settings.percentageDisplay.rawValue) claudeReset=\(settings.resetTimeDisplay.rawValue)"
        )
        let compactKeySnapshots = runtimeKinds.compactMap {
            menuBarProviderSnapshot(
                for: $0,
                compact: true,
                secondaryColor: secondaryColor,
                appearance: appearance,
                renderImages: false
            )
        }

        if compactKeySnapshots.count > 1 {
            let renderKey = MenuBarRenderKey(
                appearance: appearanceKey,
                usesHighContrastText: highContrast,
                layout: .multiple(
                    compactKeySnapshots.map(\.renderKey)
                )
            )
            switch menuBarContentApplicationState.update(renderKey, force: force) {
            case .unchanged:
                return
            case .metadata:
                MenuBarStatusComposer.multipleProviderMetadata(compactKeySnapshots).applyAccessibility(to: button)
                return
            case .image:
                break
            }
            let compactSnapshots = runtimeKinds.compactMap {
                menuBarProviderSnapshot(
                    for: $0,
                    compact: true,
                    secondaryColor: secondaryColor,
                    appearance: appearance,
                    renderImages: true
                )
            }
            let content = MenuBarStatusComposer.multipleProviderContent(
                snapshots: compactSnapshots,
                secondaryColor: secondaryColor,
                appearance: appearance
            )
            if let claudeWidth = content.claudeWidth {
                menuBarContentApplicationState.compactClaudeWidth = claudeWidth
            }
            applyMenuBarContent(content, to: button)
            return
        }

        guard let activeService = resolvedMenuBarService() else {
            let renderKey = MenuBarRenderKey(
                appearance: appearanceKey,
                usesHighContrastText: highContrast,
                layout: .placeholder
            )
            guard menuBarContentApplicationState
                    .update(renderKey, force: force) == .image
            else {
                return
            }
            applyMenuBarContent(MenuBarStatusComposer.placeholder(secondaryColor: secondaryColor), to: button)
            return
        }

        guard let keySnapshot = menuBarProviderSnapshot(
            for: activeService.providerKind,
                compact: false,
            secondaryColor: secondaryColor,
            appearance: appearance,
            renderImages: false
        ) else {
            let renderKey = MenuBarRenderKey(
                appearance: appearanceKey,
                usesHighContrastText: highContrast,
                layout: .placeholder
            )
            guard menuBarContentApplicationState
                    .update(renderKey, force: force) == .image
            else {
                return
            }
            applyMenuBarContent(MenuBarStatusComposer.placeholder(secondaryColor: secondaryColor), to: button)
            return
        }
        let renderKey = MenuBarRenderKey(
            appearance: appearanceKey,
            usesHighContrastText: highContrast,
            layout: .single(keySnapshot.renderKey)
        )
        switch menuBarContentApplicationState.update(renderKey, force: force) {
        case .unchanged:
            return
        case .metadata:
            MenuBarStatusComposer.singleProviderMetadata(keySnapshot).applyAccessibility(to: button)
            return
        case .image:
            break
        }
        guard let snapshot = menuBarProviderSnapshot(
            for: activeService.providerKind,
                compact: false,
            secondaryColor: secondaryColor,
            appearance: appearance,
            renderImages: true
        ) else {
            return
        }
        let content = MenuBarStatusComposer.singleProviderContent(
            snapshot: snapshot,
            secondaryColor: secondaryColor,
            appearance: appearance
        )
        if let claudeWidth = content.claudeWidth {
            menuBarContentApplicationState.singleClaudeWidth = claudeWidth
        }
        applyMenuBarContent(content, to: button)
    }

    func menuBarProviderSnapshot(
        for kind: AppProviderKind,
        compact: Bool,
        secondaryColor: NSColor,
        appearance: NSAppearance,
        renderImages: Bool = true
    ) -> MenuBarProviderSnapshot? {
        let iconSize = compact ? AppDesign.MenuBar.multipleProviderIconSize : AppDesign.MenuBar.singleProviderIconSize
        guard isRuntimeProviderVisibleInMenuBar(kind) else {
            return nil
        }
        guard let service = kind.runtimeService else { return nil }
        switch kind {
        case .claude:
            let runtimeSnapshot = runtimeProviderSnapshot(for: service)
            guard let config = AppSettings.shared.menuBarDisplayConfig(for: .claude) else { return nil }
            let isRefreshing = isClaudeMenuBarAccountSwitchRefreshing
            let isIdleWithoutUsage =
                !isRefreshing && runtimeSnapshot.claudeUsage == nil
                && runtimeSnapshot.hasCredential && runtimeSnapshot.error == nil
            let previousWidth =
                compact
                ? menuBarContentApplicationState.compactClaudeWidth
                : menuBarContentApplicationState.singleClaudeWidth
            return MenuBarStatusComposer.claudeSnapshot(
                config: config,
                isStale: runtimeSnapshot.freshness == .stale,
                usage: runtimeSnapshot.claudeUsage,
                error: runtimeSnapshot.error,
                hasAuthError: runtimeSnapshot.hasAuthError,
                hasCredential: runtimeSnapshot.hasCredential,
                secondaryColor: secondaryColor,
                icon:
                    renderImages && config.showIcon
                    ? MenuBarIconFactory.providerMenuBarIcon(
                    for: .claude,
                    size: iconSize,
                    appearance: appearance
                ) : nil,
                systemStatus: providerSystemStatus(for: .claude),
                renderImages: renderImages,
                appearance: appearance, availability: runtimeSnapshot.quotaAvailability(),
                accountSwitchReservedWidth: isRefreshing || isIdleWithoutUsage ? (previousWidth ?? 0) : nil,
                isIdleWithoutUsage: isIdleWithoutUsage
            ).withResetCreditBadge(resetCreditBadge(for: .claude, snapshot: runtimeSnapshot))
        case .codex:
            let runtimeSnapshot = runtimeProviderSnapshot(for: service)
            guard let config = AppSettings.shared.menuBarDisplayConfig(for: .codex) else { return nil }
            return MenuBarStatusComposer.codexSnapshot(
                config: config,
                isStale: runtimeSnapshot.freshness == .stale,
                usage: runtimeSnapshot.codexUsage,
                error: runtimeSnapshot.error,
                hasAuthError: runtimeSnapshot.hasAuthError,
                isAuthenticated: runtimeSnapshot.hasCredential,
                secondaryColor: secondaryColor,
                icon:
                    renderImages && config.showIcon
                    ? MenuBarIconFactory.providerMenuBarIcon(
                    for: .codex,
                    size: iconSize,
                    appearance: appearance
                ) : nil,
                systemStatus: providerSystemStatus(for: .codex),
                renderImages: renderImages,
                appearance: appearance, availability: runtimeSnapshot.quotaAvailability()
            ).withResetCreditBadge(resetCreditBadge(for: .codex, snapshot: runtimeSnapshot))
        case .antigravity:
            guard case .content(let presentation) =
                    currentAntigravityRuntimeSnapshot
                        .quotaPresentation
            else {
                return nil
            }
            return MenuBarStatusComposer.antigravitySnapshot(
                presentation: presentation.menuBar,
                context: presentation.context,
                icon:
                    renderImages
                    ? MenuBarIconFactory.providerMenuBarIcon(
                    for: .antigravity,
                    size: iconSize,
                    appearance: appearance
                ) : nil,
                renderImages: renderImages,
                appearance: appearance, design: AppSettings.shared.menuBarDesign,
                colorMode: AppSettings.shared.menuBarColorMode,
                quotaUnits: renderImages
                    ? currentAntigravityRuntimeSnapshot.settings.map {
                        AntigravityMenuBarQuotaEditorAdapter.renderedUnits(
                            settings: $0.display, presentation: presentation, design: AppSettings.shared.menuBarDesign,
                            colorMode: AppSettings.shared.menuBarColorMode, appearance: appearance,
                            secondaryColor: secondaryColor)
                    } ?? nil : nil,
                arrangement: currentAntigravityRuntimeSnapshot.settings?.display.menuBar.arrangement
            )
        }
    }

    func isRuntimeProviderVisibleInMenuBar(
        _ kind: AppProviderKind
    ) -> Bool {
        if kind == .antigravity {
            return currentAntigravityRuntimeSnapshot
                .settings?
                .display
                .menuBar
                .isVisible
                == true
        }
        return AppSettings.shared
            .isProviderVisibleInMenuBar(kind)
    }

    private func statusContextStyleConfigurations(
        for services: [PopoverService],
        settings: AppSettings
    ) -> [
        PopoverService:
            ProviderStyleMenuConfiguration
    ] {
        Dictionary(
            uniqueKeysWithValues:
                services.compactMap { service in
                    if service == .antigravity {
                        guard
                            let style =
                                currentAntigravityRuntimeSnapshot
                                    .settings?
                                    .display
                                    .menuBar
                                    .style
                        else {
                            return nil
                        }
                        return (
                            service,
                            ProviderStyleMenuConfiguration(
                                currentStyle:
                                    menuBarStyle(
                                        from: style
                                    ),
                                availableStyles: [
                                    .none,
                                    .batteryBar,
                                    .circular,
                                ]
                            )
                        )
                    }
                    guard
                        let style = settings
                            .menuBarStyle(
                                for:
                                    service.providerKind
                            )
                    else {
                        return nil
                    }
                    return (
                        service,
                        ProviderStyleMenuConfiguration(
                            currentStyle: style,
                            availableStyles:
                                MenuBarStyle.allCases
                        )
                    )
                }
        )
    }

    private func antigravityMenuBarStyle(
        from style: MenuBarStyle
    ) -> AntigravityDisplaySettings
        .MenuBarPresentationIntent.Style?
    {
        switch style {
        case .none:
            return AntigravityDisplaySettings
                .MenuBarPresentationIntent
                .Style
                .none
        case .batteryBar:
            return .batteryBar
        case .circular:
            return .circular
        case .concentricRings,
             .dualBattery,
             .sideBySideBattery:
            return nil
        }
    }

    private func menuBarStyle(
        from style: AntigravityDisplaySettings
            .MenuBarPresentationIntent.Style
    ) -> MenuBarStyle {
        switch style {
        case .none:
            return .none
        case .batteryBar:
            return .batteryBar
        case .circular:
            return .circular
        }
    }

    static func applyRenderedContent(_ content: MenuBarRenderedContent, to button: NSStatusBarButton) {
        button.image = content.image
        if button.imagePosition != .imageOnly { button.imagePosition = .imageOnly }
        if button.attributedTitle.length != 0 { button.attributedTitle = NSAttributedString(string: "") }
        // 서비스 상태 패널이 tooltip 자리를 대신하므로 시스템 tooltip은 두지 않는다.
        if button.toolTip != nil { button.toolTip = nil }
        content.applyAccessibility(to: button)
    }

    func applyMenuBarContent(_ content: MenuBarRenderedContent, to button: NSStatusBarButton) {
        Self.applyRenderedContent(content, to: button)
        if PopoverGeometryDiagnostics.isEnabled {
            let buttonScreenFrame = button.window.map {
                NSStringFromRect($0.convertToScreen(button.convert(button.bounds, to: nil)))
            } ?? "nil"
            let buttonWindowFrame = button.window.map { NSStringFromRect($0.frame) } ?? "nil"
            let imageSize = NSStringFromSize(content.image.size)
            PopoverGeometryDiagnostics.log(
                "MenuBar apply-content imageSize=\(imageSize) buttonScreen=\(buttonScreenFrame) buttonWindow=\(buttonWindowFrame) tooltip=\(content.tooltip)"
            )
        }
    }

    // MARK: - Keyboard Shortcuts

    func setupKeyboardShortcuts() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let self,
                PopoverEscapeKey.closesPopover(
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags,
                    // 팝오버를 열 때 활성화를 요청하고 키 창으로 지정하지만, 활성화가 거부되면 키 창이 아닐 수 있다.
                    // 그때 키 입력은 창 없이 오므로, 다른 창이 키 창일 때만 Esc를 그 창에 맡긴다.
                    isInShownPopover: self.popover?.isShown == true
                        && (event.window == nil || event.window === self.popover?.contentViewController?.view.window),
                    isPinned: self.isPopoverPinned
                )
            {
                self.closePopover()
                return nil
            }
            guard event.modifierFlags.contains(.command) else { return event }

            switch event.charactersIgnoringModifiers {
            case "r":
                guard let self, self.popover?.isShown == true,
                    event.window === self.popover?.contentViewController?.view.window
                else { return event }
                self.popoverViewModel.refresh()
                return nil
            case ",":
                self?.showSettingsWindow()
                return nil
            case "u":
                // 설정 창이나 로그인 창의 Cmd+U는 그 창에 맡긴다.
                guard let self, self.popover?.isShown == true,
                    event.window === self.popover?.contentViewController?.view.window,
                    self.openSelectedProviderUsagePageAction()
                else { return event }
                return nil
            default:
                return event
            }
        }
    }

    // MARK: - Actions

    @objc func settingsClicked() {
        showSettingsWindow()
    }

    @objc func settingsPanelClicked(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String else { return }
        showSettingsWindow(settingsPanelRawValue: rawValue)
    }

    @objc func refreshClicked() {
        refreshAll(force: true)
    }

    @objc func openProviderExternalActionClicked(
        _ sender: NSMenuItem
    ) {
        guard
            let destination = sender.representedObject as? String,
            let action = AppProviderKind.allCases
                .flatMap({ $0.descriptor.externalActions })
                .first(where: {
                    $0.destination.absoluteString == destination
                })
        else {
            return
        }
        NSWorkspace.shared.open(action.destination)
    }

    @discardableResult
    func openSelectedProviderUsagePageAction() -> Bool {
        guard
            let action = popoverViewModel.selectedService
                .providerKind.descriptor.externalActions
                .first(where: { $0.kind == .usage })
        else {
            return false
        }
        NSWorkspace.shared.open(action.destination)
        return true
    }

    @objc func quitClicked() {
        NSApplication.shared.terminate(nil)
    }
}

/// transient 팝오버도 Esc를 처리한다고 보장되지 않아(macOS 27 SDK NSPopover.h) 열린 팝오버의 Esc를 앱이 직접 받는다.
/// 고정한 팝오버는 닫지 않는다.
enum PopoverEscapeKey {
    static let keyCode: UInt16 = 53

    static func closesPopover(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        isInShownPopover: Bool,
        isPinned: Bool
    ) -> Bool {
        keyCode == Self.keyCode
            && modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            && isInShownPopover
            && !isPinned
    }
}
