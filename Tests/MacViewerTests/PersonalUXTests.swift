import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import UltraViewerProtocol
@testable import MacViewer

private func freshDefaults(_ name: String = #function) -> UserDefaults {
    let defaults = UserDefaults(suiteName: "PersonalUXTests.\(name)")!
    defaults.removePersistentDomain(forName: "PersonalUXTests.\(name)")
    return defaults
}

struct PersonalMetricsTests {
    @Test func interfaceSizeScales() {
        #expect(PersonalInterfaceSize.allCases.map(\.scale) == [0.9, 1.0, 1.2, 1.4])
        #expect(PersonalMetrics(scale: 1.2).size(10) == 12)
    }

    @Test func interfaceSizeDefaultsToMedium() {
        let defaults = freshDefaults()
        #expect(PersonalInterfaceSize.current(defaults) == .medium)
        defaults.set("huge", forKey: PersonalInterfaceSize.storageKey)
        #expect(PersonalInterfaceSize.current(defaults) == .medium)
        defaults.set(PersonalInterfaceSize.large.rawValue, forKey: PersonalInterfaceSize.storageKey)
        #expect(PersonalInterfaceSize.current(defaults) == .large)
    }
}

struct PersonalDisplayScaleTests {
    @Test func pointSizedShowsOneRemotePixelPerPoint() {
        let size = CGSize(width: 1920, height: 1080)
        #expect(PersonalDisplayScale.viewportSize(imageSize: size, backingScale: 2, pointSized: true) == size)
        #expect(PersonalDisplayScale.viewportSize(imageSize: size, backingScale: 2, pointSized: false)
                == CGSize(width: 960, height: 540))
        #expect(PersonalDisplayScale.viewportSize(imageSize: size, backingScale: 0, pointSized: false) == size)
    }

    @Test func savedActualSizeReadsAsPointSized() {
        let defaults = freshDefaults()
        #expect(PersonalDisplayScale.isPointSized(defaults))
        PersonalViewMode.nativePixels.apply(defaults: defaults)
        #expect(defaults.string(forKey: RemoteDisplayScale.storageKey) == RemoteDisplayScale.actualSize.rawValue)
        #expect(!PersonalDisplayScale.isPointSized(defaults))
        #expect(PersonalViewMode.current(scale: .actualSize, pointSized: false) == .nativePixels)
        PersonalViewMode.actualSize.apply(defaults: defaults)
        #expect(PersonalDisplayScale.isPointSized(defaults))
        PersonalViewMode.fit.apply(defaults: defaults)
        #expect(defaults.string(forKey: RemoteDisplayScale.storageKey) == RemoteDisplayScale.fit.rawValue)
        #expect(PersonalViewMode.current(scale: .fit, pointSized: false) == .fit)
    }
}

struct PersonalToolbarTests {
    private func monitors(_ count: Int) throws -> [RemoteMonitor] {
        guard count > 0 else { return [] }
        let wire = (0..<count).map { "\($0 * 100):0:\(($0 + 1) * 100):100|" }.joined()
        return try RemoteControlCommands.monitors(from: Data(wire.utf8))
    }

    @Test(arguments: [0, 1, 2, 3]) func monitorSegments(count: Int) throws {
        let segments = PersonalToolbarLayout.monitorSegments(try monitors(count))
        #expect(segments == (count < 2 ? [] : [0] + Array(1...count)))
    }

    @Test func estimatedMonitorsAreLabeled() {
        #expect(PersonalToolbarLayout.monitorsTitle(estimated: false) == L("Monitors"))
        #expect(PersonalToolbarLayout.monitorsTitle(estimated: true) == L("Monitors (estimated)"))
    }

    @Test func chatTitleShowsUnread() {
        #expect(PersonalToolbarLayout.chatTitle(unread: 0) == L("Chat & Files"))
        #expect(PersonalToolbarLayout.chatTitle(unread: 3) == L("Chat & Files") + " (3)")
        #expect(PersonalToolbarLayout.chatTitle(unread: 120) == L("Chat & Files") + " (99+)")
    }
}

@MainActor
struct PersonalReconnectTests {
    private let id = "111222333"

    private func make(_ name: String = #function, rememberPartners: Bool = true)
        -> (PersonalReconnect, SessionsModel, ReconnectTestAdapter, ReconnectTestCredentials) {
        let defaults = freshDefaults(name)
        defaults.set(rememberPartners, forKey: ConnectionModel.rememberPartnersKey)
        let adapter = ReconnectTestAdapter()
        let credentials = ReconnectTestCredentials()
        let build = { ConnectionModel(adapter: adapter, defaults: defaults, credentials: credentials) }
        let sessions = SessionsModel(form: build(), makeModel: build)
        return (PersonalReconnect(sessions: sessions), sessions, adapter, credentials)
    }

    private func settle(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            await Task.yield()
        }
        try #require(predicate())
    }

    private func info() -> RemoteSessionInfo {
        RemoteSessionInfo(partnerID: id, allowsRemoteInput: true, monitors: [], virtualLeft: 0, virtualTop: 0)
    }

    @Test func tapWithoutSavedPasswordAsksOnTile() {
        let (reconnect, sessions, adapter, _) = make()
        reconnect.tap(id)
        #expect(reconnect.state(for: id) == .needsPassword(error: nil))
        #expect(sessions.sessions.isEmpty)
        #expect(sessions.formError == nil)
        #expect(adapter.connections == 0)
    }

    @Test func wrongPasswordClosesTabAndAsks() async throws {
        let (reconnect, sessions, adapter, credentials) = make()
        reconnect.submit(id, password: "typed", remember: false)
        #expect(sessions.sessions.count == 1)
        #expect(reconnect.state(for: id) == .connecting)
        try await settle { adapter.continuations.count == 1 }
        adapter.continuations[0].finish(throwing: UltraViewerRelaySession.Failure.wrongPassword)
        try await settle { sessions.sessions.isEmpty }
        #expect(sessions.selected == nil)
        guard case let .needsPassword(error) = reconnect.state(for: id) else {
            Issue.record("expected password prompt, got \(reconnect.state(for: id))"); return
        }
        #expect(error != nil)
        #expect(adapter.connections == 1)
        #expect(credentials.values.isEmpty, "a typed password is never saved")
    }

