import AppKit
import Combine
import SwiftUI

enum PersonalTabDrag {
    static let threshold: CGFloat = 40

    /// Screen coordinates; dropping clearly outside the window detaches the tab.
    static func shouldDetach(drop: CGPoint, windowFrame: CGRect) -> Bool {
        !windowFrame.insetBy(dx: -threshold, dy: -threshold).contains(drop)
    }
}

/// Session tabs shown in their own windows. The session stays in the tab bar;
/// closing its window brings it back to the main window without disconnecting.
@MainActor
final class PersonalSessionWindows: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = PersonalSessionWindows()

    @Published private(set) var detached: Set<ObjectIdentifier> = []
    private var windows: [ObjectIdentifier: NSWindow] = [:]
    private var models: [ObjectIdentifier: ConnectionModel] = [:]
    private weak var sessions: SessionsModel?
    private var makeContent: (ConnectionModel) -> AnyView = { _ in AnyView(EmptyView()) }
    private var sessionsObserver: AnyCancellable?

    func configure(sessions: SessionsModel, makeContent: @escaping (ConnectionModel) -> AnyView) {
        self.sessions = sessions
        self.makeContent = makeContent
        sessionsObserver = sessions.$sessions.sink { [weak self] current in
            Task { @MainActor in self?.closeRemoved(keeping: current) }
        }
    }

    func configure(sessions: SessionsModel, hosting: MacHostingModel, agents: AgentBridge) {
        configure(sessions: sessions) { [weak self, weak sessions] model in
            guard let sessions, let capture = sessions.capture(for: model) else { return AnyView(EmptyView()) }
            return AnyView(
                RemoteSessionView(model: model, hosting: hosting, remoteCapture: capture, agents: agents,
                                  showDashboard: { self?.reattach(model) }, close: { sessions.close(model) })
                    .personalMetrics().appLanguage()
                    .background(PersonalWindowFitBridge(titlebarHeight: 28)))
        }
    }

    func isDetached(_ model: ConnectionModel) -> Bool { detached.contains(ObjectIdentifier(model)) }

    func window(for model: ConnectionModel) -> NSWindow? { windows[ObjectIdentifier(model)] }

    func detach(_ model: ConnectionModel, at screenPoint: CGPoint?) {
        let key = ObjectIdentifier(model)
        guard let sessions, sessions.sessions.contains(where: { $0 === model }) else { return }
        if let window = windows[key] { window.makeKeyAndOrderFront(nil); return }
        model.releaseRemoteInput()
        if sessions.selected === model {
            sessions.select(sessions.sessions.first { $0 !== model && !isDetached($0) })
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = sessions.form.partnerName(model.normalizedTarget) ?? PersonalCredentials.grouped(model.normalizedTarget)
        window.tabbingMode = .disallowed
        window.contentView = NSHostingView(rootView: makeContent(model))
        window.setFrame(Self.frame(for: screenPoint), display: false)
        window.delegate = self
        windows[key] = window
        models[key] = model
        detached.insert(key)
        window.makeKeyAndOrderFront(nil)
    }

    func focus(_ model: ConnectionModel) {
        guard let window = windows[ObjectIdentifier(model)] else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activateApp()
    }

    /// Closes the window; the session returns to its tab in the main window.
    func reattach(_ model: ConnectionModel) {
        windows[ObjectIdentifier(model)]?.close()
        sessions?.select(model)
        PersonalMainWindow.show()
    }

    /// Disconnect from a window that has no tab of its own (detached or a monitor window).
    func closeSession(_ model: ConnectionModel) { sessions?.close(model) }

    func closeAll() {
        for window in Array(windows.values) { window.close() }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let key = windows.first(where: { $0.value === window })?.key else { return }
        models[key]?.releaseRemoteInput()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let key = windows.first(where: { $0.value === window })?.key else { return }
        models[key]?.releaseRemoteInput()
        window.delegate = nil
        windows[key] = nil
        models[key] = nil
        detached.remove(key)
    }

    private func closeRemoved(keeping current: [ConnectionModel]) {
        for (key, model) in models where !current.contains(where: { $0 === model }) {
            model.monitorWindows.closeAll()
            windows[key]?.close()
        }
    }

    /// The display under the drop point, else another display than the main window's.
    private static func frame(for point: CGPoint?) -> CGRect {
        let screens = NSScreen.screens
        let mainScreen = PersonalMainWindow.window?.screen
        let screen = point.flatMap { p in screens.first { $0.frame.contains(p) } }
            ?? screens.first { $0 != mainScreen } ?? NSScreen.main ?? screens.first
        guard let area = screen?.visibleFrame else { return CGRect(x: 100, y: 100, width: 1200, height: 800) }
        return area.insetBy(dx: min(24, area.width / 20), dy: min(24, area.height / 20))
    }
}
