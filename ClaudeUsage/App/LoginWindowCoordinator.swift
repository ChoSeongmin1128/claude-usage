import AppKit
import SwiftUI

final class LoginWindowCoordinator: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private let activateApplication: () -> Void

    init(activateApplication: @escaping () -> Void = { NSApp.activate(ignoringOtherApps: true) }) {
        self.activateApplication = activateApplication
        super.init()
    }

    @discardableResult
    func focusIfVisible() -> Bool {
        guard let window, window.isVisible else { return false }
        let target = window.attachedSheet ?? window.childWindows?.last(where: \.isVisible) ?? window
        target.makeKeyAndOrderFront(nil)
        activateApplication()
        return true
    }

    func present(rootView: LoginWindowView) {
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Claude 로그인"
        window.styleMask = [.titled, .closable]
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.window = window
        window.makeKeyAndOrderFront(nil)
        activateApplication()
    }

    func close() {
        window?.close()
    }

    func invalidate() {
        window?.delegate = nil
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.window else { return }
        self.window = nil
    }
}
