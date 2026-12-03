import Foundation

/// 계정 하나가 어디서 왔는지. 같은 계정이 여러 출처(기본 로그인, 다른 CLI 폴더, 앱의 웹 로그인)로 보이면
/// 한 줄로 합치고 배지를 함께 단다.
nonisolated struct UsageAccountSource: Hashable, Codable, Sendable {
    enum Role: String, CaseIterable, Comparable, Codable, Sendable {
        case defaultLogin, directory, web

        var badgeTitle: String {
            switch self {
            case .defaultLogin: return "기본 로그인"
            case .directory: return "CLI"
            case .web: return "웹"
            }
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }
    }

    let role: Role
    /// 웹 로그인 id 또는 폴더 경로
    let reference: String
    /// 추가로 선택한 웹 조직. nil은 해당 로그인의 대표 조직을 따른다.
    var organizationID: String? = nil
}

nonisolated struct UsageAccountIdentity: Hashable, Codable, Sendable {
    var accountID: String?
    var organizationID: String?
    var email: String?
    var organizationName: String?

    /// 계정과 조직이 모두 있어야 같은 계정으로 합친다. 확인하지 못하면 따로 보인다.
    var mergeKey: String? {
        guard let accountID, !accountID.isEmpty, let organizationID, !organizationID.isEmpty else { return nil }
        return "\(accountID)|\(organizationID)"
    }

    func isSameAccount(as other: Self) -> Bool {
        if let key = mergeKey, let otherKey = other.mergeKey { return key == otherKey }
        guard let email, let otherEmail = other.email else { return false }
        return email.caseInsensitiveCompare(otherEmail) == .orderedSame
    }

    /// 확인한 값으로 다르다고 말할 수 있을 때만 참이다. 한쪽을 확인하지 못했으면 다르다고 보지 않는다.
    func isKnownDifferent(from other: Self) -> Bool {
        if let key = mergeKey, let otherKey = other.mergeKey { return key != otherKey }
        guard let email, let otherEmail = other.email else { return false }
        return email.caseInsensitiveCompare(otherEmail) != .orderedSame
    }
}

nonisolated struct UsageAccountCandidate: Equatable, Sendable {
    let source: UsageAccountSource
    let identity: UsageAccountIdentity
}

nonisolated struct UsageAccount: Identifiable, Equatable, Sendable {
    /// 계정이 확인되면 계정 기준이라 기본 로그인을 전환해도 이름, 숨김, 조회 결과가 계정을 따라간다.
    /// 확인하지 못한 계정만 출처 기준이다.
    let id: String
    let service: PopoverService
    var identity: UsageAccountIdentity
    var sources: [UsageAccountSource]

    var roles: [UsageAccountSource.Role] { Array(Set(sources.map(\.role))).sorted() }
    var isDefaultLogin: Bool { sources.contains { $0.role == .defaultLogin } }

    /// 표시 이름은 같은 계정의 다른 출처에서 보강할 수 있다. 소유권은 출처와 계정/조직 id로 비교한다.
    func matches(_ candidate: UsageAccountCandidate) -> Bool {
        sources.contains(candidate.source)
            && id == Self.id(service: service, identity: candidate.identity, source: candidate.source)
    }

    func source(_ role: UsageAccountSource.Role) -> UsageAccountSource? {
        sources.first { $0.role == role }
    }

    static func id(service: PopoverService, identity: UsageAccountIdentity, source: UsageAccountSource) -> String {
        if let key = identity.mergeKey { return "\(service.rawValue):\(key)" }
        return "\(service.rawValue):\(source.role.rawValue):\(source.reference)"
    }

    static func merge(_ candidates: [UsageAccountCandidate], service: PopoverService) -> [UsageAccount] {
        var result: [UsageAccount] = []
        var indexByKey: [String: Int] = [:]
        for candidate in candidates {
            if let key = candidate.identity.mergeKey, let index = indexByKey[key] {
                result[index].sources.append(candidate.source)
                result[index].identity.email = result[index].identity.email ?? candidate.identity.email
                result[index].identity.organizationName =
                    result[index].identity.organizationName ?? candidate.identity.organizationName
                continue
            }
            if let key = candidate.identity.mergeKey { indexByKey[key] = result.count }
            result.append(
                UsageAccount(
                    id: id(service: service, identity: candidate.identity, source: candidate.source),
                    service: service, identity: candidate.identity, sources: [candidate.source]))
        }
        return result
    }
}

