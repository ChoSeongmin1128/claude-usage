import AppKit

extension AppDelegate {
    func resetCreditSummary(for service: PopoverService) -> ResetCreditSummary? {
        switch service {
        case .claude: return ResetCreditSummary.claude(runtimeProviderSnapshot(for: .claude).claudeUsage)
        case .codex: return ResetCreditSummary.codex(runtimeProviderSnapshot(for: .codex).codexUsage)
        case .antigravity: return nil
        }
    }

    func resetCreditBadge(for kind: AppProviderKind) -> MenuBarResetCreditBadge? {
        guard let service = kind.runtimeService else { return nil }
        return MenuBarResetCreditBadge.resolve(
            summary: resetCreditSummary(for: service),
            isNew: ResetCreditSeenStore.isNew(accountKey: resetCreditAccountKey(for: service)),
            mode: AppSettings.shared.resetCreditMenuBarMode(for: kind))
    }

    func resetCreditAccountKey(for service: PopoverService) -> String? {
        let snapshot = runtimeProviderSnapshot(for: service)
        guard snapshot.displayPayload != nil else { return nil }
        return snapshot.lastSuccessfulMetadata?.resetCreditAccountKey(for: service)
    }

    func observeResetCredits() {
        for service in [PopoverService.claude, .codex] {
            guard runtimeProviderState(for: service).cachedAccountObservation == nil else { continue }
            observeResetCredits(for: service)
        }
    }

    func observeAcceptedAccountPreview(_ preview: RuntimeProviderState, for service: PopoverService) {
        let current = runtimeProviderState(for: service)
        guard current.cachedAccountObservation == .recent, current.lastSuccessfulAt == preview.lastSuccessfulAt,
            current.lastSuccessfulMetadata == preview.lastSuccessfulMetadata
        else { return }
        observeResetCredits(for: service)
    }

    /// Called only for a new verified result or a fresh, verified cached selection that replaces a read.
    func observeResetCredits(for service: PopoverService) {
        let summary = resetCreditSummary(for: service)
        let count =
            service == .codex
            ? runtimeProviderSnapshot(for: .codex).codexUsage?.resetCredits?.availableCount() : summary?.availableCount
        ResetCreditSeenStore.observe(summary: summary, count: count, accountKey: resetCreditAccountKey(for: service))
    }

    func recordVisibleResetCredits(_ receipt: ResetCreditSeenReceipt) {
        guard popover?.isShown == true, popoverViewModel.selectedService == receipt.service,
            resetCreditAccountKey(for: receipt.service) == receipt.accountKey
        else { return }
        resetCreditViewedReceipts[receipt.accountKey] = receipt
    }

    func markViewedResetCreditsSeen() {
        let receipts = Array(resetCreditViewedReceipts.values)
        resetCreditViewedReceipts.removeAll()
        for receipt in receipts { ResetCreditSeenStore.markSeen(receipt) }
        updateMenuBar()
        updatePopoverViewModel()
    }
}
