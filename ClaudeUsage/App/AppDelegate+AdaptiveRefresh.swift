import AppKit
import Foundation

extension AppDelegate {
    func adaptiveRefreshIntervals(now: Date = Date()) -> [PopoverService: TimeInterval] {
        let isPopoverOpen = popover?.isShown ?? false
        return refreshableServices.reduce(into: [:]) { result, service in
            result[service] = AdaptiveRefreshPolicy.interval(
                .init(
                    now: now,
                    isPopoverOpen: isPopoverOpen,
                    lastPopoverOpenedAt: lastPopoverOpenedAt,
                    lastActivityAt: sessionActivityMonitor.lastActivityAt[service],
                    hasLowRemainingLimit: usageLimits(for: service).contains { limit in
                        limit.usedPercentage.map(AdaptiveRefreshPolicy.isLowRemaining) ?? false
                    }))
        }
    }

    /// 조회 결과나 화면 상태가 바뀔 때마다 주기와 초기화 직후 조회 예약을 다시 맞춘다.
    func refreshAdaptiveSchedule() {
        guard !isTerminating else { return }
        sessionActivityMonitor.watchNewDirectories()
        syncRefreshTimerState()
        scheduleResetFollowUps()
    }

    func startSessionActivityMonitoring() {
        sessionActivityMonitor.onActivity = { [weak self] _ in
            self?.syncRefreshTimerState()
        }
        sessionActivityMonitor.start()
        popoverCloseObserver = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let closedID = (notification.object as? NSPopover).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let popover = self.popover, closedID == ObjectIdentifier(popover) else { return }
                self.stopPopoverClickMonitors()
                self.markViewedResetCreditsSeen()
                self.syncRefreshTimerState()
            }
        }
    }

    func stopAdaptiveRefresh() {
        sessionActivityMonitor.stop()
        resetFollowUpTimers.values.forEach { $0.invalidate() }
        resetFollowUpTimers.removeAll()
        if let popoverCloseObserver {
            NotificationCenter.default.removeObserver(popoverCloseObserver)
            self.popoverCloseObserver = nil
        }
    }

    private func usageLimits(for service: PopoverService) -> [UsageLimit] {
        if service == .antigravity { return currentAntigravityRuntimeSnapshot.adaptiveUsageLimits }
        let snapshot = runtimeProviderSnapshot(for: service)
        if snapshot.isClaudeDisplayPreviewUnverified { return [] }
        switch snapshot.displayPayload {
        case .claude(let usage): return UsageLimitCatalog.claude(usage)
        case .codex(let usage): return UsageLimitCatalog.codex(usage)
        case nil: return []
        }
    }

    /// 초기화 뒤 허용되는 첫 시각까지 예약을 유지한다.
    func scheduleResetFollowUps(now: Date = Date()) {
        guard !isTerminating else { return }
        for service in PopoverService.allCases {
            let wanted = refreshableServices.contains(service)
            if wanted {
                let pending = resetFollowUpDueDates[service]
                if pending.map({ $0 > now }) ?? true {
                    resetFollowUpDueDates[service] = AdaptiveRefreshPolicy.nextResetFollowUp(
                        resetDates: usageLimits(for: service).compactMap(\.resetAt), now: now)
                }
            } else {
                resetFollowUpDueDates[service] = nil
            }
            let fireDate: Date?
            if refreshConfiguration.autoRefresh, shouldPollRuntimeProviders, let due = resetFollowUpDueDates[service] {
                fireDate = resetFollowUpFireDate(for: service, due: due, now: now)
            } else {
                fireDate = nil
            }
            if let fireDate, resetFollowUpTimers[service]?.fireDate == fireDate { continue }
            resetFollowUpTimers[service]?.invalidate()
            resetFollowUpTimers[service] = nil
            guard let fireDate else { continue }
            let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.performResetFollowUp(for: service) }
            }
            RunLoop.main.add(timer, forMode: .common)
            resetFollowUpTimers[service] = timer
        }
    }

    private func resetFollowUpFireDate(for service: PopoverService, due: Date, now: Date) -> Date? {
        if service == .antigravity {
            if let task = antigravityRefreshTask, !task.isCancelled { return nil }
            if case .blocked = currentAntigravityRuntimeSnapshot.readiness { return nil }
            return AdaptiveRefreshPolicy.resetFollowUpFireDate(
                due: due, now: now,
                minimumAllowedAt: currentAntigravityRuntimeSnapshot.lastAttemptAt?
                    .addingTimeInterval(AdaptiveRefreshPolicy.minimumInterval))
        }

        if service == .claude, let managed = usageAccountsController.managedClaudeSnapshot() {
            guard usageAccountsController.managedClaudeSelection != nil, !managed.isLoading, !managed.hasAuthError
            else { return nil }
            return AdaptiveRefreshPolicy.resetFollowUpFireDate(
                due: due, now: now, retryAllowedAt: managed.nextRefreshAllowedAt)
        }
        let state = runtimeProviderState(for: service)
        if service == .codex {
            if codexRefreshController.isPreparing { return nil }
            if state.hasAuthError { return nil }
        }
        if state.isLoading {
            if state.loadingStartedAt == nil { return nil }
            if service == .codex, case .account = usageAccountsController.codexMenuBarTarget { return nil }
        }
        let retryAllowedAt = [state.serverRetryNotBefore, state.nextRefreshAllowedAt].compactMap { $0 }.max()
        return AdaptiveRefreshPolicy.resetFollowUpFireDate(
            due: due, now: now,
            retryAllowedAt: retryAllowedAt,
            inFlightStaleAt: state.isLoading
                ? state.loadingStartedAt?.addingTimeInterval(RefreshExecutionPolicy.inFlightStaleAfter) : nil)
    }

    private func performResetFollowUp(for service: PopoverService) {
        resetFollowUpTimers[service] = nil
        guard !isTerminating, refreshConfiguration.autoRefresh, shouldPollRuntimeProviders,
            refreshableServices.contains(service), let due = resetFollowUpDueDates[service]
        else { return }
        let now = Date()
        guard let allowedAt = resetFollowUpFireDate(for: service, due: due, now: now), allowedAt <= now else {
            scheduleResetFollowUps(now: now)
            return
        }
        if service == .claude, usageAccountsController.hasManagedClaudeSelection {
            // A deferral leaves the due date intact. Re-arm after the next state change.
            guard refreshUsage(force: true) != nil else { return }
        } else {
            performRuntimeAction(.refresh(service: service, force: false))
        }
        scheduleResetFollowUps(now: now)
    }

    func consumeResetFollowUp(for service: PopoverService, now: Date = Date()) {
        guard let due = resetFollowUpDueDates[service], due <= now else { return }
        resetFollowUpDueDates[service] = nil
    }

}


extension AntigravityRuntimeSnapshot {
    var adaptiveUsageLimits: [UsageLimit] {
        switch presentationState {
        case .ready(let snapshot), .partial(let snapshot, _), .stale(let snapshot, _):
            return UsageLimitCatalog.antigravity(snapshot)
        case .refreshing(let previous):
            return previous.map(UsageLimitCatalog.antigravity) ?? []
        default:
            return []
        }
    }
}
