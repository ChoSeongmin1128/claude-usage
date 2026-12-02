import Combine
import Foundation

@MainActor
final class NotificationManager: ObservableObject {
    static let shared = NotificationManager()
    @Published private(set) var inventories: [PopoverService: [UsageLimit]] = [:]
    private var owners: [PopoverService: String] = [:]
    private var trackers: [String: Tracker] = [:]
    private let settings: AppSettings
    @Published private(set) var permissionDenied = false
    private var settingsObservers = Set<AnyCancellable>()
    private let deliverer: NotificationDelivering

    init(deliverer: NotificationDelivering = UserNotificationDeliverer(), settings: AppSettings = .shared) {
        self.deliverer = deliverer
        self.settings = settings
        settings.$providerSelectionRevision.sink { [weak self] _ in
            guard let self else { return }
            for service in PopoverService.allCases where !self.settings.isProviderEnabled(service.providerKind) {
                self.updateAccountBoundary(service, accountID: nil)
            }
        }.store(in: &settingsObservers)
        settings.$notificationsEnabled.filter { !$0 }.sink { [weak self] _ in
            self?.trackers.removeAll()
        }.store(in: &settingsObservers)
        for (service, changes) in [
            (PopoverService.claude, settings.$claudeAlertEnabled), (.codex, settings.$codexAlertEnabled),
        ] {
            changes.filter { !$0 }.sink { [weak self] _ in self?.clearThresholds(for: service) }
                .store(in: &settingsObservers)
        }
        settings.$storedNotificationTargets.sink { [weak self] selection in
            guard let self else { return }
            trackers = trackers.filter { selection.isSelected($0.key, provider: $0.value.provider) }
        }.store(in: &settingsObservers)
    }

    func requestPermission() async {
        await deliverer.requestPermission()
        await refreshPermissionStatus()
    }

    func refreshPermissionStatus() async {
        permissionDenied = await deliverer.isPermissionDenied()
    }

    private func clearThresholds(for provider: PopoverService) {
        trackers = trackers.filter { $0.value.provider != provider }
    }

    func hasIdentifiedAccount(for provider: PopoverService) -> Bool { owners[provider] != nil }

    static let antigravityCLILoginOwner = "agy-cli-login"

    func deliverAccountNotice(title: String, body: String) { deliverer.deliver(title: title, body: body) }

    func updateAccountBoundary(_ provider: PopoverService, accountID: String?) {
        let trimmed = accountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed?.isEmpty == false ? trimmed : nil
        guard owners[provider] != normalized else { return }
        owners[provider] = normalized
        inventories[provider] = []
        trackers = trackers.filter { $0.value.provider != provider }
    }

    func checkClaude(_ usage: ClaudeUsageResponse, accountID: String?, policy: ClaudeNotificationPolicy?) {
        check(
            provider: .claude, accountID: accountID, limits: UsageLimitCatalog.claude(usage),
            isEnabled: settings.claudeAlertEnabled, policy: policy
        ) { limit in
            switch limit.legacyKey {
            case "fiveHour": return self.settings.alertFiveHourEnabled
            case "weekly": return self.settings.alertWeeklyEnabled
            default: return false
            }
        }
    }

    func checkCodex(_ usage: CodexUsageResponse, accountID: String?) {
        check(
            provider: .codex, accountID: accountID, limits: UsageLimitCatalog.codex(usage),
            isEnabled: settings.codexAlertEnabled
        ) { $0.legacyKey == "base" }
    }

    func observeAntigravityAlertPreference(_ enabled: Bool) {
        if !enabled { clearThresholds(for: .antigravity) }
    }

    func checkAntigravityThresholds(snapshot: AntigravityRuntimeSnapshot) {
        if let enabled = snapshot.settings?.display.notifications.isEnabled {
            observeAntigravityAlertPreference(enabled)
        }
        let quota: AntigravityQuotaSnapshot
        // Display-only, stale or in-flight snapshots must not emit new alerts.
        switch snapshot.presentationState {
        case .ready(let current), .partial(let current, _): quota = current
        case .refreshing(let previous):
            if previous == nil { updateAccountBoundary(.antigravity, accountID: nil) }
            return
        case .stale:
            clearThresholds(for: .antigravity)
            return
        default:
            updateAccountBoundary(.antigravity, accountID: nil)
            return
        }
        guard let display = snapshot.settings?.display else { return }
        // CLI 보고에는 계정 정보가 없어 현재 AGY CLI 로그인 하나를 알림 주체로 본다.
        check(
            provider: .antigravity, accountID: Self.antigravityCLILoginOwner,
            limits: UsageLimitCatalog.antigravity(quota),
            isEnabled: display.notifications.isEnabled
        ) { limit in
            guard let raw = limit.legacyKey else { return false }
            return !display.standard.hiddenLaneIDs.contains(AntigravityQuotaLaneID(rawValue: raw))
        }
    }

