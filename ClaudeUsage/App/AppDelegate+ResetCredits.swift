import AppKit

extension AppDelegate {
    func resetCreditSummary(for service: PopoverService) -> ResetCreditSummary? {
        switch service {
        case .claude:
            let snapshot = runtimeProviderSnapshot(for: .claude)
            return usageAccountsController.freshClaudeCredits(
                snapshot.lastSuccessfulMetadata?.account, fetchedAt: snapshot.lastUpdated)?.summary
        case .codex: return ResetCreditSummary.codex(runtimeProviderSnapshot(for: .codex).codexUsage)
        case .antigravity: return nil
        }
    }

    func resetCreditBadge(for kind: AppProviderKind) -> MenuBarResetCreditBadge? {
        guard let service = kind.runtimeService else { return nil }
        if service == .claude, runtimeProviderSnapshot(for: .claude).freshness != .fresh { return nil }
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
        if service == .claude, let account = snapshot.lastSuccessfulMetadata?.account, let date = snapshot.lastUpdated {
            usageAccountsController.recordClaudeCreditReading(account, payload: snapshot.displayPayload, now: date)
            return
        }
        usageAccountsController.observeResetCredits(
            payload: snapshot.displayPayload,
            accountKey: snapshot.lastSuccessfulMetadata?.resetCreditAccountKey(for: service),
            fetchedAt: snapshot.lastUpdated)
    }

    func currentResetCreditReceipt(for service: PopoverService) -> ResetCreditSeenReceipt? {
        let snapshot = runtimeProviderSnapshot(for: service)
        if service == .claude {
            guard snapshot.freshness == .fresh,
                let credits = usageAccountsController.freshClaudeCredits(
                    snapshot.lastSuccessfulMetadata?.account, fetchedAt: snapshot.lastUpdated)
            else { return nil }
            return usageAccountsController.claudeCreditReceipt(for: credits.account, summary: credits.summary)
        }
        return usageAccountsController.resetCreditPresentation(
            payload: snapshot.displayPayload, service: service,
            accountKey: snapshot.lastSuccessfulMetadata?.resetCreditAccountKey(for: service),
            fetchedAt: snapshot.lastUpdated, status: snapshot.accountRowStatus(hasUsage: snapshot.hasContent)
        ).receipt
    }

    private func currentInventory(for receipt: ResetCreditSeenReceipt) -> ResetCreditSummary? {
        guard AppSettings.shared.isProviderEnabled(receipt.service.providerKind) else { return nil }
        let controller = usageAccountsController
        if controller.isMultiAccount(receipt.service), let provider = controller.provider(for: receipt.service) {
            let rows = controller.comparisonPresentation(
                provider: provider, runtime: runtimeProviderSnapshot(for: receipt.service),
                basis: AppSettings.shared.usageValueBasis(for: receipt.service)
            ).rows
            return rows.first { $0.resetCreditReceipt == receipt }?.resetCreditSummary
        }
        guard currentResetCreditReceipt(for: receipt.service) == receipt else { return nil }
        // The receipt validates the count; compare visibility against the same grouped details the popover rendered.
        return resetCreditSummary(for: receipt.service)
    }

    func recordVisibleResetCredits(_ row: ResetCreditVisibility.SeenRow) {
        guard popover?.isShown == true, popoverViewModel.selectedService == row.receipt.service,
            currentInventory(for: row.receipt) != nil
        else { return }
        viewedResetCreditRows.insert(row)
    }

    func markViewedResetCreditsSeen() {
        let viewed = viewedResetCreditRows
        viewedResetCreditRows.removeAll()
        for receipt in Set(viewed.map(\.receipt)) {
            guard let summary = currentInventory(for: receipt),
                ResetCreditVisibility.hasReadInventory(summary, receipt: receipt, viewed: viewed)
            else { continue }
            ResetCreditSeenStore.markSeen(receipt)
        }
        updateMenuBar()
        updatePopoverViewModel()
    }
}
