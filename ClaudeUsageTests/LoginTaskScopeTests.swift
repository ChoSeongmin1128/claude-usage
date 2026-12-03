import AppKit
import WebKit
import XCTest
@testable import ClaudeUsage

@MainActor
final class LoginTaskScopeTests: XCTestCase {
    func testLocalOAuthPopupStaysAboveLoginAndCanReopenAfterNativeAndWebClose() async throws {
        // Exercise native window ordering without covering the user's desktop.
        let concealPopup = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: nil, queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard window.contentView is WKWebView else { return }
                window.alphaValue = 0
                window.ignoresMouseEvents = true
            }
        }
        defer { NotificationCenter.default.removeObserver(concealPopup) }
        let login = LoginWindowCoordinator(activateApplication: {})
        login.present(
            rootView: LoginWindowView(
                onSessionKeyFound: { _, _, _, _, _ in XCTFail("Local fixture has no credentials") },
                onActivateCLI: {
                    XCTFail("Local fixture must not run a CLI"); return .init(title: "", methodLabel: "")
                },
                onLoadCLIPreview: { nil }, onOpenAdvancedSettings: {}, onCancel: {}))
        defer { login.close() }
        let parent = try XCTUnwrap(login.window)
        parent.alphaValue = 0
        parent.ignoresMouseEvents = true
        XCTAssertEqual(parent.level, .normal)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let opener = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 140), configuration: config)
        let callbacks = LoginWebView(
            onSessionKeyFound: { _ in XCTFail("Local fixture has no credentials") },
            onLoadingChanged: { _ in }, onError: { _ in }, onStatusChanged: { _ in }, clearTrigger: 0)
        let coordinator = callbacks.makeCoordinator()
        opener.navigationDelegate = coordinator
        opener.uiDelegate = coordinator
        parent.contentViewController = nil
        parent.contentView = opener
        defer { LoginWebView.dismantleNSView(opener, coordinator: coordinator) }
        opener.loadHTMLString("<html><head><title>OAuth fixture</title></head><body></body></html>", baseURL: nil)
        try await waitForPopupCondition("load the local page") { opener.title == "OAuth fixture" && !opener.isLoading }

        func openPopup() async throws -> NSWindow {
            let opened = try await opener.evaluateJavaScript(
                "window.fixturePopup = window.open('about:blank', '_blank'); window.fixturePopup !== null")
            XCTAssertEqual(opened as? Bool, true)
            try await waitForPopupCondition("attach the OAuth child window") {
                parent.childWindows?.contains { $0.contentView is WKWebView && $0.isVisible } == true
            }
            let window = try XCTUnwrap(parent.childWindows?.first { $0.contentView is WKWebView })
            let webView = try XCTUnwrap(window.contentView as? WKWebView)
            XCTAssertTrue(window.parent === parent)
            XCTAssertTrue(webView.configuration.websiteDataStore === config.websiteDataStore)
            return window
        }
        func assertClosed(_ window: NSWindow) async throws {
            try await waitForPopupCondition("detach and close the OAuth window") {
                window.parent == nil && !window.isVisible
            }
            let webView = try XCTUnwrap(window.contentView as? WKWebView)
            XCTAssertNil(webView.navigationDelegate)
            XCTAssertNil(webView.uiDelegate)
        }

        let first = try await openPopup()
        parent.makeKeyAndOrderFront(nil)
        XCTAssertTrue(login.focusIfVisible())
        try await waitForPopupCondition("order the OAuth window above the login window") {
            let ordered = NSApp.orderedWindows
            guard let childIndex = ordered.firstIndex(of: first), let parentIndex = ordered.firstIndex(of: parent)
            else { return false }
            return childIndex < parentIndex
        }
        first.performClose(nil)
        try await assertClosed(first)

        let second = try await openPopup()
        XCTAssertFalse(first === second)
        _ = try await opener.evaluateJavaScript("window.fixturePopup.close(); true")
        try await assertClosed(second)
        let third = try await openPopup()
        XCTAssertFalse(second === third)
        LoginWebView.dismantleNSView(opener, coordinator: coordinator)
        try await assertClosed(third)
        login.close()
        XCTAssertNil(login.window)
    }

    private func waitForPopupCondition(_ description: String, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !check() {
            guard ContinuousClock.now < deadline else {
                throw NSError(
                    domain: "LocalOAuthPopupFixture", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting to " + description])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testClosingLoginDiscardsACompletionThatIgnoresCancellation() async {
        let scope = LoginTaskScope()
        let started = expectation(description: "started")
        let finished = expectation(description: "operation finished")
        var continuation: CheckedContinuation<Void, Never>?
        var applied = false
        scope.run {
            await withCheckedContinuation {
                continuation = $0; started.fulfill()
            }
            finished.fulfill()
            return "old login"
        } apply: { _ in
            applied = true
        }
        await fulfillment(of: [started], timeout: 1)
        scope.cancel()
        continuation?.resume()
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertFalse(applied)
    }

    func testChangingLoginMethodCannotBeOverwrittenByThePreviousMethod() async {
        let scope = LoginTaskScope()
        let started = expectation(description: "first started")
        let oldFinished = expectation(description: "first operation finished")
        let newApplied = expectation(description: "second applied")
        var continuation: CheckedContinuation<Void, Never>?
        var results: [String] = []
        scope.run {
            await withCheckedContinuation {
                continuation = $0; started.fulfill()
            }
            oldFinished.fulfill()
            return "Chrome"
        } apply: {
            results.append($0)
        }
        await fulfillment(of: [started], timeout: 1)
        scope.run {
            "CLI"
        } apply: {
            results.append($0); newApplied.fulfill()
        }
        await fulfillment(of: [newApplied], timeout: 1)
        continuation?.resume()
        await fulfillment(of: [oldFinished], timeout: 1)
        XCTAssertEqual(results, ["CLI"])
    }
}