    @Test func tapAfterRejectedPasswordDoesNotRetry() async throws {
        let (reconnect, sessions, adapter, _) = make()
        reconnect.submit(id, password: "typed", remember: false)
        try await settle { adapter.continuations.count == 1 }
        adapter.continuations[0].finish(throwing: UltraViewerRelaySession.Failure.wrongPassword)
        try await settle { sessions.sessions.isEmpty }
        reconnect.tap(id)
        for _ in 0..<50 { await Task.yield() }
        #expect(adapter.connections == 1)
        #expect(sessions.sessions.isEmpty)
        guard case .needsPassword = reconnect.state(for: id) else {
            Issue.record("expected password prompt, got \(reconnect.state(for: id))"); return
        }
    }

    @Test func savedPasswordsAreNotUsedForOneClick() {
        let (reconnect, sessions, adapter, credentials) = make()
        credentials.values[id] = "old"
        reconnect.tap(id)
        #expect(reconnect.state(for: id) == .needsPassword(error: nil))
        #expect(sessions.sessions.isEmpty)
        #expect(adapter.connections == 0)
    }

    @Test func otherFailureKeepsTab() async throws {
        let (reconnect, sessions, adapter, _) = make()
        reconnect.submit(id, password: "pw", remember: false)
        try await settle { adapter.continuations.count == 1 }
        adapter.continuations[0].finish(throwing: UltraViewerRelaySession.Failure.partnerBlocked)
        try await settle { if case .failed = reconnect.state(for: id) { return true }; return false }
        #expect(sessions.sessions.count == 1)
    }

    @Test func openSessionTapSelectsTab() async throws {
        let (reconnect, sessions, adapter, _) = make()
        reconnect.submit(id, password: "pw", remember: false)
        try await settle { adapter.continuations.count == 1 }
        adapter.continuations[0].yield(.connected(info()))
        try await settle { reconnect.state(for: id) == .open }
        let session = sessions.sessions[0]
        sessions.select(nil)
        reconnect.tap(id)
        #expect(sessions.selected === session)
        #expect(adapter.connections == 1)
    }

    @Test func submitConnectsWithTypedPassword() async throws {
        let (reconnect, sessions, adapter, _) = make()
        reconnect.tap(id)
        reconnect.submit(id, password: "typed", remember: true)
        #expect(sessions.sessions.count == 1)
        try await settle { adapter.passwords.count == 1 }
        #expect(adapter.passwords == ["typed"])
        #expect(reconnect.state(for: id) == .connecting)
    }

    @Test func tileIDsIncludeOpenSessionsMissingFromRecents() async throws {
        let (reconnect, sessions, adapter, _) = make(rememberPartners: false)
        reconnect.submit(id, password: "typed", remember: false)
        try await settle { adapter.continuations.count == 1 }
        adapter.continuations[0].yield(.connected(info()))
        try await settle { reconnect.state(for: id) == .open }
        #expect(sessions.form.recentPartners.isEmpty)
        #expect(reconnect.tileIDs == [id])
    }
}

@MainActor
private final class ReconnectTestAdapter: MacViewerSessionAdapter {
    var availability: SessionAvailability { .available }
    var connections = 0
    var passwords: [String] = []
    var continuations: [AsyncThrowingStream<RemoteSessionEvent, Error>.Continuation] = []
    func connect(partnerID: String, password: String) async throws -> AsyncThrowingStream<RemoteSessionEvent, Error> {
        connections += 1
        passwords.append(password)
        let pair = AsyncThrowingStream<RemoteSessionEvent, Error>.makeStream()
        continuations.append(pair.continuation)
        return pair.stream
    }
    func send(_ input: RemoteInput) async throws {}
    var commands: [RemoteControlCommands.Message] = []
    func sendCommand(_ message: RemoteControlCommands.Message, requiresControl: Bool) async throws { commands.append(message) }
    func disconnect() {}
}

@MainActor
private final class ReconnectTestCredentials: PartnerCredentialStore {
    var values: [String: String] = [:]
    func password(forID identifier: String) throws -> String? { values[identifier] }
    func store(password: String, forID identifier: String) throws { values[identifier] = password }
    func remove(forID identifier: String) throws { values.removeValue(forKey: identifier) }
    func removeAll() throws { values.removeAll() }
}

@MainActor
struct PersonalAppLifetimeTests {
    @Test func quitConfirmationOnlyWithSessions() {
        #expect(!PersonalQuitPolicy.needsConfirmation(activeSessions: 0))
        #expect(PersonalQuitPolicy.needsConfirmation(activeSessions: 2))
    }

    @Test func menuBarIconDefaultsOn() {
        let defaults = freshDefaults()
        #expect(PersonalStatusItem.isEnabled(defaults))
        defaults.set(false, forKey: PersonalInterfaceSize.menuBarIconKey)
        #expect(!PersonalStatusItem.isEnabled(defaults))
    }

    @Test func closingMainWindowHidesItInstead() {
        _ = NSApplication.shared
        let defaults = freshDefaults()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let original = ClosingDelegate()
        window.delegate = original
        PersonalMainWindow.bind(window, defaults: defaults)
        window.orderFront(nil)
        window.performClose(nil)
        #expect(!window.isVisible)
        #expect(!original.closed)
        // Other delegate messages still reach SwiftUI's own delegate.
        window.delegate?.windowDidResize?(Notification(name: NSWindow.didResizeNotification, object: window))
        #expect(original.resized)

        defaults.set(false, forKey: PersonalInterfaceSize.menuBarIconKey)
        window.orderFront(nil)
        window.performClose(nil)
        #expect(original.closed)
    }
}

private final class ClosingDelegate: NSObject, NSWindowDelegate {
    var closed = false
    var resized = false
    func windowWillClose(_ notification: Notification) { closed = true }
    func windowDidResize(_ notification: Notification) { resized = true }
}

