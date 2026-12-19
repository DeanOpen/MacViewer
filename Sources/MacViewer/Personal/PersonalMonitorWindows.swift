import AppKit
import Combine
import SwiftUI
import UltraViewerProtocol

/// Local presentation over the upstream session. No protocol or codec changes.
@MainActor
final class PersonalMonitorPresentation: ObservableObject {
    let index: Int
    let feed = RemoteScreenFeed()
    @Published private(set) var size: CGSize?
    private(set) var region: ScreenRegion?

    init(index: Int) { self.index = index }

    func show(image: CGImage?, info: RemoteSessionInfo?) {
        let region = Self.region(index: index, image: image, info: info)
        self.region = region
        let cropped = region.flatMap { region in
            image?.cropping(to: CGRect(x: region.x, y: region.y, width: region.width, height: region.height))
        }
        let newSize = cropped.map { CGSize(width: $0.width, height: $0.height) }
        if size != newSize { size = newSize }
        // Missing metadata never falls back to another monitor's desktop.
        feed.show(cropped)
        if cropped == nil { feed.showCursor(nil) }
    }

    static func region(index: Int, image: CGImage?, info: RemoteSessionInfo?) -> ScreenRegion? {
        guard let image, let info,
              let monitor = info.monitors.first(where: { $0.index == index }),
              monitor.width > 0, monitor.height > 0 else { return nil }
        return try? monitor.region(virtualLeft: info.virtualLeft, virtualTop: info.virtualTop,
                                   canvasWidth: image.width, canvasHeight: image.height)
    }

    /// Revalidate against the current layout at input time, not a stale crop.
    static func translated(_ input: RemoteInput, region: ScreenRegion?) -> RemoteInput? {
        if case .releaseAll = input { return input }
        guard let region else { return nil }
        func valid(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && y >= 0 && x < region.width && y < region.height
        }
        switch input {
        case let .pointerMoved(x, y):
            guard valid(x, y) else { return nil }
            return .pointerMoved(x: x + region.x, y: y + region.y)
        case let .pointerButton(button, pressed, x, y):
            guard valid(x, y) else { return nil }
            return .pointerButton(button: button, pressed: pressed, x: x + region.x, y: y + region.y)
        case let .doubleClick(button, x, y):
            guard valid(x, y) else { return nil }
            return .doubleClick(button: button, x: x + region.x, y: y + region.y)
        default: return input
        }
    }

    func showCursor(_ snapshot: RemoteCursorPresenter.Snapshot?, info: RemoteSessionInfo?) {
        guard let snapshot, let region, let info else { feed.showCursor(nil); return }
        let position = snapshot.position.map {
            CGPoint(x: $0.x - CGFloat(info.virtualLeft) - CGFloat(region.x),
                    y: $0.y - CGFloat(info.virtualTop) - CGFloat(region.y))
        }
        feed.showCursor(.init(image: snapshot.image, hotSpot: snapshot.hotSpot,
                              position: position, isFallback: snapshot.isFallback))
    }
}

@MainActor
final class PersonalMonitorWindows: NSObject, NSWindowDelegate {
    private weak var model: ConnectionModel?
    /// The session toolbar shows Split or Merge from this, so it must refresh on change.
    private var windows: [Int: NSWindow] = [:] {
        didSet { if oldValue.count != windows.count { model?.objectWillChange.send() } }
    }
    private var presentations: [Int: PersonalMonitorPresentation] = [:]
    private var phaseObserver: AnyCancellable?
    private var screenObserver: AnyCancellable?
    private var cursor: RemoteCursorPresenter.Snapshot?
    var openCount: Int { windows.count }

