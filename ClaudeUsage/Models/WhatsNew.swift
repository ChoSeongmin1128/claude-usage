import Foundation

nonisolated struct WhatsNewPage: Identifiable, Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case openSettings(SettingsProviderPanel, section: SettingsSection? = nil)
        case toggleResetCreditsInMenuBar
    }

    let version: String
    let symbol: String
    let title: String
    var body: String
    var action: Action?
    var actionTitle: String?

    var id: String { "\(version)/\(title)" }
}

/// 새 기능이 있는 버전만 페이지를 둔다. 버그 수정만 있는 버전은 여기에 넣지 않는다.
nonisolated enum WhatsNewCatalog {
    static let maximumPages = 5
    private static let timeFormatTitle = "시간 표시"

    static let pages: [WhatsNewPage] = [
        WhatsNewPage(
            version: "2.8.0", symbol: "sidebar.left", title: "서비스별 설정",
            body: "서비스를 고르면 계정, 한도, 메뉴바와 팝오버를 한 페이지에서 설정합니다.",
            action: .openSettings(.claude), actionTitle: "Claude 설정 열기"),
        WhatsNewPage(
            version: "2.8.0", symbol: "clock", title: timeFormatTitle,
            body: "초기화 시각은 24시간제나 12시간제로, 남은 시간은 2h 34m처럼 표시합니다. 선택 메뉴에서 예시를 볼 수 있습니다.",
            action: .openSettings(.display), actionTitle: "표시 설정 열기"),
        WhatsNewPage(
            version: "2.8.0", symbol: "arrow.triangle.2.circlepath", title: "상황에 맞춘 자동 확인",
            body: "팝오버를 막 열었거나 Claude Code, Codex를 쓰는 중이거나 한도가 10% 이하로 남으면 2분마다, 오래 쓰지 않으면 최대 30분 간격으로 확인합니다."),
        WhatsNewPage(
            version: "2.8.0", symbol: "arrow.counterclockwise.circle", title: "메뉴바에 초기화권 표시",
            body:
                "초기화권 개수를 수치 옆에 ↺1처럼 표시합니다. 처음 조회한 개수를 기준으로 이후 추가된 초기화권은 파란색입니다. 초기화권 행을 보고 닫으면 신규 표시가 꺼집니다. 만료 시각을 아는 초기화권이 48시간 이내에 만료되면 빨간색이 우선합니다.",
            action: .toggleResetCreditsInMenuBar, actionTitle: "메뉴바에 표시"),
        WhatsNewPage(
            version: "2.8.0", symbol: "person.2", title: "여러 계정",
            body:
                "서비스별로 여러 계정의 사용량을 함께 볼 수 있습니다. Chrome 말고 Brave, Edge, Safari, Claude 앱의 로그인도 가져오고, 다른 폴더에 로그인해 둔 Claude Code나 Codex를 기본 로그인으로 바꿀 수 있습니다.",
            action: .openSettings(.claude), actionTitle: "계정 설정 열기"),
        WhatsNewPage(
            version: "2.8.2", symbol: "chart.bar", title: "메뉴바에 표시할 모델 선택",
            body: "Fable과 Codex 모델별 한도를 메뉴바에 표시할 수 있습니다. 서비스 설정의 메뉴바 표시에서 한도를 추가하고 게이지, 숫자와 초기화 시간을 고릅니다.",
            action: .openSettings(.claude), actionTitle: "Claude 설정 열기"),
        WhatsNewPage(
            version: "2.9.0", symbol: "chart.bar", title: "메뉴바 게이지를 여러 개",
            body:
                "5시간, 주간, Fable 같은 한도를 게이지로 함께 볼 수 있습니다. 서비스 설정의 ‘메뉴바 표시’에서 한도를 추가하고 드래그해 순서를 바꾸세요. 게이지 이름은 ‘게이지 이름 표시’를 켜면 나옵니다.",
            action: .openSettings(.claude, section: .menuBar), actionTitle: "Claude 메뉴바 설정 열기"),
        WhatsNewPage(
            version: "2.9.3", symbol: "slider.horizontal.3", title: "메뉴바 한도 편집",
            body:
                "한도를 추가하고 각 항목의 게이지, 숫자와 초기화 시간을 고릅니다. 목록이나 미리보기에서 드래그해 순서를 바꿀 수 있습니다. 동심원은 바깥쪽과 안쪽을 표시합니다. 기존 설정과 이름 숨김은 유지됩니다.",
            action: .openSettings(.claude, section: .menuBar), actionTitle: "Claude 메뉴바 설정 열기"),
        WhatsNewPage(
            version: "2.10.0", symbol: "square.grid.2x2", title: "나만의 메뉴바 프리셋",
            body: "한도와 표시 방식을 프리셋으로 저장하고 필요할 때 적용하세요. 세부 값을 바꿔도 저장한 프리셋은 유지됩니다. 기본 제공은 잠금 표시로, 내 프리셋은 편집 버튼으로 구분합니다.",
            action: .openSettings(.claude, section: .menuBar), actionTitle: "프리셋 살펴보기"),
        WhatsNewPage(
            version: "2.10.0", symbol: "menubar.rectangle", title: "마우스를 올려 사용량 확인",
            body:
                "메뉴바에 마우스를 올리면 선택한 사용량과 서비스 장애를 함께 볼 수 있습니다. 일반, 간소화와 호버의 표시 항목을 각각 고르고 순서를 바꾸세요. 긴 호버 내용은 마우스를 패널로 옮겨 스크롤해서 읽을 수 있습니다.",
            action: .openSettings(.claude, section: .popover), actionTitle: "표시 항목 설정 열기"),
        WhatsNewPage(
            version: "2.10.2", symbol: "timer", title: "호버 표시 지연 조절",
            body: "메뉴바에 마우스를 올렸을 때 사용량과 서비스 상태 패널이 기본 0.1초로 더 빨리 나타납니다. 표시 설정의 메뉴바 호버에서 0.1초부터 1초까지 조절할 수 있습니다.",
            action: .openSettings(.display), actionTitle: "표시 설정 열기"),
        WhatsNewPage(
            version: "2.10.7", symbol: "globe", title: "Aside 로그인 가져오기",
            body: "Aside 브라우저에 로그인한 Claude 계정을 가져올 수 있습니다. Aside가 기본 브라우저이면 Aside를 먼저 확인합니다.",
            action: .openSettings(.claude, section: .connection), actionTitle: "Claude 연결 열기"),
        WhatsNewPage(
            version: "2.10.8", symbol: "ruler", title: "경과 시간 눈금",
            body:
                "팝오버의 사용량 막대에 한도 기간 중 지난 시간의 위치를 눈금으로 표시합니다. 사용한 양 기준에서는 채움이 눈금을 넘으면, 남은 양 기준에서는 채움이 눈금에 못 미치면 시간보다 빨리 쓰고 있다는 뜻입니다. 표시 설정의 팝오버에서 끌 수 있습니다.",
            action: .openSettings(.display), actionTitle: "표시 설정 열기"),
        WhatsNewPage(
            version: "2.10.11", symbol: "exclamationmark.circle", title: "메뉴바에서 한도 소진 확인",
            body: "선택한 한도에 여유가 있어도 함께 적용되는 한도가 소진되면 게이지에 !가 표시됩니다. 마우스를 올려 막힌 한도와 초기화 시각을 확인할 수 있습니다."),
        WhatsNewPage(
            version: "2.10.11", symbol: "arrow.counterclockwise.circle", title: "종류별 초기화권",
            body: "Claude와 Codex 초기화권을 종류별로 나누어 개수와 다음 만료일을 보여줍니다. 행에 마우스를 올리면 복구 범위를 확인할 수 있습니다."),
        WhatsNewPage(
            version: "2.11.0", symbol: "person.2", title: "조직별 사용량과 계정 설정",
            body:
                "팝오버에서 각 Claude 조직과 Codex 워크스페이스의 한도와 초기화권을 확인할 수 있습니다. 계정 이름을 누르면 메뉴바에 표시할 계정이 바뀝니다. 표시 순서는 설정의 계정 화면에서 정할 수 있습니다.",
            action: .openSettings(.claude, section: .connection), actionTitle: "Claude 계정 설정 열기"),
        WhatsNewPage(
            version: "2.12.0", symbol: "person.crop.circle.badge.plus", title: "브라우저에서 Claude 계정 추가",
            body: "이메일과 조직을 확인한 뒤 회사와 개인 계정을 연결할 수 있습니다. 설정에서 표시 이름과 순서를 정하고, 팝오버에서 메뉴바에 표시할 조직을 선택할 수 있습니다.",
            action: .openSettings(.claude, section: .connection), actionTitle: "Claude 계정 설정 열기"),
    ]

    static func notesText(_ note: UpdateNotesQueue.Note) -> (version: String, title: String, text: String) {
        switch note {
        case .timeFormatUnified:
            return ("2.8.0", timeFormatTitle, "서비스마다 달랐던 시간 형식은 Claude 설정 값으로 맞췄습니다.")
        }
    }

    /// 마지막으로 본 버전 이후 페이지를 오래된 버전부터 이어 붙인다.
    static func pagesToShow(
        after lastSeen: String, upTo current: String, notes: [UpdateNotesQueue.Note] = [],
        catalog: [WhatsNewPage] = pages
    ) -> [WhatsNewPage] {
        var result = catalog.filter {
            VersionOrder.isNewer($0.version, than: lastSeen) && !VersionOrder.isNewer($0.version, than: current)
        }
        .enumerated()
        .sorted { lhs, rhs in
            lhs.element.version == rhs.element.version
                ? lhs.offset < rhs.offset : VersionOrder.isNewer(rhs.element.version, than: lhs.element.version)
        }
        .map(\.element)
        for note in notes {
            let line = notesText(note)
            if let index = result.firstIndex(where: { $0.version == line.version && $0.title == line.title }) {
                result[index].body += " " + line.text
            }
        }
        guard result.count > maximumPages else { return result }
        let kept = Array(result.prefix(maximumPages - 1))
        let rest = result.dropFirst(maximumPages - 1)
        let others = WhatsNewPage(
            version: rest.last?.version ?? current, symbol: "list.bullet", title: "그 밖의 변경",
            body: rest.map { "\($0.title) (\($0.version))" }.joined(separator: "\n"))
        return kept + [others]
    }

    /// 설정의 업데이트에서 다시 볼 때는 페이지가 있는 가장 최근 버전을 보여준다.
    static func latestPages(upTo current: String, catalog: [WhatsNewPage] = pages) -> [WhatsNewPage] {
        let versions = catalog.map(\.version).filter { !VersionOrder.isNewer($0, than: current) }
        guard let latest = versions.max(by: { VersionOrder.isNewer($1, than: $0) }) else { return [] }
        return catalog.filter { $0.version == latest }
    }
}

nonisolated enum WhatsNewState {
    static let lastSeenKey = AppIdentifiers.defaultsKey("whatsNewLastSeenVersion")

    /// 새로 설치하면 처음 설정이 대신하므로 현재 버전을 본 것으로 기록한다.
    static func prepare(defaults: UserDefaults, isExistingInstall: Bool, currentVersion: String) {
        guard defaults.string(forKey: lastSeenKey) == nil else { return }
        defaults.set(isExistingInstall ? "0" : currentVersion, forKey: lastSeenKey)
    }

    static func lastSeen(defaults: UserDefaults) -> String {
        defaults.string(forKey: lastSeenKey) ?? "0"
    }

    static func markSeen(_ version: String, defaults: UserDefaults) {
        defaults.set(version, forKey: lastSeenKey)
        UpdateNotesQueue.clear(defaults: defaults)
    }
}

nonisolated enum VersionOrder {
    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        let left = components(lhs)
        let right = components(rhs)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r }
        }
        return false
    }

    private static func components(_ version: String) -> [Int] {
        version.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? []
    }
}
