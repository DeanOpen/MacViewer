import AppKit
import Combine
import ObjectiveC
import SwiftUI

enum PersonalQuitPolicy {
    static func needsConfirmation(activeSessions: Int) -> Bool { activeSessions > 0 }

    /// True when quitting may go ahead.
    @MainActor
    static func confirm(activeSessions: Int) -> Bool {
        guard needsConfirmation(activeSessions: activeSessions) else { return true }
        let alert = NSAlert()
        alert.messageText = L("Quit MacViewer?")
        alert.informativeText = LF("Quitting disconnects %ld open sessions.", activeSessions)
        alert.addButton(withTitle: L("Quit"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activateApp()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// While the menu bar icon is on, closing the main window hides it: SwiftUI
/// would otherwise tear down the view and disconnect every session.
@MainActor
enum PersonalMainWindow {
    private(set) static weak var window: NSWindow?
    private static var proxyKey: UInt8 = 0

    static func bind(_ window: NSWindow, defaults: UserDefaults = .standard) {
        self.window = window
        if let proxy = objc_getAssociatedObject(window, &proxyKey) as? DelegateProxy, window.delegate === proxy { return }
        let proxy = DelegateProxy(original: window.delegate, defaults: defaults)
        objc_setAssociatedObject(window, &proxyKey, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        window.delegate = proxy
    }

    /// Requests that need an answer (incoming sharing, a control switch) appear
    /// as sheets on the main window, so a hidden window must come back for them.
    static func reveal<P: Publisher>(when needsAttention: P) -> AnyCancellable where P.Output == Bool, P.Failure == Never {
        needsAttention.removeDuplicates().filter { $0 }.sink { _ in
            MainActor.assumeIsolated { show() }
        }
    }

    static func show() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activateApp()
    }

    private final class DelegateProxy: NSObject, NSWindowDelegate {
        weak var original: NSWindowDelegate?
        let defaults: UserDefaults

        init(original: NSWindowDelegate?, defaults: UserDefaults) {
            self.original = original
            self.defaults = defaults
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if PersonalStatusItem.isEnabled(defaults) {
                sender.orderOut(nil)
                return false
            }
            return original?.windowShouldClose?(sender) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (original?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? { original }
    }
}

struct PersonalMainWindowBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { BindingView() }
    func updateNSView(_ view: NSView, context: Context) {
        if let window = view.window { PersonalMainWindow.bind(window) }
    }

    private final class BindingView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { PersonalMainWindow.bind(window) }
        }
    }
}

/// Menu bar access to open sessions and familiar computers.
@MainActor
final class PersonalStatusItem: NSObject, NSMenuDelegate {
    static let shared = PersonalStatusItem()

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: PersonalInterfaceSize.menuBarIconKey) as? Bool ?? true
    }

    private var item: NSStatusItem?
    private weak var sessions: SessionsModel?
    private var defaultsObserver: NSObjectProtocol?
    private var attention: AnyCancellable?

    func install(sessions: SessionsModel, hosting: MacHostingModel) {
        self.sessions = sessions
        PersonalChatNotifier.shared.install(sessions: sessions)
        PersonalComputerRecorder.shared.install(sessions: sessions)
        attention = PersonalMainWindow.reveal(when: Publishers.Merge(
            hosting.$pendingRequest.map { $0 != nil },
            hosting.$pendingSideSwitch.map { $0 != nil }).receive(on: RunLoop.main))
        refresh()
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in PersonalStatusItem.shared.refresh() }
        }
    }

    private func refresh() {
        if Self.isEnabled(), item == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "MacViewer")
            image?.isTemplate = true
            item.button?.image = image
            item.button?.toolTip = "MacViewer"
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            self.item = item
        } else if !Self.isEnabled(), let item {
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let sessions else { return }
        let builder = AppKitMenuBuilder(menu: menu)
        let reconnect = PersonalReconnect.shared(sessions)
        let open = sessions.activeSessions
        if !open.isEmpty {
            builder.label(L("Open sessions"))
            for session in open {
                builder.button(name(session.normalizedTarget, sessions: sessions)) {
                    if PersonalSessionWindows.shared.isDetached(session) {
                        PersonalSessionWindows.shared.focus(session)
                    } else {
                        sessions.select(session)
                        PersonalMainWindow.show()
                    }
                }
            }
            builder.separator()
        }
        let recent = reconnect.tileIDs.filter { id in !open.contains { $0.normalizedTarget == id } }
        if !recent.isEmpty {
            builder.label(L("My computers"))
            for id in recent {
                builder.button(name(id, sessions: sessions)) {
                    sessions.select(nil)
                    reconnect.tap(id)
                    PersonalMainWindow.show()
                }
            }
            builder.separator()
        }
        builder.button("Connect to Another Computer…") {
            sessions.select(nil)
            PersonalMainWindow.show()
            NotificationCenter.default.post(name: PersonalHome.focusIDNotification, object: nil)
        }
        builder.button("Open MacViewer") { PersonalMainWindow.show() }
        builder.separator()
        builder.button("Quit MacViewer") { NSApp.terminate(nil) }
    }

    private func name(_ id: String, sessions: SessionsModel) -> String {
        sessions.form.partnerName(id) ?? PersonalCredentials.grouped(id)
    }
}