@MainActor
struct PersonalSessionWindowsTests {
    @Test func dragOutsideWindowDetaches() {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        #expect(!PersonalTabDrag.shouldDetach(drop: CGPoint(x: 120, y: 690), windowFrame: frame))
        #expect(!PersonalTabDrag.shouldDetach(drop: CGPoint(x: 930, y: 300), windowFrame: frame))
        #expect(PersonalTabDrag.shouldDetach(drop: CGPoint(x: 950, y: 300), windowFrame: frame))
        #expect(PersonalTabDrag.shouldDetach(drop: CGPoint(x: 300, y: 30), windowFrame: frame))
    }

    private func make(_ name: String = #function) -> (PersonalSessionWindows, SessionsModel, ConnectionModel, ConnectionModel) {
        _ = NSApplication.shared
        let defaults = freshDefaults(name)
        let adapter = ReconnectTestAdapter()
        let credentials = ReconnectTestCredentials()
        let build = { ConnectionModel(adapter: adapter, defaults: defaults, credentials: credentials) }
        let sessions = SessionsModel(form: build(), makeModel: build)
        let windows = PersonalSessionWindows()
        windows.configure(sessions: sessions) { _ in AnyView(EmptyView()) }
        let first = sessions.connect(partnerID: "111111111", password: "a")!
        let second = sessions.connect(partnerID: "222222222", password: "b")!
        return (windows, sessions, first, second)
    }

    @Test func detachingSelectedTabLeavesMainOnAnotherTab() {
        let (windows, sessions, first, second) = make()
        defer { windows.closeAll() }
        sessions.select(first)
        windows.detach(first, at: nil)
        #expect(windows.isDetached(first))
        #expect(sessions.selected === second)
        #expect(windows.window(for: first)?.isVisible == true)
        windows.detach(second, at: nil)
        #expect(sessions.selected == nil)
    }

    @Test func closingDetachedWindowReturnsToTab() {
        let (windows, sessions, first, _) = make()
        defer { windows.closeAll() }
        windows.detach(first, at: nil)
        windows.window(for: first)?.close()
        #expect(!windows.isDetached(first))
        #expect(sessions.sessions.contains { $0 === first })
        #expect(first.isSessionActive)
    }

    @Test func disconnectClosesDetachedWindow() async {
        let (windows, sessions, first, _) = make()
        defer { windows.closeAll() }
        windows.detach(first, at: nil)
        let window = windows.window(for: first)
        sessions.close(first)
        for _ in 0..<50 where windows.isDetached(first) { await Task.yield() }
        #expect(!windows.isDetached(first))
        #expect(window?.isVisible == false)
    }
}

struct PersonalHomeLayoutTests {
    @Test func hostingCardMovesBelowWhenTheWindowIsNarrowForTheSize() {
        #expect(!PersonalHomeLayout.stacksHostingCard(width: 1120, scale: 1.0))
        #expect(PersonalHomeLayout.stacksHostingCard(width: 1120, scale: 1.4))
        #expect(!PersonalHomeLayout.stacksHostingCard(width: 2400, scale: 1.4))
        #expect(PersonalHomeLayout.stacksHostingCard(width: 900, scale: 0.9))
    }
}

@MainActor
struct PersonalTabBarDoubleClickTests {
    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 200, y: 200, width: 600, height: 400),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.contentView = FlippedView()
        return window
    }

    private func doubleClick(in window: NSWindow, y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 300, y: y), modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1)!
    }

    @Test func doubleClickOnTheTabBarFillsTheDisplay() throws {
        let window = window()
        let observer = PersonalTitlebarObserver()
        observer.titlebarHeight = 40
        window.contentView?.addSubview(observer)
        let defaults = freshDefaults()
        // Window coordinates start at the bottom: 390 is inside the top 40 pt tab bar.
        #expect(observer.handle(doubleClick(in: window, y: 390), defaults: defaults) == nil)
        #expect(window.frame == window.screen?.visibleFrame)
    }

    @Test func doubleClickNearTheBottomStaysWithTheRemoteScreen() {
        let window = window()
        let observer = PersonalTitlebarObserver()
        observer.titlebarHeight = 40
        window.contentView?.addSubview(observer)
        let before = window.frame
        #expect(observer.handle(doubleClick(in: window, y: 10), defaults: freshDefaults()) != nil)
        #expect(window.frame == before)
    }
}

@MainActor
struct PersonalRevealTests {
    @Test func incomingRequestBringsBackAHiddenMainWindow() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        PersonalMainWindow.bind(window, defaults: freshDefaults())
        let requests = PassthroughSubject<Bool, Never>()
        let watcher = PersonalMainWindow.reveal(when: requests)
        defer { watcher.cancel(); window.orderOut(nil) }
        #expect(!window.isVisible)
        requests.send(false)
        #expect(!window.isVisible)
        requests.send(true)
        #expect(window.isVisible)
    }
}

@MainActor
struct PersonalEstimatedMonitorsTests {
    @Test func sideBySideDesktopsSplitIntoEqualColumns() {
        #expect(PersonalEstimatedMonitors.estimate(width: 3840, height: 1203).map(\.width) == [1920, 1920])
        #expect(PersonalEstimatedMonitors.estimate(width: 3840, height: 1080).map(\.left) == [0, 1920])
        #expect(PersonalEstimatedMonitors.estimate(width: 5760, height: 1080).count == 3)
        #expect(PersonalEstimatedMonitors.estimate(width: 2560, height: 1440).isEmpty)
        #expect(PersonalEstimatedMonitors.estimate(width: 1920, height: 1080).isEmpty)
        #expect(PersonalEstimatedMonitors.estimate(width: 3841, height: 1080).map(\.width) == [1920, 1921])
        #expect(PersonalEstimatedMonitors.estimate(width: 0, height: 0).isEmpty)
    }