nonisolated struct UsageAccountTableLabel: Equatable {
    let loginGroupID: String
    let email: String?
    let scopeName: String

    static func labels(for rows: [UsageAccount], aliases: [String: String], verifiedEmailRows: Set<String>)
        -> [String: Self]
    {
        func emailKey(_ row: UsageAccount) -> String? { nonempty(row.identity.email)?.lowercased() }
        let claudeOwners = Dictionary(
            grouping: rows.filter {
                $0.service == .claude && nonempty($0.identity.accountID) != nil && emailKey($0) != nil
            }, by: { emailKey($0) ?? "" })
        func loginID(_ row: UsageAccount) -> String {
            if row.service == .claude, let user = nonempty(row.identity.accountID) { return "claude:user:" + user }
            guard let email = emailKey(row) else { return "source:" + row.id }
            if row.service == .codex,
                row.identity.accountID?.lowercased() == email && row.identity.mergeKey != nil
            {
                return "codex:email:" + email
            }
            guard verifiedEmailRows.contains(row.id) else { return "source:" + row.id }
            let knownOwners = Set((claudeOwners[email] ?? []).compactMap { nonempty($0.identity.accountID) })
            if row.service == .claude, let owner = knownOwners.first {
                return knownOwners.count == 1 ? "claude:user:" + owner : "source:" + row.id
            }
            return row.service.rawValue + ":email:" + email
        }

        var result: [String: Self] = [:]
        for (groupID, group) in Dictionary(grouping: rows, by: loginID) {
            // Prefer the label from the same row; a UUID-only profile may borrow its own login's email.
            let groupEmail = group.lazy.compactMap { nonempty($0.identity.email) }.first
            let names = Dictionary(
                uniqueKeysWithValues: group.map { row in
                    let defaultScope = row.service == .codex ? "워크스페이스" : "조직"
                    let fallback = row.identity.organizationID == nil ? defaultScope + " 미확인" : defaultScope
                    let organization = organizationDisplayName(for: row.identity, service: row.service)
                    return (row.id, nonempty(aliases[row.id]) ?? organization ?? fallback)
                })
            for row in group {
                let name = names[row.id]!
                var scope = name
                let peers = group.filter { $0.id != row.id && names[$0.id] == name }
                if let id = nonempty(row.identity.organizationID),
                    !peers.isEmpty
                        || (nonempty(aliases[row.id]) == nil && nonempty(row.identity.organizationName) == nil)
                {
                    let short = String(id.suffix(6))
                    let collision = peers.contains { $0.identity.organizationID?.suffix(6) == id.suffix(6) }
                    scope = "\(name) (\(collision ? id : short))"
                }
                result[row.id] = Self(
                    loginGroupID: groupID, email: nonempty(row.identity.email) ?? groupEmail, scopeName: scope)
            }
        }
        return result
    }

    static func organizationDisplayName(for identity: UsageAccountIdentity, service: PopoverService) -> String? {
        organizationDisplayName(identity.organizationName, email: identity.email, service: service)
    }

    static func organizationDisplayName(_ name: String?, email: String?, service: PopoverService) -> String? {
        let organization = nonempty(name)
        if service == .claude, let email = nonempty(email),
            ["'s Organization", "’s Organization"].contains(where: {
                organization?.caseInsensitiveCompare(email + $0) == .orderedSame
            })
        {
            return "개인 조직"
        }
        return organization
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// 사용자가 정한 계정 표시 방식. 계정 자체(로그인)는 각 제품이 가진다.
/// 키가 빠진 이전 저장값도 읽히도록 항목마다 기본값으로 읽는다.
nonisolated struct UsageAccountPreferences: Codable, Equatable, Sendable {
    enum PopoverMode: String, Codable, CaseIterable, Sendable {
        case pick, featuredList, summaryRows

        var title: String {
            switch self {
            case .pick: return "골라 보기"
            case .featuredList: return "대표 카드와 목록"
            case .summaryRows: return "요약과 목록"
            }
        }
    }

    /// 서비스마다 따로 정하는 값
    struct ServiceSettings: Codable, Equatable, Sendable {
        var isMultiAccountEnabled = false
        var popoverMode: PopoverMode = .pick
        /// 골라 보기에서 고른 계정
        var selected: [String] = []
        var pinnedTop: String?
        var displayOrder: [String] = []
        /// 선택한 Codex 계정의 사용자/워크스페이스 ID. nil이면 기본 로그인을 따른다.
        var menuBarAccountID: String?
        /// 사용자가 추가한 CLI 폴더
        var directories: [String] = []
        /// 앱이 전환한 기본 로그인. 나중에 다른 프로그램이 되돌리면 알린다.
        var expectedDefault: UsageAccountIdentity?
        /// 메뉴바 계정을 사용자가 정했는지. 정하기 전에는 서비스가 정한 기본 계정을 메뉴바에 둔다.
        var isMenuBarAccountChosen = false

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Self()
            isMultiAccountEnabled = container.value(.isMultiAccountEnabled, default: defaults.isMultiAccountEnabled)
            popoverMode = container.value(.popoverMode, default: defaults.popoverMode)
            selected = container.value(.selected, default: defaults.selected)
            menuBarAccountID = container.value(.menuBarAccountID, default: defaults.menuBarAccountID)
            pinnedTop = container.value(.pinnedTop, default: defaults.pinnedTop)
            displayOrder = container.value(.displayOrder, default: defaults.displayOrder)
            directories = container.value(.directories, default: defaults.directories)
            expectedDefault = container.value(.expectedDefault, default: defaults.expectedDefault)
            isMenuBarAccountChosen = container.value(.isMenuBarAccountChosen, default: defaults.isMenuBarAccountChosen)
        }
    }

    private var services: [String: ServiceSettings] = [:]
    var aliases: [String: String] = [:]
    var hidden: Set<String> = []
    var archived: Set<String> = []
    /// 처음 본 순서
    var order: [String] = []
    /// 웹 로그인의 계정 uuid와 조직. 같은 계정을 실행 사이에도 한 줄로 합치려고 남긴다.
    var knownIdentities: [String: UsageAccountIdentity] = [:]

    /// 웹 인증은 복제하지 않고 로그인 reference별로 함께 볼 조직의 검증된 identity만 보존한다.
    var trackedClaudeOrganizations: [String: [String: UsageAccountIdentity]] = [:]

    var managedClaudeLogins: [String: UsageAccountIdentity] = [:]
    var retiringManagedClaudeLogins: [String: UsageAccountIdentity] = [:]

    static let key = AppIdentifiers.defaultsKey("usageAccounts")
    private var persistence = PreferencePersistenceContext()

    init() { persistence.baseline = knownJSON }

    init(from decoder: Decoder) throws {
        persistence = try PreferencePersistenceContext(from: decoder)
        persistence.checkVersion(required: false)
        services = persistence.dictionary(ServiceSettings.self, at: "services")
            .filter { PopoverService(rawValue: $0.key) != nil }
        aliases = persistence.dictionary(String.self, at: "aliases")
        hidden = persistence.read(Set<String>.self, at: ["hidden"], fallback: [])
        archived = persistence.read(Set<String>.self, at: ["archived"], fallback: [])
        order = persistence.read([String].self, at: ["order"], fallback: [])
        knownIdentities = persistence.dictionary(UsageAccountIdentity.self, at: "knownIdentities")
        trackedClaudeOrganizations = persistence.dictionary(
            [String: UsageAccountIdentity].self, at: "trackedClaudeOrganizations")
        managedClaudeLogins = persistence.dictionary(UsageAccountIdentity.self, at: "managedClaudeLogins")
        retiringManagedClaudeLogins = persistence.dictionary(
            UsageAccountIdentity.self, at: "retiringManagedClaudeLogins")
        for id in services.keys {
            let base = ["services", id]
            _ = persistence.read(Bool.self, at: base + ["isMultiAccountEnabled"], fallback: false)
            _ = persistence.read(PopoverMode.self, at: base + ["popoverMode"], fallback: .pick)
            _ = persistence.read([String].self, at: base + ["selected"], fallback: [])
            _ = persistence.read(String?.self, at: base + ["menuBarAccountID"], fallback: nil)
            _ = persistence.read(String?.self, at: base + ["pinnedTop"], fallback: nil)
            _ = persistence.read([String].self, at: base + ["displayOrder"], fallback: [])
            _ = persistence.read([String].self, at: base + ["directories"], fallback: [])
            _ = persistence.read(UsageAccountIdentity?.self, at: base + ["expectedDefault"], fallback: nil)
            _ = persistence.read(Bool.self, at: base + ["isMenuBarAccountChosen"], fallback: false)
        }
        persistence.baseline = knownJSON
    }

    func encode(to encoder: Encoder) throws {
        guard persistence.writable || !persistence.raw.isEmpty else {
            throw EncodingError.invalidValue(
                self,
                .init(
                    codingPath: encoder.codingPath,
                    debugDescription: "Unreadable preference storage cannot be encoded as defaults"))
        }
        try PreferenceJSONValue.encode(
            persistence.writable ? persistence.merged(knownJSON) : persistence.raw,
            to: encoder)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.services == rhs.services && lhs.aliases == rhs.aliases && lhs.hidden == rhs.hidden
            && lhs.archived == rhs.archived && lhs.order == rhs.order && lhs.knownIdentities == rhs.knownIdentities
            && lhs.trackedClaudeOrganizations == rhs.trackedClaudeOrganizations
            && lhs.managedClaudeLogins == rhs.managedClaudeLogins
            && lhs.retiringManagedClaudeLogins == rhs.retiringManagedClaudeLogins
    }

    private static func identityJSON(_ identity: UsageAccountIdentity) -> [String: Any] {
        let fields = [
            "accountID": identity.accountID, "organizationID": identity.organizationID,
            "email": identity.email, "organizationName": identity.organizationName,
        ]
        return fields.compactMapValues { $0 }
    }

    private var knownJSON: [String: Any] {
        var entries: [String: Any] = [:]
        for (id, service) in services {
            var value: [String: Any] = [
                "isMultiAccountEnabled": service.isMultiAccountEnabled, "popoverMode": service.popoverMode.rawValue,
                "selected": service.selected, "directories": service.directories,
                "isMenuBarAccountChosen": service.isMenuBarAccountChosen,
            ]
            if let accountID = service.menuBarAccountID { value["menuBarAccountID"] = accountID }
            if let pin = service.pinnedTop { value["pinnedTop"] = pin }
            if !service.displayOrder.isEmpty { value["displayOrder"] = service.displayOrder }
            if let expected = service.expectedDefault { value["expectedDefault"] = Self.identityJSON(expected) }
            entries[id] = value
        }
        return [
            "services": entries, "aliases": aliases, "hidden": hidden.sorted(), "archived": archived.sorted(),
            "order": order, "knownIdentities": knownIdentities.mapValues(Self.identityJSON),
            "trackedClaudeOrganizations": trackedClaudeOrganizations.mapValues { $0.mapValues(Self.identityJSON) },
            "managedClaudeLogins": managedClaudeLogins.mapValues(Self.identityJSON),
            "retiringManagedClaudeLogins": retiringManagedClaudeLogins.mapValues(Self.identityJSON)
        ]
    }

    subscript(service: PopoverService) -> ServiceSettings {
        get { services[service.rawValue] ?? ServiceSettings() }
        set { services[service.rawValue] = newValue }
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let object = defaults.object(forKey: key) else { return Self() }
        guard let data = object as? Data, var value = try? JSONDecoder().decode(Self.self, from: data) else {
            var fallback = Self()
            fallback.persistence.object = object
            fallback.persistence.writable = false
            return fallback
        }
        value.persistence.object = object
        if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { value.persistence.raw = raw }
        return value
    }

    @discardableResult
    mutating func save(to defaults: UserDefaults = .standard) -> PreferenceSaveResult {
        commit(to: defaults, intent: .user)
    }

    @discardableResult
    mutating func commit(to defaults: UserDefaults, intent: PreferenceChangeIntent) -> PreferenceSaveResult {
        let known = knownJSON
        return persistence.save(known, to: defaults, key: Self.key)
    }

    mutating func inheritPersistence(from value: Self) {
        let readable = persistence.writable
        let unreadable = persistence.unreadable
        persistence = value.persistence
        persistence.writable = persistence.writable && readable
        persistence.unreadable.formUnion(unreadable)
    }

    func restoreStorage(to defaults: UserDefaults) {
        PreferencePersistenceContext.restore(persistence.object, to: defaults, key: Self.key)
    }

    /// 고정한 계정을 먼저, 나머지는 처음 본 순서
    func ordered(_ accounts: [UsageAccount], service: PopoverService) -> [UsageAccount] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let pinned = self[service].pinnedTop
        return accounts.sorted { lhs, rhs in
            if (lhs.id == pinned) != (rhs.id == pinned) { return lhs.id == pinned }
            return (rank[lhs.id] ?? Int.max) < (rank[rhs.id] ?? Int.max)
        }
    }

    func displayOrdered(_ accounts: [UsageAccount], service: PopoverService) -> [UsageAccount] {
        let fallback = ordered(accounts, service: service)
        let order = self[service].displayOrder
        guard !order.isEmpty else { return fallback }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return fallback.sorted { (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
    }

    mutating func remember(_ accounts: [UsageAccount]) {
        guard persistence.canChange(["order"]) else { return }
        var known = Set(order)
        for account in accounts where known.insert(account.id).inserted { order.append(account.id) }
    }

    /// 골라 보기는 처음에 메뉴바 계정과 다음 계정 하나를 보여주고, 고른 조합을 기억한다.
    func selection(for service: PopoverService, visible: [UsageAccount]) -> [String] {
        let ids = Set(visible.map(\.id))
        let stored = self[service].selected.filter(ids.contains)
        return stored.isEmpty ? Array(visible.prefix(2).map(\.id)) : stored
    }

    func displayName(for account: UsageAccount, among accounts: [UsageAccount]) -> String {
        if let alias = aliases[account.id], !alias.isEmpty { return alias }
        let email = account.identity.email ?? "이름 없는 계정"
        let siblings = accounts.filter {
            $0.id != account.id && $0.identity.email?.lowercased() == account.identity.email?.lowercased()
        }
        guard !siblings.isEmpty else { return email }
        let name = account.identity.organizationName
        if let name, !name.isEmpty, !siblings.contains(where: { $0.identity.organizationName == name }) {
            return "\(email) (\(name))"
        }
        if let id = account.identity.organizationID, !id.isEmpty {
            let suffix = id.suffix(6)
            let collision = siblings.contains { $0.identity.organizationID?.suffix(6) == suffix }
            let label = [name, collision ? id : String(suffix)].compactMap { $0 }.filter { !$0.isEmpty }
            return "\(email) (\(label.joined(separator: ", ")))"
        }
        return email
    }
}

nonisolated private extension KeyedDecodingContainer {
    /// 키가 없거나 모양이 다르면 기본값으로 읽는다. 한 항목 때문에 설정 전체가 초기화되지 않게 한다.
    func value<T: Decodable>(_ key: Key, default fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

/// 한도 두 가지(5시간, 주간)만 서비스와 관계없이 같은 모양으로 담는다.
nonisolated struct UsageAccountUsage: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let usedPercent: Double
        let resetsAt: Date?
        var lengthSeconds: Int?
    }

    var fiveHour: Window?
    var weekly: Window?
    var planLabel: String?

    var lowestRemainingPercent: Double? {
        [fiveHour, weekly].compactMap { $0.map { 100 - $0.usedPercent } }.min()
    }
}

/// 계정마다 마지막 조회 결과.
nonisolated struct UsageAccountState: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case checking, current, stale, failed, loginExpired, manualRefreshRequired, needsPermission, executableNotFound
        case archived
    }

    enum Issue: Equatable, Sendable {
        case loginExpired, manualRefreshRequired, needsPermission, executableNotFound
    }

    var usage: UsageAccountUsage?
    /// 마지막으로 성공한 시각
    var fetchedAt: Date?
    /// 마지막으로 조회를 시작한 시각
    var attemptedAt: Date?
    var consecutiveFailures = 0
    var issue: Issue?

    func isExpired(at now: Date, maxAge: TimeInterval) -> Bool {
        guard let fetchedAt, fetchedAt <= now else { return true }
        return expirationDate(maxAge: maxAge).map { $0 <= now } ?? true
    }

    func expirationDate(maxAge: TimeInterval) -> Date? {
        guard let fetchedAt else { return nil }
        return [fetchedAt.addingTimeInterval(maxAge), usage?.fiveHour?.resetsAt, usage?.weekly?.resetsAt]
            .compactMap { $0 }.min()
    }

    func status(isArchived: Bool) -> Status {
        if isArchived { return .archived }
        switch issue {
        case .loginExpired: return .loginExpired
        case .manualRefreshRequired: return .manualRefreshRequired
        case .needsPermission: return .needsPermission
        case .executableNotFound: return .executableNotFound
        case nil: break
        }
        guard usage != nil else { return consecutiveFailures > 0 ? .failed : .checking }
        return StaleDataPolicy.showsPreviousValue(afterConsecutiveFailures: consecutiveFailures) ? .stale : .current
    }
}
