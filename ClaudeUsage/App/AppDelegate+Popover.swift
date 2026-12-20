import AppKit

extension AppDelegate {
    // MARK: - Popover

    func setupPopovers() {
        popoverViewModel.onSelectMenuBarAccount = { [weak self] id, service in
            self?.usageAccountsController.selectMenuBarAccount(id, for: service)
        }
        popoverViewModel.onRefreshComparisonAccounts = { [weak self] service in
            self?.usageAccountsController.refreshIfNeeded(force: true, service: service)
        }
        popoverViewModel.onResetCreditVisible = { [weak self] receipt in self?.recordVisibleResetCredits(receipt) }
        popoverCoordinator.configure(
            initialService: resolvedPopoverService(),
            onRefreshService: { [weak self] service in
                if service == .claude {
                    self?.retryClaudeUsageFromUser()
                } else {
                    self?.refresh(service: service, force: true)
                }
            },
            onOpenSettingsDestination: { [weak self] destination in
                self?.closePopover()
                self?.showSettingsWindow(destination: destination)
            },
            onServiceSelected: { [weak self] service in
                guard let self else { return }
                ServiceSelectionHelper.setActivePopoverService(service, settings: AppSettings.shared)
                self.refreshVisiblePopoverSizeForCurrentState()
                self.refreshServiceIfNeededOnTabSwitch(service)
            },
            onLayoutChanged: { [weak self] service, reason in
                self?.refreshPopoverSizeIfShown(service: service, reason: reason)
            },
            onPinChanged: { _, isPinned in
                AppSettings.shared.popoverPinned = isPinned
            },
            onStartClaudeLogin: { [weak self] in
                self?.closePopover()
                self?.reconnectClaude()
            }
        )

        applyPopoverBehavior()
    }

    func toggleUnifiedPopover() {
        serviceStatusHover.hide()
        guard let button = statusItem?.button else { return }
        guard let currentPopover = popover else { return }

        if !ServiceSelectionHelper.hasAnyEnabledService(settings: AppSettings.shared) {
            showSettingsWindow()
            return
        }

        if currentPopover.isShown {
            closePopover()
        } else {
            isPresentingPopover = true
            let service = resolvedPopoverService()
            PopoverGeometryDiagnostics.resetSession("show service=\(service.rawValue)")
            popoverViewModel.selectService(service)
            popoverCoordinator.rebuildPopover()
            guard let popover = popover else {
                isPresentingPopover = false
                return
            }
            applyPopoverBehavior()
            updatePopoverViewModel()
            let initialSize = popoverCoordinator.presentationSize()
            // show() 전에 크기를 명시적으로 설정하여 fittingSize에 의한 확장 방지
            popover.contentViewController?.preferredContentSize = initialSize
            popover.contentSize = initialSize
            logPopoverPresentationState("before-show", button: button, requestedSize: initialSize)
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // 시스템 글라스는 팝오버 창이 key일 때와 아닐 때 다르게 그려져, 첫 클릭 전후로 배경이 바뀐다.
            popover.contentViewController?.view.window?.makeKey()
            popoverCoordinator.beginWindowDiagnosticsIfNeeded()
            logPopoverPresentationState("after-show", button: button, requestedSize: initialSize)
            refreshVisiblePopoverSizeForCurrentState()
            lastPopoverOpenedAt = Date()
            refreshServiceIfNeededOnTabSwitch(service)
            syncRefreshTimerState()
            DispatchQueue.main.async { [weak self] in
                self?.isPresentingPopover = false
            }
            applyPopoverBehavior()
        }
    }

    func closePopover() {
        isPresentingPopover = false
        stopPopoverClickMonitors()
        popoverCoordinator.close()
        scheduleUsagePresentationUpdate(after: Date())
    }