    @Test func hostWithoutMonitorListGetsEstimatedMonitorsFromTheFirstFrame() async throws {
        _ = NSApplication.shared
        let defaults = freshDefaults()
        let adapter = ReconnectTestAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: ReconnectTestCredentials())
        defer { model.disconnect() }
        model.partnerID = "137792172"
        model.password = "pw"
        model.connect()
        for _ in 0..<200 where adapter.continuations.isEmpty { await Task.yield() }
        adapter.continuations[0].yield(.connected(RemoteSessionInfo(partnerID: "137792172", allowsRemoteInput: true)))
        let context = try #require(CGContext(data: nil, width: 3840, height: 1203, bitsPerComponent: 8, bytesPerRow: 3840 * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        adapter.continuations[0].yield(.frame(RemoteScreenFrame(image: try #require(context.makeImage()))))
        for _ in 0..<200 where model.frame == nil { await Task.yield() }
        #expect(model.remoteInfo?.monitors.count == 2)
        #expect(model.monitorsAreEstimated)
        model.selectMonitor(2)
        #expect(model.displayedSize == CGSize(width: 1920, height: 1203))
        #expect(model.monitorNotice == nil)
    }
}

@MainActor
struct PersonalUnsplitTests {
    @Test func splitButtonBecomesMergeWhileMonitorWindowsAreOpen() {
        #expect(PersonalToolbarLayout.splitTitle(openWindows: 0) == L("Split"))
        #expect(PersonalToolbarLayout.splitTitle(openWindows: 2) == L("Merge"))
    }

    @Test func openingAndClosingMonitorWindowsRefreshesTheSessionView() async throws {
        _ = NSApplication.shared
        let adapter = ReconnectTestAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: freshDefaults(), credentials: ReconnectTestCredentials())
        defer { model.monitorWindows.closeAll(); model.disconnect() }
        model.partnerID = "137792172"
        model.password = "pw"
        model.connect()
        for _ in 0..<200 where adapter.continuations.isEmpty { await Task.yield() }
        adapter.continuations[0].yield(.connected(RemoteSessionInfo(partnerID: "137792172", allowsRemoteInput: true)))
        let context = try #require(CGContext(data: nil, width: 3840, height: 1080, bitsPerComponent: 8, bytesPerRow: 3840 * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        adapter.continuations[0].yield(.frame(RemoteScreenFrame(image: try #require(context.makeImage()))))
        for _ in 0..<200 where model.frame == nil { await Task.yield() }

        var changes = 0
        let watcher = model.objectWillChange.sink { _ in changes += 1 }
        defer { watcher.cancel() }
        model.monitorWindows.openAll()
        #expect(model.monitorWindows.openCount == 2)
        #expect(changes > 0)
        changes = 0
        model.monitorWindows.closeAll()
        #expect(model.monitorWindows.openCount == 0)
        #expect(changes > 0)
    }
}

@MainActor
struct PersonalSessionToolsTests {
    @Test func remoteActionsExplainWhyTheyAreOff() {
        #expect(PersonalRemoteActions.disabledReason(isConnected: true, allowsControl: true, controlEnabled: true) == nil)
        #expect(PersonalRemoteActions.disabledReason(isConnected: true, allowsControl: true, controlEnabled: false)
                == L("Turn on Control to use this."))
        #expect(PersonalRemoteActions.disabledReason(isConnected: true, allowsControl: false, controlEnabled: false)
                == L("The other computer has not allowed keyboard and mouse control."))
        #expect(PersonalRemoteActions.disabledReason(isConnected: false, allowsControl: true, controlEnabled: true) != nil)
    }

    @Test func transferSummaryCountsActiveFilesAndProgress() {
        func transfer(_ id: String, out: Bool, size: Int64, bytes: Int64, _ state: SessionFileTransfer.State) -> SessionFileTransfer {
            SessionFileTransfer(id: id, name: id, size: size, isOutgoing: out, bytes: bytes, state: state)
        }
        #expect(PersonalTransferSummary(transfers: []) == nil)
        #expect(PersonalTransferSummary(transfers: [transfer("a", out: true, size: 10, bytes: 10, .completed)]) == nil)
        let sending = PersonalTransferSummary(transfers: [
            transfer("a", out: true, size: 100, bytes: 50, .transferring),
            transfer("b", out: true, size: 100, bytes: 40, .transferring),
            transfer("c", out: false, size: 5, bytes: 5, .completed),
        ])
        #expect(sending?.title == "↑ " + LF("%ld files", 2) + " · 45%")
        let offer = PersonalTransferSummary(transfers: [transfer("d", out: false, size: 9, bytes: 0, .offered)])
        #expect(offer?.title == LF("%ld files to accept", 1))
        #expect(offer?.needsAttention == true)
        #expect(sending?.needsAttention == false)
    }

    @Test func chatWidthStaysUsable() {
        #expect(PersonalChatLayout.clampedWidth(100) == 240)
        #expect(PersonalChatLayout.clampedWidth(400) == 400)
        #expect(PersonalChatLayout.clampedWidth(2000) == 640)
    }

    @Test func previewShowsIncomingTextOnly() {
        #expect(PersonalChatPreview.text(for: SessionChatMessage(text: "xin chào", isOutgoing: false)) == "xin chào")
        #expect(PersonalChatPreview.text(for: SessionChatMessage(text: "me", isOutgoing: true)) == nil)
        let long = String(repeating: "a", count: 300)
        #expect(PersonalChatPreview.text(for: SessionChatMessage(text: long, isOutgoing: false))?.count == 121)
    }
}

