import Foundation

extension PopoverViewModel {
    struct LayoutResult {
        let spec: PopoverLayoutSpec
        let sections: [PopoverDisplaySection]
    }

    func layoutWithSections(for service: PopoverService, settings: AppSettings) -> LayoutResult {
        let density: PopoverDensity = settings.popoverCompact ? .compact : .standard
        let phase = contentPhase(for: service, settings: settings)
        let sections = displaySections(for: service, density: density, settings: settings)
        let rowCount: Int
        if service == .antigravity,
           phase == .content,
           case .content(let presentation) =
                antigravityRuntimeSnapshot.quotaPresentation
        {
            if density == .compact {
                rowCount = max(
                    1,
                    presentation.compact.metrics.count
                )
            } else {
                rowCount = max(
                    1,
                    presentation.groups.reduce(1) {
                        $0 + 1 + $1.lanes.count
                    }
                )
            }
        } else {
            rowCount = phase == .content
                ? sections.reduce(0) { $0 + Self.rowCount(for: $1, density: density) }
                : 0
        }
        let spec = PopoverLayoutMetrics.layoutSpec(
            density: density,
            phase: phase,
            sections: sections,
            rowCount: rowCount,
            preferredStandardBodyHeight:
                standardBodyHeight(
                    for: service,
                    phase: phase,
                    sections: sections
                ),
            // Claude 미인증은 두 버튼짜리 rich 패널을 쓰므로 본문 뷰포트가 더 필요하다.
            // (PopoverView.providerBodyContent의 분기와 같은 조건이어야 한다.)
            richAuthPanel: phase == .authRequired && service == .claude,
            showsCompactIdentity: density.isCompact
                && compactHeaderContext(for: service, settings: settings)?.accountLabel != nil
        )
        let showsIntroduction =
            phase == .content && isDesignIntroductionPresented
            && settings.menuBarDesign == .classic
        return LayoutResult(spec: showsIntroduction ? spec.includingDesignIntroduction() : spec, sections: sections)
    }

    private static func rowCount(for section: PopoverDisplaySection, density: PopoverDensity) -> Int {
        if density.isCompact, case .accountQuotaGroup(let group) = section.payload { return group.compactRowCount }
        return section.displayRowCount
    }

    private func standardBodyHeight(
        for service: PopoverService,
        phase: PopoverContentPhase,
        sections: [PopoverDisplaySection]
    ) -> CGFloat? {
        guard phase == .content else {
            return nil
        }
        guard service == .antigravity else {
            guard !sections.isEmpty else {
                return PopoverLayoutMetrics
                    .standardInteractiveStatusPanelHeight
            }
            return PopoverLayoutMetrics
                .standardCatalogContentHeight(
                    sections: sections,
                    fallbackRowCount: max(sections.count, 1)
                )
        }
        guard case .content(let presentation) =
            antigravityRuntimeSnapshot
                .quotaPresentation
        else {
            return nil
        }
        return PopoverLayoutMetrics
            .standardAntigravityContentHeight(
                laneCounts: presentation.groups.map {
                    $0.lanes.count
                }
            )
    }

    func layoutSpec(for service: PopoverService, settings: AppSettings) -> PopoverLayoutSpec {
        layoutWithSections(for: service, settings: settings).spec
    }

    func compactHeaderContext(
        for service: PopoverService,
        settings: AppSettings
    ) -> CompactPopoverHeaderContext? {
        if service == .antigravity {
            guard case .content(let presentation) = antigravityRuntimeSnapshot.quotaPresentation else { return nil }
            let status: CompactPopoverHeaderContext.Status
            switch presentation.context.phase {
            case .current: return nil
            case .refreshing: status = .refreshing
            case .stale: status = .refreshFailed
            }
            return CompactPopoverHeaderContext(
                accountLabel: presentation.identityRail.accountLabel, status: status,
                showsPreviousValue: status == .refreshFailed,
                lastSuccessLabel: presentation.identityRail.freshnessLabel)
        }
        let state = runtimeServiceState(
            for: service,
            settings: settings
        )
        if let table = multiAccount[service], !table.rows.isEmpty { return nil }
        let owner = displayedAccounts[service]
        let showsAccount =
            owner?.hasMultipleAccounts == true
            || (service == .claude && (usageHealthSnapshot?.accounts.count ?? 0) > 1)
        let accountLabel = owner?.name ?? (service == .claude ? claudeAccountPresentation?.compactLabel : nil)
        var context =
            CompactPopoverHeaderPresentationPolicy
            .resolve(
                showsAccount: showsAccount,
                accountLabel: accountLabel,
                isLoading: state.isLoading,
                isAuthenticationRequired:
                    state.isAuthRequired,
                hasRefreshError:
                    state.error != nil,
                showsPreviousValue: state.freshness == .stale,
                claudeCodeCredentialIssue:
                    service == .claude ? claudeCodeCredentialIssue : nil
            )
        if (state.error != nil || state.freshness == .stale), let lastUpdated = state.lastUpdated {
            context?.lastSuccessLabel = Self.relativeTimestamp(for: lastUpdated)
        }
        return context
    }

    func identityRailProjection(
        for service: PopoverService
    ) -> ProviderIdentityRailProjection? {
        guard service == .antigravity,
              case .content(let presentation) =
                antigravityRuntimeSnapshot
                    .quotaPresentation
        else {
            return nil
        }
        return presentation.identityRail
    }