    func updatePopoverViewModel() {
        let now = Date()
        let snapshots = runtimeProviderSnapshots()
        let claude = snapshots.first { $0.service == .claude }
        let claudeCredits = claude.map {
            usageAccountsController.selectedClaudeResetCredits(for: $0)
        }
        for service in [PopoverService.claude, .codex] {
            let receipt = service == .claude ? claudeCredits?.receipt : currentResetCreditReceipt(for: service)
            popoverViewModel.resetCreditReceipts[service] = receipt
            popoverViewModel.resetCreditNewness[service] = receipt != nil
        }
        var owners: [PopoverService: PopoverViewModel.DisplayedAccount] = [:]
        for snapshot in snapshots { owners[snapshot.service] = displayedAccount(for: snapshot) }
        popoverViewModel.displayedAccounts = owners
        popoverViewModel.update(
            snapshots: snapshots,
            claudeHasReadyCredential: hasReadyClaudeCredential,
            claudeResetCredits: claudeCredits?.presentation ?? .unknown
        )
        popoverViewModel.systemStatus = systemStatus
        popoverViewModel.nextUsageRetryAt = claude?.nextRefreshAllowedAt
        popoverViewModel.multiAccount = multiAccountPresentations(now: now)
        scheduleUsagePresentationUpdate(after: now)
        refreshVisiblePopoverSizeForCurrentState()
    }