@MainActor
struct PersonalToolbarWidthTests {
    private func width(scale: CGFloat) throws -> CGFloat {
        _ = NSApplication.shared
        let monitors = try RemoteControlCommands.monitors(from: Data("0:0:1920:1080|1920:0:3840:1080|".utf8))
        let callbacks = RemoteSessionToolbarCallbacks(
            home: {}, disconnect: {}, releaseInput: {}, secureAttention: {}, lockScreen: {}, restart: {},
            setImageQuality: { _ in }, toggleChat: {}, monitors: monitors, selectedMonitor: 0, selectMonitor: { _ in },
            openMonitorWindows: {}, openMonitorWindow: { _ in }, monitorsEstimated: true)
        let toolbar = PersonalSessionToolbar(
            peerName: "L-VNHC-HUONGD01", isConnected: true, allowsControl: true,
            controlEnabled: .constant(true), displayScale: .constant(.fit), smoothScaling: .constant(true),
            forwardShortcuts: .constant(true), imageQuality: .constant(.automatic),
            tools: SessionToolsModel(), capture: RemoteCaptureController(), hasImage: true,
            currentImage: { nil }, callbacks: callbacks)
        let host = NSHostingView(rootView: toolbar.fixedSize().environment(\.personalMetrics, PersonalMetrics(scale: scale)))
        return host.fittingSize.width
    }

    @Test func toolbarFitsOneRowAtMediumSize() throws {
        let medium = try width(scale: 1.0)
        #expect(medium > 600, "the toolbar must actually be measured")
        #expect(medium <= 1000)
    }

    @Test func toolbarWrapsWhenTheWindowIsTooNarrow() {
        #expect(!PersonalToolbarLayout.usesTwoRows(ideal: 980, available: 1120))
        #expect(PersonalToolbarLayout.usesTwoRows(ideal: 1380, available: 1120))
        #expect(!PersonalToolbarLayout.usesTwoRows(ideal: 980, available: 0), "unmeasured width keeps one row")
    }
}

@MainActor
struct PersonalEstimatedMonitorTrimTests {
    /// Left monitor sits lower: its top 161 rows are the black area outside every monitor.
    private func desktop(width: Int = 3840, height: Int = 1241, blackTop: Int, wallpaper: (UInt8, UInt8, UInt8)) throws -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let outside = x < width / 2 && y < blackTop
                pixels[i] = outside ? 0 : wallpaper.0
                pixels[i + 1] = outside ? 0 : wallpaper.1
                pixels[i + 2] = outside ? 0 : wallpaper.2
                pixels[i + 3] = 255
            }
        }
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    @Test func blackAreaOutsideTheMonitorIsTrimmed() throws {
        let monitors = PersonalEstimatedMonitors.estimate(image: try desktop(blackTop: 161, wallpaper: (2, 16, 26)))
        #expect(monitors.map(\.top) == [161, 0])
        #expect(monitors.map(\.height) == [1080, 1241])
        #expect(monitors.map(\.width) == [1920, 1920])
    }

    /// HADOAN02: monitor 1 sits 161 rows lower (black above), monitor 2 is 161 rows shorter (black below).
    @Test func blackAboveOneMonitorAndBelowTheOtherAreBothTrimmed() throws {
        let width = 3840, height = 1241
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let outside = x < width / 2 ? y < 161 : y >= 1080
                let i = (y * width + x) * 4
                if !outside { pixels[i] = 2; pixels[i + 1] = 16; pixels[i + 2] = 26 }
                pixels[i + 3] = 255
            }
        }
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let monitors = PersonalEstimatedMonitors.estimate(image: try #require(context.makeImage()))
        #expect(monitors.map(\.top) == [161, 0])
        #expect(monitors.map(\.height) == [1080, 1080])
    }

    @Test func darkButNotBlackWallpaperIsKept() throws {
        let monitors = PersonalEstimatedMonitors.estimate(image: try desktop(blackTop: 0, wallpaper: (2, 16, 26)))
        #expect(monitors.map(\.height) == [1241, 1241])
    }

    @Test func anAlmostEntirelyBlackColumnIsNotCollapsed() throws {
        let monitors = PersonalEstimatedMonitors.estimate(image: try desktop(blackTop: 1200, wallpaper: (2, 16, 26)))
        #expect(monitors.first?.height == 1241)
    }
}

@MainActor
struct PersonalPrivacyDefaultsTests {
    private let id = "137792172"

    private func connected(allowsInput: Bool, credentials: ReconnectTestCredentials = ReconnectTestCredentials(),
                           defaults: UserDefaults) async throws -> (ConnectionModel, ReconnectTestAdapter) {
        _ = NSApplication.shared
        let adapter = ReconnectTestAdapter()
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: credentials)
        model.partnerID = id
        model.password = "typed"
        model.connect()
        for _ in 0..<200 where adapter.continuations.isEmpty { await Task.yield() }
        adapter.continuations[0].yield(.connected(RemoteSessionInfo(partnerID: id, allowsRemoteInput: allowsInput)))
        for _ in 0..<200 where model.phase != .connected { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        return (model, adapter)
    }

    private func sent(_ adapter: ReconnectTestAdapter, _ message: RemoteControlCommands.Message) -> Bool {
        adapter.commands.contains { $0.payload == message.payload }
    }

    @Test func passwordsAreNeverSavedOrFilled() async throws {
        let defaults = freshDefaults()
        defaults.set(true, forKey: ConnectionModel.rememberPasswordKey)
        let credentials = ReconnectTestCredentials()
        credentials.values[id] = "old"
        let probe = ConnectionModel(adapter: ReconnectTestAdapter(), defaults: defaults, credentials: credentials)
        probe.partnerID = id
        #expect(probe.password.isEmpty)
        #expect(!probe.rememberPassword)
        probe.setRememberPassword(true)
        #expect(!probe.rememberPassword)
        let (model, _) = try await connected(allowsInput: true, credentials: credentials, defaults: defaults)
        defer { model.disconnect() }
        #expect(credentials.values[id] == "old")
    }

    @Test func remoteCursorIsAlwaysOff() async throws {
        let defaults = freshDefaults()
        defaults.set(true, forKey: ConnectionModel.showRemoteCursorKey)
        defaults.set(false, forKey: ConnectionModel.localPointerKey)
        let (model, adapter) = try await connected(allowsInput: true, defaults: defaults)
        defer { model.disconnect() }
        #expect(!model.showRemoteCursor)
        model.setShowRemoteCursor(true)
        #expect(!model.showRemoteCursor)
        #expect(sent(adapter, RemoteControlCommands.cursorPositions(enabled: false)))
        #expect(!sent(adapter, RemoteControlCommands.cursorPositions(enabled: true)))
    }

