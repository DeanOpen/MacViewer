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

    /// The largest window inside `visibleFrame` whose remote area has the
    /// remote image's aspect ratio, so fit mode leaves no black bars. The
    /// toolbar, tabs, footer and chat keep their current size.
    static func aspectFrame(visibleFrame: CGRect, imageSize: CGSize, viewportSize: CGSize,
                            windowSize: CGSize) -> CGRect? {
        guard imageSize.width > 0, imageSize.height > 0, viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        let chrome = CGSize(width: max(0, windowSize.width - viewportSize.width),
                            height: max(0, windowSize.height - viewportSize.height))
        let available = CGSize(width: visibleFrame.width - chrome.width, height: visibleFrame.height - chrome.height)
        guard available.width > 0, available.height > 0 else { return nil }
        let scale = min(available.width / imageSize.width, available.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale + chrome.width, height: imageSize.height * scale + chrome.height)
        return CGRect(x: visibleFrame.midX - size.width / 2, y: visibleFrame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    static func fill(_ window: NSWindow, defaults: UserDefaults = .standard) {
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen else { return }
        defaults.set(RemoteDisplayScale.fit.rawValue, forKey: RemoteDisplayScale.storageKey)
        if let remote = remoteScreen(in: window.contentView), let image = remote.image,
           let frame = aspectFrame(visibleFrame: screen.visibleFrame,
                                   imageSize: CGSize(width: image.width, height: image.height),
                                   viewportSize: remote.enclosingScrollView?.contentSize ?? remote.bounds.size,
                                   windowSize: window.frame.size) {
            window.setFrame(frame, display: true, animate: true)
        } else {
            window.setFrame(screen.visibleFrame, display: true)
        }
    }

    private static func remoteScreen(in view: NSView?) -> RemoteScreenNSView? {
        guard let view, !view.isHidden else { return nil }
        if let remote = view as? RemoteScreenNSView { return remote }
        for subview in view.subviews { if let remote = remoteScreen(in: subview) { return remote } }
        return nil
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