    /// The provider adapter owns source interpretation; the evaluator owns one
    /// account-scoped history for each stable quota ID, regardless of UI ordering.
    func check(
        provider: PopoverService, accountID: String?, limits: [UsageLimit], isEnabled: Bool,
        policy: ClaudeNotificationPolicy? = nil, legacySelection: (UsageLimit) -> Bool
    ) {
        guard settings.isProviderEnabled(provider.providerKind) else {
            updateAccountBoundary(provider, accountID: nil)
            return
        }
        updateAccountBoundary(provider, accountID: accountID)
        let limits = limits.filter { $0.provider == provider }
        var selection = settings.notificationTargets
        if owners[provider] != nil {
            selection.observe(limits, provider: provider, legacySelection: legacySelection)
            if selection != settings.notificationTargets { settings.notificationTargets = selection }
        }
        let currentIDs = Set(limits.map(\.id))
        let selectedIDs = selection.providers[provider.rawValue]?.selectedIDs ?? []
        let absent = (inventories[provider] ?? [])
            .filter { !currentIDs.contains($0.id) && selectedIDs.contains($0.id) }
            .map { $0.unavailable() }
        let inventory = limits + absent
        if inventories[provider] != inventory { inventories[provider] = inventory }
        // Quota display does not require identity; threshold history and alerts do.
        guard owners[provider] != nil else { return }
        let retainedIDs = currentIDs.union(selectedIDs)
        trackers = trackers.filter { $0.value.provider != provider || retainedIDs.contains($0.key) }
        let freshPolicy = policy?.isFreshEnoughForNotifications == true ? policy : nil
        var crossings: [(UsageLimit, Int)] = []
        for limit in limits {
            guard limit.canNotify, let used = limit.usedPercentage else { continue }
            let selected = selection.isSelected(limit.id, provider: provider)
            let enabled = isEnabled && settings.notificationsEnabled && selected
            var tracker = trackers[limit.id] ?? Tracker(provider: provider)
            let thresholds = settings.enabledAlertThresholds.filter { threshold in
                !(provider == .claude && limit.legacyKey != nil
                    && freshPolicy?.shouldSuppressLowUrgencyThresholds == true && threshold < 90)
            }
            let decision = UsageWindowAlertPolicy.evaluate(
                previousPercentage: tracker.previous, currentPercentage: used, resetAt: nil,
                thresholds: thresholds, alertedThresholds: tracker.alerted,
                isFirstCheck: tracker.previous == nil || !tracker.wasEnabled || !enabled)
            tracker.previous = used
            tracker.wasEnabled = enabled
            tracker.alerted = decision.alertedThresholds
            trackers[limit.id] = tracker
            if enabled, let threshold = decision.thresholdToAlert { crossings.append((limit, threshold)) }
        }
        guard !crossings.isEmpty else { return }
        let basis = settings.notificationValueBasis
        let title = "\(provider.providerKind.displayName) 사용량 알림"
        let body = crossings.map { limit, threshold in
            let amount = basis == .remaining ? 100 - threshold : threshold
            let sentence =
                basis == .remaining
                ? "\(limit.title) 한도가 \(amount)% 남았습니다."
                : "\(limit.title) 한도를 \(amount)% 썼습니다."
            if provider == .claude, limit.legacyKey != nil, let guidance = freshPolicy?.guidanceSuffix {
                return sentence + " " + guidance
            }
            return sentence
        }.joined(separator: "\n")
        deliverer.deliver(title: title, body: body)
    }

    private struct Tracker {
        let provider: PopoverService
        var previous: Double?
        var alerted: Set<Int> = []
        var wasEnabled = false
    }
}