    @Test func localPointerAsksForCursorPositionsAndCanBeTurnedOff() async throws {
        let defaults = freshDefaults()
        let (offModel, offAdapter) = try await connected(allowsInput: true, defaults: defaults)
        #expect(!offModel.localPointer) // Opt-in: off until the user turns it on.
        #expect(!offModel.drawsRemoteCursor)
        #expect(!sent(offAdapter, RemoteControlCommands.cursorPositions(enabled: true)))
        offModel.disconnect()

        defaults.set(true, forKey: ConnectionModel.localPointerKey)
        let (model, adapter) = try await connected(allowsInput: true, defaults: defaults)
        defer { model.disconnect() }
        #expect(model.localPointer)
        #expect(!model.showRemoteCursor)
        #expect(model.drawsRemoteCursor) // Per-monitor windows get the cursor shape too.
        #expect(sent(adapter, RemoteControlCommands.cursorPositions(enabled: true)))
        model.setLocalPointer(false)
        #expect(!model.localPointer)
        #expect(!model.drawsRemoteCursor)
        #expect(!defaults.bool(forKey: ConnectionModel.localPointerKey))
        for _ in 0..<100 where !sent(adapter, RemoteControlCommands.cursorPositions(enabled: false)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sent(adapter, RemoteControlCommands.cursorPositions(enabled: false)))
    }

    @Test func remoteWallpaperIsHiddenOnceControlIsOn() async throws {
        let (model, adapter) = try await connected(allowsInput: true, defaults: freshDefaults())
        defer { model.disconnect() }
        #expect(sent(adapter, RemoteControlCommands.wallpaper(visible: false)))
    }

    @Test func remoteWallpaperIsHiddenWhenControlIsTurnedOnLater() async throws {
        let (model, adapter) = try await connected(allowsInput: true, defaults: freshDefaults())
        defer { model.disconnect() }
        model.setControlEnabled(false)
        adapter.commands.removeAll()
        model.setControlEnabled(true)
        for _ in 0..<50 { await Task.yield() }
        #expect(sent(adapter, RemoteControlCommands.wallpaper(visible: false)))
    }
}

@MainActor
struct PersonalAspectFitTests {
    @Test func windowHugsTheRemoteAspectInsideTheDisplay() throws {
        // MacBook work area 1728×1080; toolbar, tabs and footer take 120 pt of height.
        let frame = try #require(PersonalWindowFit.aspectFrame(
            visibleFrame: CGRect(x: 0, y: 25, width: 1728, height: 1080),
            imageSize: CGSize(width: 1920, height: 1080),
            viewportSize: CGSize(width: 1500, height: 780), windowSize: CGSize(width: 1500, height: 900)))
        // Content 960 high → 1706.67 wide at 16:9; window adds back the 120 pt of chrome.
        #expect(abs(frame.width - 1706.67) < 0.5)
        #expect(frame.height == 1080)
        #expect(abs(frame.midX - 864) < 0.5)
        #expect(frame.minY == 25)
    }

    @Test func aWideRemoteFitsByWidthAndCentersVertically() throws {
        let frame = try #require(PersonalWindowFit.aspectFrame(
            visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            imageSize: CGSize(width: 3840, height: 1080),
            viewportSize: CGSize(width: 1000, height: 500), windowSize: CGSize(width: 1000, height: 580)))
        #expect(frame.width == 1920)
        #expect(abs(frame.height - (1920 / (3840.0 / 1080) + 80)) < 0.5)
        #expect(abs(frame.midY - 540) < 0.5)
    }

    @Test func missingSizesFallBack() {
        #expect(PersonalWindowFit.aspectFrame(visibleFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                              imageSize: .zero, viewportSize: CGSize(width: 1, height: 1),
                                              windowSize: CGSize(width: 1, height: 1)) == nil)
    }
}

@MainActor
struct PersonalChatTests {
    @Test func quickRepliesHaveDefaultsAndCanBeEdited() {
        let defaults = freshDefaults()
        #expect(PersonalQuickReplies.load(defaults).first == "Đợi em chút nhé")
        #expect(PersonalQuickReplies.load(defaults).count == 5)
        PersonalQuickReplies.save(["  Xong rồi ạ  ", "", "Cảm ơn"], defaults: defaults)
        #expect(PersonalQuickReplies.load(defaults) == ["Xong rồi ạ", "Cảm ơn"])
        PersonalQuickReplies.save([], defaults: defaults)
        #expect(PersonalQuickReplies.load(defaults).isEmpty, "an emptied list stays empty")
    }

    @Test func quickReplySendsWithoutLosingTheDraft() async throws {
        let tools = SessionToolsModel(defaults: freshDefaults())
        var sent: [String] = []
        tools.activate(sendChat: { sent.append($0) }, sendClipboard: { _ in }, setSharing: { _ in })
        tools.draft = "đang gõ dở"
        PersonalQuickReplies.send("Đợi em chút nhé", tools: tools)
        for _ in 0..<50 where tools.messages.isEmpty { await Task.yield() }
        #expect(sent == ["Đợi em chút nhé"])
        #expect(tools.messages.last?.text == "Đợi em chút nhé")
        #expect(tools.draft == "đang gõ dở")
    }

    @Test func onlyNewIncomingMessagesNotify() {
        let messages = [SessionChatMessage(text: "a", isOutgoing: false), SessionChatMessage(text: "b", isOutgoing: true),
                        SessionChatMessage(text: "c", isOutgoing: false)]
        #expect(PersonalChatNotifier.newIncoming(in: messages, after: 1).map(\.text) == ["c"])
        #expect(PersonalChatNotifier.newIncoming(in: messages, after: 3).isEmpty)
        #expect(PersonalChatNotifier.newIncoming(in: messages, after: 5).isEmpty, "a cleared transcript is not new")
        #expect(PersonalChatNotifier.badge(0) == nil)
        #expect(PersonalChatNotifier.badge(4) == "4")
        #expect(PersonalChatNotifier.badge(150) == "99+")
    }
}

