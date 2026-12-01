import AppKit
import SwiftUI

/// Deterministic maximize-to-work-area, independent of macOS's global titlebar setting.
@MainActor
enum PersonalWindowFit {
    /// `point` is in window coordinates (origin bottom-left, never flipped), so the
    /// tab bar is the top `titlebarHeight` points of the window.
    static func titlebarDoubleClick(clickCount: Int, point: CGPoint, windowHeight: CGFloat,
                                    titlebarHeight: CGFloat, isControl: Bool) -> Bool {
        clickCount == 2 && !isControl && point.x >= 78 && point.y >= windowHeight - titlebarHeight
            && point.y <= windowHeight
    }

    static func fill(_ window: NSWindow, defaults: UserDefaults = .standard) {
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen else { return }
        defaults.set(RemoteDisplayScale.fit.rawValue, forKey: RemoteDisplayScale.storageKey)
        window.setFrame(screen.visibleFrame, display: true)
    }
}

struct PersonalWindowFitBridge: NSViewRepresentable {
    var titlebarHeight: CGFloat = 24
    func makeNSView(context: Context) -> PersonalTitlebarObserver {
        let view = PersonalTitlebarObserver()
        view.titlebarHeight = titlebarHeight
        return view
    }
    func updateNSView(_ view: PersonalTitlebarObserver, context: Context) { view.titlebarHeight = titlebarHeight }
    static func dismantleNSView(_ view: PersonalTitlebarObserver, coordinator: ()) { view.stop() }
}

final class PersonalTitlebarObserver: NSView {
    var titlebarHeight: CGFloat = 24
    private var monitor: Any?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    /// Returns nil when the click was a titlebar double-click that filled the display.
    func handle(_ event: NSEvent, defaults: UserDefaults = .standard) -> NSEvent? {
        guard let window, event.window === window else { return event }
        // SwiftUI's content view is flipped; window coordinates are not.
        let point = event.locationInWindow
        let target = window.contentView?.superview?.hitTest(point)
        if PersonalWindowFit.titlebarDoubleClick(clickCount: event.clickCount, point: point,
            windowHeight: window.frame.height, titlebarHeight: titlebarHeight,
            isControl: target is NSControl) {
            PersonalWindowFit.fill(window, defaults: defaults)
            return nil
        }
        return event
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