    func compactContentRowCount(
        for service: PopoverService,
        catalogSections:
            [PopoverDisplaySection]
    ) -> Int {
        guard service == .antigravity,
              case .content(let presentation) =
                antigravityRuntimeSnapshot
                    .quotaPresentation
        else {
            return catalogSections.reduce(0) { $0 + Self.rowCount(for: $1, density: .compact) }
        }
        return presentation.compact.metrics.count
    }

    func shouldRequestRefreshWhenVisible(
        for service: PopoverService,
        settings: AppSettings
    ) -> Bool {
        guard service != .antigravity else {
            return false
        }
        let state = runtimeServiceState(
            for: service,
            settings: settings
        )
        return !state.hasContent
            || state.error?.isTemporaryFailure
                == true
    }

    func contentPhase(for service: PopoverService, settings: AppSettings) -> PopoverContentPhase {
        let runtimeState = runtimeServiceState(for: service, settings: settings)
        if service == .antigravity {
            guard settings.isProviderEnabled(.antigravity) else {
                return .empty
            }
            switch antigravityRuntimeSnapshot.readiness {
            case .bootstrapping:
                return .loading
            case .blocked:
                return .error
            case .shuttingDown:
                return .empty
            case .idle, .ready:
                break
            }
            if antigravityRuntimeSnapshot.hasQuotaContent {
                return .content
            }
            if runtimeState.isAuthRequired {
                return .authRequired
            }
            switch antigravityRuntimeSnapshot.presentationState {
            case .refreshing:
                return .loading
            case .failed:
                return .error
            case .disabled:
                return .empty
            case .ready, .partial, .stale:
                return .empty
            }
        }
        if let comparison = multiAccount[service], !comparison.rows.isEmpty {
            return .content
        }
        if runtimeState.isAuthRequired {
            return .authRequired
        }
        if runtimeState.isLoading && !runtimeState.hasContent {
            return .loading
        }
        if runtimeState.error != nil && !runtimeState.hasContent {
            return .error
        }
        if runtimeState.hasContent {
            return .content
        }
        return .empty
    }

    /// provider 구분 없이 동작하는 통합 섹션 생성기.
    ///
    /// 동작:
    /// 1. 해당 provider의 `UsageItemCatalog`를 찾고
    /// 2. 사용자가 저장한 visible 항목 ID를 순서대로 읽고
    /// 3. Catalog가 각 ID를 섹션으로 변환
    /// 4. Claude의 `modelUsage`처럼 1:N 확장이 필요한 항목은 `expandedSections`로 처리
    /// 5. compact density에서는 `.primary` 섹션만 반환
    func displaySections(
        for service: PopoverService,
        density: PopoverDensity,
        settings: AppSettings
    ) -> [PopoverDisplaySection] {
        // Antigravity v2는 동적 lane과 계정/출처 경계를 보존해야 하므로
        // legacy UsageItemContext/Catalog로 다시 평탄화하지 않는다.
        if service == .antigravity {
            return []
        }

        guard let catalog =
                UsageItemCatalogRegistry.catalog(
                    for: service
                )
        else {
            return []
        }
        let visibleItems = settings.effectivePopoverItems(for: service, density: density).filter(\.visible)
        let context = makeContext(for: service, density: density, settings: settings)

        var sections: [PopoverDisplaySection] = []
        let multi = multiAccount[service]
        if let restriction = context.quotaAvailability.accountRestriction,
            multi == nil || multi?.rows.contains(where: \.isRuntime) == true
        {
            sections.append(
                PopoverDisplaySection(
                    id: "quota-account-restriction", kind: .status, importance: .primary,
                    payload: .status(PopoverStatusSectionData(title: restriction, error: nil, statusText: "한도 도달"))))
        }
        for item in visibleItems {
            let original = catalog.expandedSections(for: item.id, context: context)
            let effective =
                multi?.sections(
                    for: item.id, runtimeSections: original,
                    timeStyle: service == .codex ? settings.codexTimeFormat : settings.timeFormat) ?? original
            sections.append(contentsOf: effective)
        }
        if density == .compact {
            sections = sections.filter { $0.importance == .primary }
        }
        return sections
    }

    // MARK: - Context 조립

    var claudeAccountPresentation: ClaudeUsageAccountPresentation? {
        let current = snapshot(for: .claude)
        let metadata = current?.hasContent == true ? current?.lastSuccessfulMetadata : current?.lastAttemptMetadata
        return ClaudeUsageAccountPresentation.resolve(
            metadata: metadata, storedAccounts: usageHealthSnapshot?.accounts ?? [])
    }

    private func makeContext(
        for service: PopoverService, density: PopoverDensity, settings: AppSettings
    ) -> UsageItemContext {
        return UsageItemContext(
            density: density,
            settings: settings,
            claudeUsage: claudeUsage,
            claudeOverage: overage,

            codexUsage: codexUsage,
            codexError: snapshot(for: .codex)?.error,
            claudeOverageUpdatedAt: snapshot(for: .claude)?.claudeOverageUpdatedAt,
            claudeOverageIsStale: snapshot(for: .claude)?.claudeOverageIsStale ?? false,
            resetCreditNewness: resetCreditNewness,
            resetCreditReceipts: resetCreditReceipts,
            quotaAvailability: snapshot(for: service)?.quotaAvailability() ?? .empty
        )
    }
}