    init(model: ConnectionModel) {
        self.model = model
        super.init()
        phaseObserver = model.$phase.sink { [weak self] phase in
            if phase != .connected { self?.closeAll() }
        }
        screenObserver = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                // A disconnected external display must not strand a window.
                self?.arrange()
            }
    }

    func openAll() {
        open(indices: nil)
    }

    func openMonitor(_ index: Int) {
        open(indices: [index])
    }

    private func open(indices: Set<Int>?) {
        guard let model, model.phase == .connected, let info = model.remoteInfo else { return }
        model.releaseRemoteInput()
        for monitor in info.monitors where windows[monitor.index] == nil && (indices?.contains(monitor.index) ?? true) {
            let presentation = PersonalMonitorPresentation(index: monitor.index)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = (model.partnerName(info.partnerID) ?? info.displayName ?? info.partnerID)
                + " · " + LF("Monitor %ld", monitor.index)
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.collectionBehavior = [.fullScreenPrimary]
            window.minSize = NSSize(width: 360, height: 240)
            window.delegate = self
            let view = PersonalMonitorView(model: model, presentation: presentation,
                                           arrange: { [weak self] in self?.arrange() },
                                           merge: { [weak self] in self?.closeAll() },
                                           send: { [weak self] input in self?.send(input, index: monitor.index) })
            window.contentView = NSHostingView(rootView: view.appLanguage().personalMetrics())
            windows[monitor.index] = window
            presentations[monitor.index] = presentation
        }
        refreshFrames()
        arrange()
        for index in windows.keys.sorted() { windows[index]?.makeKeyAndOrderFront(nil) }
    }

    func arrange() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        for (offset, index) in windows.keys.sorted().enumerated() {
            guard let window = windows[index], !window.styleMask.contains(.fullScreen) else { continue }
            // NSScreen's first display owns the menu bar. Use points so Retina
            // and 1x displays each get a complete window within their work area.
            let screen = screens[offset % screens.count]
            let frame = Self.placement(in: screen.visibleFrame, slot: offset / screens.count)
            window.setFrame(frame, display: true)
        }
    }

    static func placement(in visibleFrame: CGRect, slot: Int) -> CGRect {
        let inset = min(12, min(visibleFrame.width, visibleFrame.height) / 20)
        let area = visibleFrame.insetBy(dx: inset, dy: inset)
        // Extra remote monitors cascade on available displays without going off-screen.
        let shift = CGFloat(slot % 5) * min(24, area.width / 20)
        return CGRect(x: area.minX + shift, y: area.minY,
                      width: area.width - shift, height: area.height - shift)
    }

    func refreshFrames() {
        guard let model, !presentations.isEmpty else { return }
        for presentation in presentations.values {
            let previousRegion = presentation.region
            presentation.show(image: model.frame?.image, info: model.remoteInfo)
            if previousRegion != nil, previousRegion != presentation.region { model.releaseRemoteInput() }
            presentation.showCursor(model.drawsRemoteCursor ? cursor : nil, info: model.remoteInfo)
        }
    }

    func refreshCursor(_ snapshot: RemoteCursorPresenter.Snapshot) {
        cursor = snapshot
        guard !presentations.isEmpty else { return }
        for presentation in presentations.values {
            presentation.showCursor(model?.drawsRemoteCursor == true ? snapshot : nil, info: model?.remoteInfo)
        }
    }

    private func send(_ input: RemoteInput, index: Int) {
        guard let model else { return }
        let region = PersonalMonitorPresentation.region(index: index, image: model.frame?.image, info: model.remoteInfo)
        guard let translated = PersonalMonitorPresentation.translated(input, region: region) else { return }
        model.sendCanvasInput(translated)
    }

    func closeAll() {
        let closing = Array(windows.values)
        windows.removeAll()
        presentations.removeAll()
        cursor = nil
        for window in closing { window.delegate = nil; window.close() }
    }

    func windowDidResignKey(_ notification: Notification) { model?.releaseRemoteInput() }

    func windowWillClose(_ notification: Notification) {
        model?.releaseRemoteInput()
        guard let window = notification.object as? NSWindow,
              let index = windows.first(where: { $0.value === window })?.key else { return }
        windows[index] = nil
        presentations[index] = nil
    }
}