struct PersonalCredentialCleanupTests {
    @Test(arguments: [
        ("ID: 127 292 215\nPass: 8a3k", "127292215", "8a3k"),
        ("ID UltraViewer: 127-292-215 - Mật khẩu: 1234", "127292215", "1234"),
        ("Mã: 127292215, mk: ab12", "127292215", "ab12"),
        ("127 292 215 / 5678", "127292215", "5678"),
        ("127292215\n5678", "127292215", "5678"),
        ("Your ID 40363032 password 9x9x", "40363032", "9x9x"),
        ("ID: 127 292 215", "127292215", nil),
    ] as [(String, String, String?)])
    func pastedMessagesSplitIntoIDAndPassword(text: String, id: String, password: String?) {
        let parsed = PersonalCredentials.parse(text)
        #expect(parsed.id == id)
        #expect(parsed.password == password)
    }

    @Test func idKeepsOnlyDigits() {
        #expect(PersonalCredentials.cleanID(" 127 292-215\u{200B} ") == "127292215")
        #expect(PersonalCredentials.cleanID("12a3") == "123")
        #expect(PersonalCredentials.cleanID("１２３") == "123", "full-width digits from IMEs")
    }

    @Test func passwordLosesInvisibleCharactersAndLabels() {
        #expect(PersonalCredentials.cleanPassword(" 8a3k\u{00A0}\n") == "8a3k")
        #expect(PersonalCredentials.cleanPassword("\u{FEFF}ab\u{200B}12") == "ab12")
        #expect(PersonalCredentials.cleanPassword("Mật khẩu: 1234") == "1234")
        #expect(PersonalCredentials.cleanPassword("Pass:x9") == "x9")
        #expect(PersonalCredentials.cleanPassword("a b") == "ab")
    }

    @Test func groupedIDsReadLikeUltraViewer() {
        #expect(PersonalCredentials.grouped("127292215") == "127 292 215")
        #expect(PersonalCredentials.grouped("40363032") == "40 363 032")
        #expect(PersonalCredentials.grouped("1234567890") == "1 234 567 890")
    }
}

@MainActor
struct PersonalComputerHistoryTests {
    @Test func remembersNameMonitorsAndLastConnection() {
        let defaults = freshDefaults()
        let when = Date(timeIntervalSince1970: 1_796_000_000)
        PersonalComputerHistory.record(id: "127292215", name: "L-VNHC-HADOAN02", monitors: 2, at: when, defaults: defaults)
        let info = PersonalComputerHistory.info(for: "127 292 215", defaults: defaults)
        #expect(info?.name == "L-VNHC-HADOAN02")
        #expect(info?.monitors == 2)
        #expect(info?.lastConnected == when)
        PersonalComputerHistory.record(id: "127292215", name: nil, monitors: 0, at: when.addingTimeInterval(60), defaults: defaults)
        #expect(PersonalComputerHistory.info(for: "127292215", defaults: defaults)?.name == "L-VNHC-HADOAN02",
                "a later connection without a name keeps the known one")
        #expect(PersonalComputerHistory.info(for: "127292215", defaults: defaults)?.monitors == 2)
    }

    @Test func lastConnectionReadsAsTodayYesterdayOrADate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15))!
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 11, minute: 41))!
        let yesterday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 9, minute: 5))!
        let older = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 9))!
        #expect(PersonalComputerHistory.lastSeen(today, now: now, calendar: calendar) == LF("Today %@", "11:41"))
        #expect(PersonalComputerHistory.lastSeen(yesterday, now: now, calendar: calendar) == LF("Yesterday %@", "09:05"))
        #expect(PersonalComputerHistory.lastSeen(older, now: now, calendar: calendar) == "20/11/2026")
    }

    @Test func searchMatchesNameOrIDLoosely() {
        #expect(PersonalHomeFilter.matches(id: "127292215", name: "L-VNHC-HADOAN02", query: "hadoan"))
        #expect(PersonalHomeFilter.matches(id: "127292215", name: nil, query: "127 292"))
        #expect(PersonalHomeFilter.matches(id: "127292215", name: "Kế toán", query: "ke toan"))
        #expect(!PersonalHomeFilter.matches(id: "127292215", name: "Kế toán", query: "kho"))
        #expect(PersonalHomeFilter.matches(id: "1", name: nil, query: "  "))
    }

    @Test func historyKeepsThirtyComputers() {
        let defaults = freshDefaults()
        defaults.set((1...40).map { String(100_000_000 + $0) }, forKey: "MacViewer.recentPartners")
        let model = ConnectionModel(adapter: ReconnectTestAdapter(), defaults: defaults, credentials: ReconnectTestCredentials())
        #expect(model.recentPartners.count == 30)
    }

    @Test func pausedSharingCollapsesUnlessExpandedOrFailed() {
        #expect(PersonalHomeLayout.collapsesSharing(phase: .off, expanded: false))
        #expect(!PersonalHomeLayout.collapsesSharing(phase: .off, expanded: true))
        #expect(!PersonalHomeLayout.collapsesSharing(phase: .failed, expanded: false))
        #expect(!PersonalHomeLayout.collapsesSharing(phase: .sharing, expanded: false))
    }
}

@MainActor
struct PersonalAuditFixesTests {
    private let id = "127292215"

    private func session(_ name: String = #function) -> (SessionsModel, ConnectionModel, ReconnectTestAdapter) {
        _ = NSApplication.shared
        let defaults = freshDefaults(name)
        let adapter = ReconnectTestAdapter()
        let credentials = ReconnectTestCredentials()
        let build = { ConnectionModel(adapter: adapter, defaults: defaults, credentials: credentials) }
        let sessions = SessionsModel(form: build(), makeModel: build)
        return (sessions, sessions.connect(partnerID: id, password: "first")!, adapter)
    }

