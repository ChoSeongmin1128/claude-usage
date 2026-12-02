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
            isNew: currentResetCreditReceipt(for: service) != nil,
            mode: AppSettings.shared.resetCreditMenuBarMode(for: kind))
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
        let snapshot = runtimeProviderSnapshot(for: service)
        guard snapshot.displayPayload != nil else { return }
        usageAccountsController.observeResetCredits(
            payload: snapshot.displayPayload,
            accountKey: snapshot.lastSuccessfulMetadata?.resetCreditAccountKey(for: service),
            fetchedAt: snapshot.lastUpdated)
    }

    func currentResetCreditReceipt(for service: PopoverService) -> ResetCreditSeenReceipt? {
        let snapshot = runtimeProviderSnapshot(for: service)
        return usageAccountsController.resetCreditPresentation(
            payload: snapshot.displayPayload, service: service,
            accountKey: snapshot.lastSuccessfulMetadata?.resetCreditAccountKey(for: service),
            fetchedAt: snapshot.lastUpdated, status: snapshot.accountRowStatus(hasUsage: snapshot.hasContent)
        ).receipt
    }

    private func isCurrentResetCreditReceipt(_ receipt: ResetCreditSeenReceipt) -> Bool {
        guard AppSettings.shared.isProviderEnabled(receipt.service.providerKind) else { return false }
        let controller = usageAccountsController
        if controller.isMultiAccount(receipt.service), let provider = controller.provider(for: receipt.service) {
            let rows = controller.comparisonPresentation(
                provider: provider, runtime: runtimeProviderSnapshot(for: receipt.service),
                basis: AppSettings.shared.usageValueBasis(for: receipt.service)
            ).rows
            return rows.contains { $0.resetCreditReceipt == receipt }
        }
        return currentResetCreditReceipt(for: receipt.service) == receipt
    }

    func recordVisibleResetCredits(_ receipt: ResetCreditSeenReceipt) {
        guard popover?.isShown == true, popoverViewModel.selectedService == receipt.service,
            isCurrentResetCreditReceipt(receipt)
        else { return }
        resetCreditViewedReceipts[receipt.accountKey] = receipt
    }

    func markViewedResetCreditsSeen() {
        let receipts = Array(resetCreditViewedReceipts.values)
        resetCreditViewedReceipts.removeAll()
        for receipt in receipts where isCurrentResetCreditReceipt(receipt) {
            ResetCreditSeenStore.markSeen(receipt)
        }
        updateMenuBar()
        updatePopoverViewModel()
    }
}
