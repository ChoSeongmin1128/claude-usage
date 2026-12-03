import Darwin
import Foundation

nonisolated enum ClaudeCodeCLI {
    enum RefreshOutcome: Equatable, Sendable {
        case refreshed
        case notLoggedIn
        case executableNotFound
        case unavailable
    }

    enum BrowserLoginOutcome: Equatable, Sendable {
        case authenticated(AuthStatus)
        case executableNotFound
        case failed
        case cancelled
    }

    struct AuthStatus: Equatable, Sendable {
        let loggedIn: Bool
        let email: String?
        let authMethod: String?
        let configDirectory: String?

        init?(data: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let loggedIn = object["loggedIn"] as? Bool
            else { return nil }
            self.loggedIn = loggedIn
            email = object["email"] as? String
            authMethod = object["authMethod"] as? String
            configDirectory = object["configDirectory"] as? String
        }

        func isEmpty(in directory: String) -> Bool {
            configDirectory == directory && !loggedIn && authMethod == "none"
        }

        func isSubscriptionLogin(in directory: String) -> Bool {
            configDirectory == directory && loggedIn && authMethod == "claude.ai"
                && email?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    static let commandTimeout: TimeInterval = 30
    private static let browserLoginTimeout: TimeInterval = 300
    static let refreshInterval: TimeInterval = 600

    static func executable(home: URL = FileManager.default.realHomeDirectory) -> URL? {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode else { return nil }
        if home.standardizedFileURL == FileManager.default.realHomeDirectory.standardizedFileURL {
            return executableResolver.cachedSelection()?.executableURL
        }
        return ClaudeCodeExecutableSelection.known(home: home)?.executableURL
    }

    /// configDirectoryValue는 CLAUDE_CONFIG_DIR 원문이다. Claude Code는 이 문자열로 Keychain 이름을 정하므로
    /// 경로로 다시 만들지 않고 그대로 넘긴다(끝 '/'도 이름을 바꾼다).
    static func environment(
        configDirectoryValue: String?, home: URL = FileManager.default.realHomeDirectory,
        additionalSearchDirectories: [String] = []
    ) -> [String: String] {
        var seen: Set<String> = []
        let directories = (additionalSearchDirectories + ExternalCommand.searchDirectories(home: home))
            .filter { $0.hasPrefix("/") && seen.insert($0).inserted }
        var environment = [
            "HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(),
            "PATH": directories.joined(separator: ":"), "LANG": "en_US.UTF-8",
        ]
        if let configDirectoryValue { environment["CLAUDE_CONFIG_DIR"] = configDirectoryValue }
        return environment
    }

    static func authStatus(configDirectoryValue: String?) async -> AuthStatus? {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode,
            let selection = executableResolver.cachedSelection()
        else { return nil }
        return await authStatus(selection: selection, configDirectoryValue: configDirectoryValue)
    }

    static func installedVersion() async -> String? {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode,
            let selection = await executableResolver.resolve(),
            !Task.isCancelled
        else { return nil }
        guard let key = ClaudeCodeVersionCache.Key(selection.executableURL) else {
            return await readVersion(selection)
        }
        let version = await versionCache.version(for: key) { await readVersion(selection) }
        guard selection.isCurrent, ClaudeCodeVersionCache.Key(selection.executableURL) == key else { return nil }
        return version
    }

    private static func readVersion(_ selection: ClaudeCodeExecutableSelection) async -> String? {
        guard
            let result = await run(
                selection: selection, arguments: ["--version"], configDirectoryValue: nil, timeout: 3),
            result.succeeded
        else { return nil }
        let fields = String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard let version = fields.first else { return nil }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ Int($0) != nil && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        return String(version)
    }

    static func loginInBrowser(
        configDirectory: URL, willAuthenticate: @MainActor @Sendable () -> Bool
    ) async -> BrowserLoginOutcome {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode else { return .failed }
        let selection = await executableResolver.resolve()
        guard !Task.isCancelled else { return .cancelled }
        guard let selection else { return .executableNotFound }
        guard let directory = managedConfigValue(configDirectory), mkdir(directory, 0o700) == 0 else { return .failed }

        let before = await authStatus(selection: selection, configDirectoryValue: directory)
        guard !Task.isCancelled else { return .cancelled }
        guard before?.isEmpty(in: directory) == true, await willAuthenticate() else { return .failed }
        guard !Task.isCancelled else { return .cancelled }

        let result = await run(
            selection: selection, arguments: ["auth", "login"], configDirectoryValue: directory,
            timeout: browserLoginTimeout)
        guard !Task.isCancelled else { return .cancelled }
        guard result?.succeeded == true else { return .failed }

        let after = await authStatus(selection: selection, configDirectoryValue: directory)
        guard !Task.isCancelled else { return .cancelled }
        guard let after, after.isSubscriptionLogin(in: directory) else { return .failed }
        return .authenticated(after)
    }

    static func logoutManaged(
        configDirectory: URL, validateSlot: @MainActor @Sendable (AuthStatus) -> Bool
    ) async -> Bool {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode,
            let directory = managedConfigValue(configDirectory),
            (try? configDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
            let selection = await executableResolver.resolve(),
            !Task.isCancelled,
            let status = await authStatus(selection: selection, configDirectoryValue: directory),
            status.isEmpty(in: directory) || status.isSubscriptionLogin(in: directory),
            await validateSlot(status),
            !Task.isCancelled
        else { return false }
        if status.isEmpty(in: directory) { return true }
        return await run(selection: selection, arguments: ["auth", "logout"], configDirectoryValue: directory)?
            .succeeded == true
    }

    private static func managedConfigValue(_ directory: URL) -> String? {
        guard directory.isFileURL, UUID(uuidString: directory.lastPathComponent) != nil,
            directory.path == directory.standardizedFileURL.resolvingSymlinksInPath().path
        else { return nil }
        return directory.path
    }

    static func refreshLogin(configDirectoryValue: String?) async -> RefreshOutcome {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode else { return .unavailable }
        let managedDirectory = configDirectoryValue.flatMap { directory in
            ClaudeUsageAccountProvider.isManagedConfigDirectory(directory) ? directory : nil
        }
        if let managedDirectory,
            !ClaudeUsageAccountProvider.ownsManagedConfigDirectory(URL(fileURLWithPath: managedDirectory))
        {
            return .unavailable
        }
        let selection = await executableResolver.resolve()
        guard !Task.isCancelled else { return .unavailable }
        guard let selection else { return .executableNotFound }
        guard let status = await authStatus(selection: selection, configDirectoryValue: configDirectoryValue) else {
            return .unavailable
        }
        if let directory = managedDirectory {
            guard ClaudeUsageAccountProvider.ownsManagedConfigDirectory(URL(fileURLWithPath: directory)) else {
                return .unavailable
            }
            if status.isEmpty(in: directory) { return .notLoggedIn }
            guard status.isSubscriptionLogin(in: directory) else { return .unavailable }
        } else if !status.loggedIn {
            return .notLoggedIn
        }
        let throttleKey = configDirectoryValue.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? ""
        guard refreshThrottle.begin(throttleKey) else { return .unavailable }
        // 토큰을 회전해 저장하는 중에 끊으면 서버가 이미 소비한 refresh token만 남는다. 호출자가 취소해도 끝까지 기다린다.
        let output = await Task.detached(priority: .utility) {
            await run(selection: selection, arguments: refreshArguments, configDirectoryValue: configDirectoryValue)
        }.value
        return output?.succeeded == true ? .refreshed : .unavailable
    }

    static let refreshArguments = [
        "-p", "/usage", "--safe-mode", "--strict-mcp-config", "--no-session-persistence",
    ]

    private static let executableResolver: ClaudeCodeExecutableResolver = {
        let home = FileManager.default.realHomeDirectory
        return ClaudeCodeExecutableResolver(
            known: { ClaudeCodeExecutableSelection.known(home: home) },
            lookup: { await ClaudeCodeLoginShellLookup.lookup(home: home) })
    }()
    private static let refreshThrottle = RefreshThrottle(interval: refreshInterval)
    private static let versionCache = ClaudeCodeVersionCache()

    private static func authStatus(
        selection: ClaudeCodeExecutableSelection, configDirectoryValue: String?
    ) async -> AuthStatus? {
        guard
            let output = await run(
                selection: selection, arguments: ["auth", "status"],
                configDirectoryValue: configDirectoryValue)
        else { return nil }
        return AuthStatus(data: output.data)
    }

    private static func run(
        selection: ClaudeCodeExecutableSelection, arguments: [String], configDirectoryValue: String?,
        timeout: TimeInterval = commandTimeout
    ) async -> ExternalCommand.Output? {
        guard AppRuntimeEnvironment.mayRunInstalledClaudeCode, selection.isCurrent else { return nil }
        let work = AppStoragePaths.claudeCLIWorkDirectory()
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        return await ExternalCommand.run(
            selection.executableURL, arguments: arguments,
            environment: environment(
                configDirectoryValue: configDirectoryValue, additionalSearchDirectories: selection.searchDirectories),
            currentDirectory: work, timeout: timeout)
    }
}

private actor ClaudeCodeVersionCache {
    nonisolated struct Key: Equatable, Sendable {
        let url: URL
        let modified: Date
        let fileNumber: UInt64

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                let modified = attributes[.modificationDate] as? Date,
                let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            else { return nil }
            self.url = url
            self.modified = modified
            self.fileNumber = fileNumber
        }
    }

    private var cached: (key: Key, version: String)?
    private var flight: (key: Key, id: UUID, task: Task<String?, Never>)?

    func version(for key: Key, probe: @Sendable @escaping () async -> String?) async -> String? {
        if cached?.key == key { return cached?.version }
        if let flight, flight.key == key { return await flight.task.value }
        let id = UUID()
        let task = Task.detached(priority: .utility) { await probe() }
        flight = (key, id, task)
        let version = await task.value
        if flight?.id == id {
            flight = nil
            if let version { cached = (key, version) }
        }
        return version
    }
}

private nonisolated final class RefreshThrottle: @unchecked Sendable {
    private let interval: TimeInterval
    private let lock = NSLock()
    private var startedAt: [String: Date] = [:]

    init(interval: TimeInterval) {
        self.interval = interval
    }

    func begin(_ key: String, now: Date = Date()) -> Bool {
        lock.withLock {
            if let last = startedAt[key], now.timeIntervalSince(last) < interval { return false }
            startedAt[key] = now
            return true
        }
    }
}