    @Test func retryReconnectsTheSameTabWithTheTypedPassword() async throws {
        let (sessions, model, adapter) = session()
        for _ in 0..<200 where adapter.continuations.isEmpty { await Task.yield() }
        adapter.continuations[0].finish(throwing: UltraViewerRelaySession.Failure.wrongPassword)
        for _ in 0..<200 where model.phase != .disconnected { await Task.yield() }
        PersonalRetry.retry(model, password: " new\u{200B} ")
        for _ in 0..<200 where adapter.passwords.count < 2 { await Task.yield() }
        #expect(adapter.passwords == ["first", "new"])
        #expect(sessions.sessions.count == 1)
        #expect(model.phase == .connecting)
    }

    @Test func monitorWindowDisconnectClosesTheTab() {
        let (sessions, model, _) = session()
        let windows = PersonalSessionWindows()
        windows.configure(sessions: sessions) { _ in AnyView(EmptyView()) }
        windows.closeSession(model)
        #expect(sessions.sessions.isEmpty)
    }

    @Test func unreadCountsIncomingMessagesSinceTheTabWasLastSeen() {
        let tracker = PersonalUnreadTracker()
        let key = ObjectIdentifier(NSObject())
        let messages = [SessionChatMessage(text: "a", isOutgoing: false), SessionChatMessage(text: "b", isOutgoing: true)]
        #expect(tracker.unread(key, messages: messages) == 1)
        tracker.markSeen(key, count: messages.count)
        #expect(tracker.unread(key, messages: messages) == 0)
        let more = messages + [SessionChatMessage(text: "c", isOutgoing: false), SessionChatMessage(text: "d", isOutgoing: true)]
        #expect(tracker.unread(key, messages: more) == 1)
        #expect(tracker.unread(key, messages: []) == 0, "a new session's empty transcript")
    }

    @Test func screenSizeHasNoThousandsSeparator() {
        #expect(PersonalFormat.size(CGSize(width: 3840, height: 1241)) == "3840 × 1241")
    }

    @Test func shortcutListHasNoDuplicateKeys() {
        let keys = PersonalShortcuts.all.flatMap(\.items).map(\.keys)
        #expect(!keys.isEmpty)
        #expect(Set(keys).count == keys.count)
        #expect(keys.contains("⌃⌥⌘⌫") && keys.contains("⌃⌥⌘L") && keys.contains("⌘L"))
    }
}

@MainActor
struct PersonalStackedMonitorTests {
    /// Two monitors one above the other: `topHeight` rows of one picture, then another.
    private func stacked(width: Int = 1920, height: Int, topHeight: Int) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let (r, g, b): (UInt8, UInt8, UInt8)
            if y < topHeight { (r, g, b) = y >= topHeight - 40 ? (225, 228, 235) : (30, 60, 110) } // taskbar at its foot
            else { (r, g, b) = (70, 50, 120) }
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = r; pixels[i + 1] = g; pixels[i + 2] = b
            }
        }
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    @Test func shorterMonitorOnTopIsFoundAtTheSharpEdge() throws {
        let monitors = PersonalEstimatedMonitors.estimate(image: try stacked(height: 2280, topHeight: 1080))
        #expect(monitors.map(\.top) == [0, 1080])
        #expect(monitors.map(\.height) == [1080, 1200])
        #expect(monitors.map(\.width) == [1920, 1920])
    }

    @Test func tallerMonitorOnTopIsFoundToo() throws {
        let monitors = PersonalEstimatedMonitors.estimate(image: try stacked(height: 2280, topHeight: 1200))
        #expect(monitors.map(\.height) == [1200, 1080])
    }

    @Test func twoEqualMonitorsSplitInHalf() throws {
        let monitors = PersonalEstimatedMonitors.estimate(image: try stacked(height: 2160, topHeight: 1080))
        #expect(monitors.map(\.height) == [1080, 1080])
    }

    /// This runs on the main actor for every frame of a host without a monitor list.
    @Test func aSingleScreenIsNeverScanned() {
        for (width, height) in [(1920, 1080), (2560, 1440), (3840, 2160), (1920, 1200), (1366, 768)] {
            var scanned = false
            let monitors = PersonalEstimatedMonitors.stacked(width: width, height: height) { scanned = true; return nil }
            #expect(monitors.isEmpty)
            #expect(!scanned)
        }
    }

    @Test func aPortraitMonitorIsNotSplit() {
        #expect(PersonalEstimatedMonitors.estimate(width: 1080, height: 1920).isEmpty)
        #expect(PersonalEstimatedMonitors.estimate(width: 1920, height: 1200).isEmpty)
    }
}

struct PersonalIDSuggestionsTests {
    @Test func prefixMatchesComeFirstInRecentOrder() {
        let recent = ["206594096", "111206000", "206111222", "333444555"]
        #expect(PersonalIDSuggestions.matches(typed: "206", recent: recent) == ["206594096", "206111222", "111206000"])
        #expect(PersonalIDSuggestions.matches(typed: "206 59", recent: recent) == ["206594096"])
    }

    @Test func emptyFieldOffersTheLatestComputers() {
        let recent = (1...12).map { String(format: "1000000%02d", $0) }
        #expect(PersonalIDSuggestions.matches(typed: "", recent: recent) == Array(recent.prefix(8)))
        #expect(PersonalIDSuggestions.matches(typed: "206594096", recent: ["206594096"]).isEmpty)
    }

    @Test func timeAgoIsRelative() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(!PersonalComputerHistory.timeAgo(now.addingTimeInterval(-300), now: now).isEmpty)
    }
}

struct PersonalPasswordInputTests {
    @Test func typingAPasswordNeverReadsAnID() {
        let password = "a12345678b"
        for length in 1...password.count {
            let parsed = PersonalCredentials.parsePasswordInput(String(password.prefix(length)))
            #expect(parsed.id == nil && parsed.password == nil)
        }
        #expect(PersonalCredentials.parsePasswordInput("a12345678 ").id == nil)
    }

    @Test func pastedMessageStillFillsBoth() {
        let parsed = PersonalCredentials.parsePasswordInput("ID: 123 456 789 Pass: abc123")
        #expect(parsed.id == "123456789")
        #expect(parsed.password == "abc123")
    }
}
