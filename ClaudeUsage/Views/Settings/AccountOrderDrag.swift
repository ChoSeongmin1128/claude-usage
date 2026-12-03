import AppKit
import SwiftUI

nonisolated struct AccountOrderRowFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

nonisolated struct AccountOrderDrag {
    let id: String
    let originalIDs: [String]
    let sourceFrame: CGRect
    let targetFrames: [String: CGRect]
    let startY: CGFloat
    private(set) var translation: CGFloat = 0
    private(set) var destinationIndex: Int?

    var centerY: CGFloat { sourceFrame.midY + translation }

    var displayedIDs: [String] {
        guard let destinationIndex else { return originalIDs }
        var reordered = originalIDs.filter { $0 != id }
        reordered.insert(id, at: destinationIndex)
        return reordered
    }

    var destination: (targetID: String, after: Bool)? {
        guard let sourceIndex = originalIDs.firstIndex(of: id),
            let destinationIndex, sourceIndex != destinationIndex
        else { return nil }
        return (originalIDs[destinationIndex], destinationIndex > sourceIndex)
    }

    mutating func update(at y: CGFloat, isInside: Bool) {
        translation = y - startY
        guard isInside else {
            destinationIndex = nil
            return
        }
        // Compare with the original centers so shifting sibling rows does not move the threshold.
        destinationIndex =
            originalIDs.filter { sibling in
                sibling != id && targetFrames[sibling].map { $0.midY <= centerY } == true
            }.count
    }

    func offset(for sibling: String, gap: CGFloat) -> CGFloat {
        guard let source = originalIDs.firstIndex(of: id), let destinationIndex,
            let index = originalIDs.firstIndex(of: sibling)
        else { return 0 }
        let slot = sourceFrame.height + gap
        if source < index && index <= destinationIndex { return -slot }
        if destinationIndex <= index && index < source { return slot }
        return 0
    }
}

@MainActor
final class AccountOrderDragContext {
    weak var anchor: NSView?
    weak var activeSurface: AccountOrderDragSurface?

    func location(in window: NSWindow?, at point: NSPoint) -> (point: CGPoint, isInside: Bool)? {
        guard let anchor, let window, anchor.window === window else { return nil }
        let location = anchor.convert(point, from: nil)
        return (location, anchor.visibleRect.contains(location))
    }

    func autoscroll(at point: NSPoint) -> Bool {
        guard let anchor, let scrollView = anchor.enclosingScrollView,
            let document = scrollView.documentView
        else { return false }
        let clip = scrollView.contentView
        let visible = clip.bounds
        let location = clip.convert(point, from: nil)
        let list = clip.convert(anchor.bounds, from: anchor)
        guard visible.contains(location), list.contains(location) else { return false }
        let edge: CGFloat = 32
        let distanceToMin = location.y - visible.minY
        let distanceToMax = visible.maxY - location.y
        var offset: CGFloat = 0
        if distanceToMin < edge, list.minY < visible.minY {
            offset = -(edge - distanceToMin) / 4
        } else if distanceToMax < edge, list.maxY > visible.maxY {
            offset = (edge - distanceToMax) / 4
        }
        guard offset != 0, document.bounds.height > visible.height else { return false }
        var proposed = visible
        proposed.origin.y += offset
        let newOrigin = clip.constrainBoundsRect(proposed).origin
        guard abs(newOrigin.y - visible.minY) > 0.01 else { return false }
        clip.scroll(to: newOrigin)
        scrollView.reflectScrolledClipView(clip)
        return true
    }
}

struct AccountOrderDragAnchor: NSViewRepresentable {
    let context: AccountOrderDragContext

    func makeNSView(context _: Context) -> NSView {
        let view = Anchor()
        context.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context _: Context) {
        context.anchor = view
    }

    private final class Anchor: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct AccountOrderDragInput: NSViewRepresentable {
    let accountID: String
    let isHandle: Bool
    let context: AccountOrderDragContext
    let onClick: () -> Void
    let onBegin: (CGPoint) -> Bool
    let onUpdate: (CGPoint, Bool) -> Void
    let onFinish: (CGPoint, Bool) -> Void
    let onCancel: () -> Void

    func makeNSView(context _: Context) -> AccountOrderDragSurface {
        AccountOrderDragSurface()
    }

    func updateNSView(_ view: AccountOrderDragSurface, context _: Context) {
        view.input = self
    }
}

final class AccountOrderDragSurface: NSView {
    fileprivate var input: AccountOrderDragInput?
    var accountID: String? { input?.accountID }
    var isHandle: Bool { input?.isHandle == true }

    private var origin: NSPoint?
    private var pointer: NSPoint?
    private var isDragging = false
    private var autoscrollTask: Task<Void, Never>?
    private var escapeMonitor: Any?

    override func mouseDown(with event: NSEvent) {
        origin = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let input, let origin else { return }
        let point = event.locationInWindow
        if !isDragging {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 4,
                let start = input.context.location(in: window, at: origin),
                input.onBegin(start.point)
            else { return }
            isDragging = true
            startTracking()
        }
        pointer = point
        updateDrag(at: point)
    }

    override func mouseUp(with event: NSEvent) {
        guard let input, origin != nil else { return }
        if isDragging {
            if let location = input.context.location(in: window, at: event.locationInWindow) {
                input.onFinish(location.point, location.isInside)
            } else {
                input.onCancel()
            }
        } else {
            input.onClick()
        }
        stopTracking()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopTracking() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func updateDrag(at point: NSPoint) {
        guard let input, let location = input.context.location(in: window, at: point) else { return }
        input.onUpdate(location.point, location.isInside)
    }

    private func startTracking() {
        input?.context.activeSurface = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidResignKey(_:)), name: NSWindow.didResignKeyNotification,
            object: window)
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, event.keyCode == 53 else { return event }
            self.cancelDrag()
            return nil
        }
        autoscrollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, let self else { return }
                guard let pointer = self.pointer, self.input?.context.autoscroll(at: pointer) == true else { continue }
                self.updateDrag(at: pointer)
            }
        }
    }

    @objc private func windowDidResignKey(_: Notification) {
        cancelDrag()
    }

    func cancelDrag() {
        input?.onCancel()
        stopTracking()
    }

    private func stopTracking() {
        if input?.context.activeSurface === self { input?.context.activeSurface = nil }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        autoscrollTask?.cancel()
        autoscrollTask = nil
        origin = nil
        pointer = nil
        isDragging = false
    }
}
