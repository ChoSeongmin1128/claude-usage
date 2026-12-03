import Foundation
import XCTest

@testable import ClaudeUsage

final class ClaudeCodeBrowserLoginTests: XCTestCase {
    private let directory = "/app/managed/AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"

    func testBrowserLoginRequiresAnEmptyAndExplicitlyScopedSlot() throws {
        let empty = try status(loggedIn: false, method: "none", directory: directory)
        XCTAssertTrue(empty.isEmpty(in: directory))
        XCTAssertFalse(empty.isEmpty(in: directory + "/"))
        XCTAssertFalse(try status(loggedIn: false, method: "none", directory: nil).isEmpty(in: directory))
        XCTAssertFalse(try status(loggedIn: true, method: "claude.ai", directory: directory).isEmpty(in: directory))
    }

    func testBrowserLoginRequiresSubscriptionEmailInTheSameSlot() throws {
        let loggedIn = try status(loggedIn: true, method: "claude.ai", directory: directory, email: "user@example.com")
        XCTAssertTrue(loggedIn.isSubscriptionLogin(in: directory))
        XCTAssertFalse(loggedIn.isSubscriptionLogin(in: "/home/user/.claude"))
        for method in ["api_key", "oauth_token", "third_party"] {
            let other = try status(loggedIn: true, method: method, directory: directory, email: "user@example.com")
            XCTAssertFalse(other.isSubscriptionLogin(in: directory))
        }
        for email in [nil, " \n"] {
            let anonymous = try status(loggedIn: true, method: "claude.ai", directory: directory, email: email)
            XCTAssertFalse(anonymous.isSubscriptionLogin(in: directory))
        }
    }

    func testManagedLoginKeepsOrganizationsOnTheSameEmailSeparateWhenReloaded() throws {
        let name = "managed-claude-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let root = AppStoragePaths.claudeAccountsDirectory()
        let personal = root.appendingPathComponent(UUID().uuidString).path
        let company = root.appendingPathComponent(UUID().uuidString).path
        let old = root.appendingPathComponent(UUID().uuidString).path
        let identity = UsageAccountIdentity(accountID: "same-user", organizationID: "personal", email: "a@example.com")
        var team = identity
        team.organizationID = "team"
        var prefs = UsageAccountPreferences()
        prefs.managedClaudeLogins = [personal: identity, company: team]
        prefs.retiringManagedClaudeLogins = [old: team]
        prefs[.claude].menuBarAccountID = UsageAccount.id(
            service: .claude, identity: team, source: .init(role: .directory, reference: company))
        XCTAssertTrue(prefs.save(to: defaults).accepted)
        let loaded = UsageAccountPreferences.load(from: defaults)
        XCTAssertEqual(loaded.managedClaudeLogins, prefs.managedClaudeLogins)
        XCTAssertEqual(loaded.retiringManagedClaudeLogins, [old: team])
        XCTAssertEqual(loaded[.claude].menuBarAccountID, prefs[.claude].menuBarAccountID)
        XCTAssertTrue(ClaudeUsageAccountProvider.isManagedConfigDirectory(company))
        XCTAssertFalse(ClaudeUsageAccountProvider.isManagedConfigDirectory(root.path))
        XCTAssertFalse(ClaudeUsageAccountProvider.isManagedConfigDirectory(company + "/nested"))
        XCTAssertNotEqual(identity.mergeKey, team.mergeKey)
    }

    private func status(loggedIn: Bool, method: String, directory: String?, email: String? = nil) throws
        -> ClaudeCodeCLI.AuthStatus
    {
        var fields: [String: Any] = ["loggedIn": loggedIn, "authMethod": method]
        fields["configDirectory"] = directory
        fields["email"] = email
        return try XCTUnwrap(ClaudeCodeCLI.AuthStatus(data: JSONSerialization.data(withJSONObject: fields)))
    }
}
