import AppKit
import SwiftUI

/// Deterministic maximize-to-work-area, independent of macOS's global titlebar setting.
@MainActor
enum PersonalWindowFit {
    static func titlebarDoubleClick(clickCount: Int, point: CGPoint, contentHeight: CGFloat,
                                    titlebarHeight: CGFloat, isControl: Bool) -> Bool {
        clickCount == 2 && !isControl && point.x >= 78 && point.y >= contentHeight - titlebarHeight
            && point.y <= contentHeight + 32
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
            guard let self, let window = self.window, event.window === window,
                  let content = window.contentView else { return event }
            let point = content.convert(event.locationInWindow, from: nil)
            let target = content.hitTest(point)
            if PersonalWindowFit.titlebarDoubleClick(clickCount: event.clickCount, point: point,
                contentHeight: content.bounds.height, titlebarHeight: self.titlebarHeight,
                isControl: target is NSControl) {
                PersonalWindowFit.fill(window)
                return nil
            }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
