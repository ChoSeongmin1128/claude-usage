import AppKit

extension AppDelegate {
    // MARK: - Popover

    func setupPopovers() {
        popoverViewModel.onComparisonExpiration = { [weak self] in
            guard let self, self.popover?.isShown == true else { return }
            self.popoverViewModel.multiAccount = self.multiAccountPresentations()
            self.refreshVisiblePopoverSizeForCurrentState()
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
            let initialSize = popoverLayoutSpec(for: service).size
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
        popoverCoordinator.close()
        stopGlobalClickMonitor()
    }

    func updatePopoverViewModel() {
        for service in [PopoverService.claude, .codex] {
            let receipt = currentResetCreditReceipt(for: service)
            popoverViewModel.resetCreditReceipts[service] = receipt
            popoverViewModel.resetCreditNewness[service] = receipt != nil
        }
        let snapshots = runtimeProviderSnapshots()
        var owners: [PopoverService: PopoverViewModel.DisplayedAccount] = [:]
        for snapshot in snapshots { owners[snapshot.service] = displayedAccount(for: snapshot) }
        popoverViewModel.displayedAccounts = owners
        popoverViewModel.update(
            snapshots: snapshots,
            claudeHasReadyCredential: hasReadyClaudeCredential
        )
        popoverViewModel.systemStatus = systemStatus
        popoverViewModel.nextUsageRetryAt = nextUsageRefreshAllowedAt
        popoverViewModel.multiAccount = multiAccountPresentations()
        refreshVisiblePopoverSizeForCurrentState()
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
        let isPinned = isPopoverPinned
        popover?.behavior = isPinned ? .applicationDefined : .transient
        if isPinned || popover?.isShown != true {
            stopGlobalClickMonitor()
        } else {
            startGlobalClickMonitor()
        }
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

    func startGlobalClickMonitor() {
        stopGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
    }

    func stopGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }
}