private struct PersonalMonitorView: View {
    @ObservedObject var model: ConnectionModel
    @ObservedObject var presentation: PersonalMonitorPresentation
    let arrange: () -> Void
    var merge: () -> Void = {}
    let send: (RemoteInput) -> Void
    @Environment(\.personalMetrics) private var metrics
    @AppStorage("MacViewer.smoothScreen") private var smoothScaling = true
    @AppStorage("MacViewer.scrollSensitivity") private var scrollSensitivity = 1.0
    @State private var confirmDisconnect = false

    private var peerName: String {
        model.partnerName(model.partnerID) ?? model.remoteInfo?.displayName ?? PersonalCredentials.grouped(model.normalizedTarget)
    }
    private var actionReason: String? {
        PersonalRemoteActions.disabledReason(isConnected: model.phase == .connected,
                                             allowsControl: model.remoteInfo?.allowsRemoteInput == true,
                                             controlEnabled: model.controlEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: metrics.size(10)) {
                Label(LF("Monitor %ld", presentation.index), systemImage: "display").font(metrics.font(12, weight: .semibold))
                Button { model.releaseRemoteInput(); merge() } label: {
                    Label("Merge", systemImage: "rectangle.on.rectangle.slash")
                }
                .help("Close the monitor windows and view this computer in one window again")
                Button { arrange() } label: { Label("Arrange", systemImage: "rectangle.3.group") }
                    .help("Arrange monitor windows")
                SessionToolsButton(tools: model.tools, peerName: peerName, context: "Outgoing", onOpen: model.releaseRemoteInput)
                Spacer(minLength: 8)
                remoteAction("Ctrl-Alt-Del", symbol: "command") { model.performRemoteAction(.controlAltDelete) }
                remoteAction("Lock", symbol: "lock") { model.performRemoteAction(.lockScreen) }
                Button { model.setControlEnabled(!model.controlEnabled) } label: {
                    Text(LocalizedStringKey(model.controlEnabled ? "Controlling" : "View only")).fontWeight(.medium)
                        .foregroundColor(model.controlEnabled ? .white : .primary)
                        .padding(.horizontal, metrics.size(10)).frame(height: metrics.size(24))
                        .shapeBackground(model.controlEnabled ? Color.accentColor : Color.primary.opacity(0.07),
                                         in: RoundedRectangle(cornerRadius: 6))
                }
                .disabled(model.remoteInfo?.allowsRemoteInput != true)
                Divider().frame(height: metrics.size(18))
                Button { confirmDisconnect = true } label: {
                    Label("Disconnect", systemImage: "power").foregroundColor(.red)
                }
                .help("End the connection to this computer")
            }
            .font(metrics.font(12)).buttonStyle(.borderless)
            .padding(.horizontal, metrics.size(10)).frame(height: metrics.size(36))
            Divider()
            if let size = presentation.size {
                RemoteScreenViewport(feed: presentation.feed, imageSize: size, displayScale: .fit,
                                     smoothScaling: smoothScaling, scrollSensitivity: scrollSensitivity,
                                     inputEnabled: model.controlEnabled, onSessionDigit: nil, onInput: send)
                    .modifier(PersonalRemoteDropTarget(tools: model.tools, peerName: peerName))
            } else {
                Text("This monitor is unavailable. Waiting for its desktop image.")
                    .font(metrics.font(13)).foregroundColor(.secondary).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .background(PersonalWindowFitBridge())
        .appDialog(LF("Disconnect from %@?", peerName), isPresented: $confirmDisconnect, confirmation: true,
                   message: L("Reconnecting needs the password from the Windows computer again."),
                   buttons: [DialogButton(title: L("Disconnect"), role: .destructive) {
                       PersonalSessionWindows.shared.closeSession(model)
                   }, .cancel()])
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.releaseRemoteInput()
        }
    }

    private func remoteAction(_ title: String, symbol: String, _ action: @escaping () -> Void) -> some View {
        Button { model.releaseRemoteInput(); action() } label: {
            Label(L(title), systemImage: symbol).labelStyle(TitleAndIconLabelStyle())
        }
        .disabled(actionReason != nil)
        .help(actionReason ?? L(title))
    }
}
