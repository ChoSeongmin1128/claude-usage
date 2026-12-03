import AppKit

extension UsageAccountsController {
    func selectedClaudeResetCredits(for snapshot: RuntimeProviderSnapshot, now: Date = Date())
        -> (presentation: ClaudeResetCreditPresentation, receipt: ResetCreditSeenReceipt?)
    {
        guard snapshot.service == .claude else { return (.unknown, nil) }
        let candidate = snapshot.lastSuccessfulMetadata?.account
        let owner: UsageAccount?
        if hasManagedClaudeSelection {
            owner = managedClaudeSelection.flatMap { selected in
                guard candidate.map(selected.matches) ?? true else { return nil }
                return selected
            }
        } else {
            owner = candidate.flatMap { verified in
                accounts[.claude]?.first { $0.matches(verified) && isRuntime($0) }
            }
        }
        guard let owner, owner.identity.mergeKey != nil, !isArchived(owner) else {
            return (.unknown, nil)
        }
        if snapshot.hasCredential, !snapshot.hasAuthError, !snapshot.isClaudeDisplayPreviewUnverified,
            let credits = freshClaudeCredits(candidate, fetchedAt: snapshot.lastUpdated, now: now),
            credits.account.id == owner.id
        {
            return (.current(credits.summary), claudeCreditReceipt(for: owner, summary: credits.summary))
        }
        if let previous = lastClaudeCreditObservation(for: owner, now: now) {
            return (.lastConfirmed(count: previous.count, at: previous.observedAt), nil)
        }
        return (.unknown, nil)
    }
}

extension AppDelegate {
    func resetCreditSummary(for service: PopoverService) -> ResetCreditSummary? {
        switch service {
        case .claude:
            return usageAccountsController.selectedClaudeResetCredits(for: runtimeProviderSnapshot(for: .claude))
                .presentation.currentSummary
        case .codex: return ResetCreditSummary.codex(runtimeProviderSnapshot(for: .codex).codexUsage)
        case .antigravity: return nil
        }
    }

    func resetCreditBadge(for kind: AppProviderKind, snapshot: RuntimeProviderSnapshot) -> MenuBarResetCreditBadge? {
        guard let service = kind.runtimeService else { return nil }
        if service == .claude {
            let credits = usageAccountsController.selectedClaudeResetCredits(for: snapshot)
            return MenuBarResetCreditBadge.resolve(
                summary: credits.presentation.currentSummary, isNew: credits.receipt != nil,
                mode: AppSettings.shared.resetCreditMenuBarMode(for: kind))
        }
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
    func observeResetCredits(for service: PopoverService, credentialRevision: String? = nil) {
        let snapshot = runtimeProviderSnapshot(for: service)
        guard snapshot.displayPayload != nil else { return }
        if service == .claude, let account = snapshot.lastSuccessfulMetadata?.account, let date = snapshot.lastUpdated {
            usageAccountsController.recordClaudeCreditReading(
                account, payload: snapshot.displayPayload, now: date, credentialRevision: credentialRevision)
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
            return usageAccountsController.selectedClaudeResetCredits(for: snapshot).receipt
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