    private func scheduleUsagePresentationUpdate(after now: Date) {
        guard !isTerminating else { return }
        let deadline = popoverViewModel.nextUsagePresentationDeadline(
            after: now, includesComparisons: isPresentingPopover || popover?.isShown == true)
        guard usagePresentationTimer?.fireDate != deadline else { return }
        usagePresentationTimer?.invalidate()
        usagePresentationTimer = deadline.map { fireDate in
            let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.usagePresentationTimer = nil
                    self.updatePopoverViewModel()
                    self.updateMenuBar()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }

    /// Read the owner attached to these values, including when showing the last successful report.
    func displayedAccount(for snapshot: RuntimeProviderSnapshot) -> PopoverViewModel.DisplayedAccount? {
        let accounts = usageAccountsController.accounts[snapshot.service] ?? []
        guard let candidate = snapshot.lastSuccessfulMetadata?.account,
            let account = accounts.first(where: { $0.matches(candidate) })
        else { return nil }
        return .init(name: usageAccountsController.displayName(for: account), hasMultipleAccounts: accounts.count > 1)
    }

    func resolvedPopoverService() -> PopoverService {
        ServiceSelectionHelper.resolvedPopoverService(settings: AppSettings.shared)
    }

    func resolvedMenuBarService() -> PopoverService? {
        ServiceSelectionHelper.resolvedMenuBarService(
            settings: AppSettings.shared,
            isVisible:
                isRuntimeProviderVisibleInMenuBar
        )
    }

    var isPopoverPinned: Bool {
        AppSettings.shared.popoverPinned
    }

    func applyPopoverBehavior() {
        guard let popover, popover.isShown, !isPopoverPinned else {
            stopPopoverClickMonitors()
            return
        }
        startPopoverClickMonitors(for: popover)
    }

    func refreshServiceIfNeededOnTabSwitch(_ service: PopoverService) {
        usageAccountsController.refreshIfNeeded()
        guard let action = RefreshOrchestration.actionForTabSwitch(
                state: runtimePresentationState(for: service)
        ) else { return }

        performRuntimeAction(action)
    }

    func refreshPopoverSizeIfShown(service: PopoverService, reason: PopoverLayoutRefreshReason) {
        let requestedSize = popoverLayoutSpec(for: service).size
        logPopoverPresentationState(
            "request-size reason=\(reason.rawValue) service=\(service.rawValue)", requestedSize: requestedSize)
        popoverCoordinator.refreshSizeIfShown()
    }

    func popoverLayoutSpec(for service: PopoverService) -> PopoverLayoutSpec {
        popoverViewModel.layoutSpec(for: service, settings: AppSettings.shared)
    }

    func refreshVisiblePopoverSizeForCurrentState() {
        popoverCoordinator.refreshSizeIfShown()
    }

    func logPopoverPresentationState(
        _ label: String,
        button: NSStatusBarButton? = nil,
        requestedSize: CGSize? = nil
    ) {
        let buttonFrame = button.map { NSStringFromRect($0.bounds) } ?? "nil"
        let buttonWindowFrame = button?.window.map { NSStringFromRect($0.frame) } ?? "nil"
        let buttonScreenFrame = button.flatMap { button in
            button.window.map { window in
                NSStringFromRect(window.convertToScreen(button.convert(button.bounds, to: nil)))
            }
        } ?? "nil"
        let windowFrame = popover?.contentViewController?.view.window.map { NSStringFromRect($0.frame) } ?? "nil"
        let contentSize = popover.map { "\($0.contentSize.width.rounded())x\($0.contentSize.height.rounded())" } ?? "nil"
        let requested = requestedSize.map { "\($0.width.rounded())x\($0.height.rounded())" } ?? "nil"

        PopoverGeometryDiagnostics.log(
            "PopoverGeometry \(label) service=\(popoverViewModel.selectedService.rawValue) shown=\(popover?.isShown == true) requested=\(requested) contentSize=\(contentSize) buttonBounds=\(buttonFrame) buttonWindow=\(buttonWindowFrame) buttonScreen=\(buttonScreenFrame) popoverWindow=\(windowFrame) appActive=\(NSApp.isActive) popoverKey=\(popover?.contentViewController?.view.window?.isKeyWindow == true)"
        )
    }

    private func startPopoverClickMonitors(for popover: NSPopover) {
        guard popoverLocalClickMonitor == nil, popoverGlobalClickMonitor == nil else { return }
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        popoverLocalClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown) {
            [weak self, weak popover] event in
            if let popover { self?.dismissPopoverOnOutsideClick(event, popover: popover) }
            return event
        }
        popoverGlobalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) {
            [weak self, weak popover] event in
            if let popover { self?.dismissPopoverOnOutsideClick(event, popover: popover, isGlobal: true) }
        }
    }

    private func dismissPopoverOnOutsideClick(_ event: NSEvent, popover: NSPopover, isGlobal: Bool = false) {
        guard self.popover === popover, popover.isShown, !isPopoverPinned,
            PopoverOutsideClick.shouldDismiss(
                event, isGlobal: isGlobal, anchor: statusItem?.button,
                anchorScreenFrame: serviceStatusHover.anchorProvider()?.itemFrame,
                popoverWindow: popover.contentViewController?.view.window)
        else { return }
        closePopover()
    }

    func stopPopoverClickMonitors() {
        if let monitor = popoverLocalClickMonitor {
            NSEvent.removeMonitor(monitor)
            popoverLocalClickMonitor = nil
        }
        if let monitor = popoverGlobalClickMonitor {
            NSEvent.removeMonitor(monitor)
            popoverGlobalClickMonitor = nil
        }
    }
}

enum PopoverOutsideClick {
    static func shouldDismiss(
        _ event: NSEvent, isGlobal: Bool = false, anchor: NSView?, anchorScreenFrame: NSRect?, popoverWindow: NSWindow?
    ) -> Bool {
        if !isGlobal, let window = event.window {
            if window === popoverWindow { return false }
            if let anchor, window === anchor.window {
                let location = anchor.convert(event.locationInWindow, from: nil)
                return !anchor.bounds.contains(location)
            }
            return true
        }
        // With no local event window, use the event's screen position in AppKit's coordinate system.
        let screenLocation = event.cgEvent?.unflippedLocation ?? event.locationInWindow
        return anchorScreenFrame?.contains(screenLocation) != true
    }

    static func shouldDismissOnDeactivation(
        isShown: Bool, isPinned: Bool, isPrimaryOrSecondaryMousePressed: Bool,
        pointerLocation: NSPoint, anchorScreenFrame: NSRect?
    ) -> Bool {
        guard isShown, !isPinned else { return false }
        // A primary or secondary press on the button still belongs to its mouse-up action.
        return !isPrimaryOrSecondaryMousePressed || anchorScreenFrame?.contains(pointerLocation) != true
    }
}
