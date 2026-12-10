import AppKit
import SwiftUI
import UltraViewerProtocol

enum PersonalToolbarLayout {
    /// "All" (0) then each monitor, only when there is a choice to make.
    static func monitorSegments(_ monitors: [RemoteMonitor]) -> [Int] {
        monitors.count < 2 ? [] : [0] + monitors.map(\.index)
    }

    /// Wrap onto a second row only when one row would be cut off.
    static func usesTwoRows(ideal: CGFloat, available: CGFloat) -> Bool { available > 0 && ideal > available }

    static func splitTitle(openWindows: Int) -> String { L(openWindows > 0 ? "Merge" : "Split") }

    static func monitorsTitle(estimated: Bool) -> String {
        L(estimated ? "Monitors (estimated)" : "Monitors")
    }

    static func chatTitle(unread: Int) -> String {
        guard unread > 0 else { return L("Chat & Files") }
        return L("Chat & Files") + " (\(unread > 99 ? "99+" : String(unread)))"
    }
}

/// One row, TeamViewer style: monitors, then named menus, then control and Disconnect.
struct PersonalSessionToolbar: View {
    let peerName: String
    let isConnected: Bool
    let allowsControl: Bool
    @Binding var controlEnabled: Bool
    @Binding var displayScale: RemoteDisplayScale
    @Binding var smoothScaling: Bool
    @Binding var forwardShortcuts: Bool
    @Binding var imageQuality: RemoteImageQuality
    @ObservedObject var tools: SessionToolsModel
    @ObservedObject var capture: RemoteCaptureController
    let hasImage: Bool
    let currentImage: () -> CGImage?
    let callbacks: RemoteSessionToolbarCallbacks
    @Environment(\.personalMetrics) private var metrics
    @AppStorage(PersonalDisplayScale.pointSizedKey) private var pointSized = true
    @AppStorage(RemoteAudioPlayer.volumeKey) private var audioVolume = 1.0
    @State private var confirmRestart = false
    @State private var confirmDisconnect = false
    @State private var showCustomQuality = false
    @State private var customQuality = 45.0

    private var canControl: Bool { isConnected && allowsControl && controlEnabled }
    private var canCapture: Bool { isConnected && hasImage && !capture.isSaving }
    private var viewMode: PersonalViewMode { .current(scale: displayScale, pointSized: pointSized) }

    @State private var idealWidth: CGFloat = 0
    @State private var availableWidth: CGFloat = 0

    var body: some View {
        content
            .font(metrics.font(12)).buttonStyle(.borderless)
            .padding(.horizontal, metrics.size(10)).frame(minHeight: metrics.size(36))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { Color.clear.preference(key: AvailableWidthKey.self, value: $0.size.width) })
            .onPreferenceChange(AvailableWidthKey.self) { availableWidth = $0 }
            .barBackground()
        .sheet(isPresented: $showCustomQuality) { customQualitySheet }
        .appDialog(LF("Restart %@?", peerName), isPresented: $confirmRestart, confirmation: true,
                   message: L("The remote session will disconnect. Unsaved work on that computer may be lost."),
                   buttons: [DialogButton(title: L("Restart remote computer"), role: .destructive) { callbacks.restart?() },
                             .cancel()])
        .appDialog(LF("Disconnect from %@?", peerName), isPresented: $confirmDisconnect, confirmation: true,
                   message: L("Reconnecting needs the password from the Windows computer again."),
                   buttons: [DialogButton(title: L("Disconnect"), role: .destructive, action: callbacks.disconnect), .cancel()])
        .appDialog(L("Capture failed"), isPresented: Binding(
            get: { capture.errorMessage != nil }, set: { if !$0 { capture.clearError() } }),
                   message: capture.errorMessage, buttons: [.cancel(L("OK"), action: capture.clearError)])
    }

    @ViewBuilder
    private var content: some View {
        if !isConnected {
            HStack(spacing: metrics.size(10)) { connectingItems }
        } else if PersonalToolbarLayout.usesTwoRows(ideal: idealWidth + metrics.size(20), available: availableWidth) {
            VStack(alignment: .leading, spacing: metrics.size(4)) {
                HStack(spacing: metrics.size(10)) { leadingItems }
                HStack(spacing: metrics.size(10)) { Spacer(minLength: 0); trailingItems }
            }
            .padding(.vertical, metrics.size(4))
            .background(measuringRow)
        } else {
            HStack(spacing: metrics.size(10)) { leadingItems; Spacer(minLength: 8); trailingItems }
                .background(measuringRow)
        }
    }

    /// The single-row width, measured off screen.
    private var measuringRow: some View {
        HStack(spacing: metrics.size(10)) { leadingItems; trailingItems }
            .fixedSize().hidden().allowsHitTesting(false)
            .background(GeometryReader { Color.clear.preference(key: IdealWidthKey.self, value: $0.size.width) })
            .onPreferenceChange(IdealWidthKey.self) { idealWidth = $0 }
            .frame(width: 0, height: 0).clipped()
    }

    @ViewBuilder
    private var connectingItems: some View {
        Image(systemName: "pc").foregroundColor(.secondary)
        Text(peerName).fontWeight(.semibold).lineLimit(1)
        Spacer(minLength: 8)
        Button(action: callbacks.disconnect) { Label("Cancel", systemImage: "xmark") }
            .buttonStyle(.bordered).help("Stop connecting and close this tab")
    }

    @ViewBuilder
    private var leadingItems: some View {
        monitorSegment
        menu("View", symbol: "eye", build: buildViewMenu)
        menu("Actions", symbol: "bolt", build: buildActionsMenu)
        menu(PersonalToolbarLayout.chatTitle(unread: callbacks.unreadChat), symbol: "bubble.left.and.bubble.right",
             build: buildChatMenu)
        SessionClipboardButton(tools: tools)
        if let transfers = PersonalTransferSummary(transfers: Array(tools.transfers.values)) {
            Button { callbacks.releaseInput(); callbacks.toggleChat?() } label: {
                Text(transfers.title).digitsMonospaced()
                    .foregroundColor(transfers.needsAttention ? .white : .primary)
                    .padding(.horizontal, metrics.size(8)).frame(height: metrics.size(22))
                    .shapeBackground(transfers.needsAttention ? Color.orange : Color.primary.opacity(0.07),
                                     in: RoundedRectangle(cornerRadius: 6))
            }
            .help("Show file transfers in chat")
        }
    }

    @ViewBuilder
    private var trailingItems: some View {
        remoteAction("Ctrl-Alt-Del", symbol: "command", action: callbacks.secureAttention)
        remoteAction("Lock", symbol: "lock", action: callbacks.lockScreen)
        controlSwitch
        // Apart from Control, and confirmed: reconnecting needs the password again.
        Divider().frame(height: metrics.size(18))
        Button { callbacks.releaseInput(); confirmDisconnect = true } label: {
            Label("Disconnect", systemImage: "power").foregroundColor(.red)
                .padding(.horizontal, metrics.size(9)).frame(height: metrics.size(24))
                .shapeBackground(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        }
        .help("End the connection to this computer")
    }

    // MARK: Monitors

    @ViewBuilder
    private var monitorSegment: some View {
        let segments = PersonalToolbarLayout.monitorSegments(callbacks.monitors)
        if !segments.isEmpty {
            HStack(spacing: metrics.size(4)) {
                Image(systemName: "display.2").foregroundColor(.secondary)
                    .help(PersonalToolbarLayout.monitorsTitle(estimated: callbacks.monitorsEstimated)
                          + (callbacks.monitorsEstimated
                             ? "\n" + L("This computer did not report its monitors. MacViewer splits the desktop into equal parts.") : ""))
                    .accessibilityLabel(PersonalToolbarLayout.monitorsTitle(estimated: callbacks.monitorsEstimated))
                HStack(spacing: 1) {
                    ForEach(segments, id: \.self) { index in segment(index) }
                }
                .padding(2).shapeBackground(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                if callbacks.openMonitorWindowCount > 0, let merge = callbacks.closeMonitorWindows {
                    Button { callbacks.releaseInput(); merge() } label: {
                        Label(PersonalToolbarLayout.splitTitle(openWindows: callbacks.openMonitorWindowCount),
                              systemImage: "rectangle.on.rectangle.slash")
                    }
                    .help("Close the monitor windows and view this computer in one window again")
                } else if let open = callbacks.openMonitorWindows {
                    Button { callbacks.releaseInput(); open() } label: {
                        Label(PersonalToolbarLayout.splitTitle(openWindows: 0), systemImage: "rectangle.split.2x1")
                    }
                    .help("Open every remote monitor in its own window, fitted")
                }
            }
        }
    }

    private func segment(_ index: Int) -> some View {
        let selected = callbacks.selectedMonitor == index
        return Button { callbacks.selectMonitor?(index) } label: {
            Text(index == 0 ? L("All") : String(index))
                .fontWeight(selected ? .semibold : .regular)
                .foregroundColor(selected ? .white : .primary)
                .padding(.horizontal, metrics.size(9)).frame(minWidth: metrics.size(26), minHeight: metrics.size(22))
                .shapeBackground(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .help(index == 0 ? L("All monitors") : LF("Monitor %ld", index))
        .accessibilityValue(selected ? L("Selected") : "")
        .contextMenu {
            if index > 0, let open = callbacks.openMonitorWindow {
                Button(LF("Open monitor %ld in its own window", index)) { open(index) }
            }
        }
    }

    // MARK: Menus

    private func menu(_ title: String, symbol: String, build: @escaping (AppKitMenuBuilder) -> Void) -> some View {
        AppKitMenuButton(makeMenu: build) {
            Label(L(title), systemImage: symbol).labelStyle(TitleAndIconLabelStyle())
        }
        .fixedSize()
    }

    private func buildViewMenu(_ menu: AppKitMenuBuilder) {
        menu.picker("Display size", options: PersonalViewMode.allCases.map { (L($0.title), $0) }, selection: viewMode) { mode in
            callbacks.releaseInput()
            if mode != .fit { pointSized = mode == .actualSize }
            displayScale = mode == .fit ? .fit : .actualSize
        }
        menu.toggle("Smooth scaling", isOn: smoothScaling) { smoothScaling = $0 }
        if let open = callbacks.openMonitorWindow, callbacks.monitors.count > 1 {
            menu.separator()
            for monitor in callbacks.monitors {
                menu.button(LF("Open monitor %ld in its own window", monitor.index)) { open(monitor.index) }
            }
            if let arrange = callbacks.arrangeMonitorWindows {
                menu.button("Arrange monitor windows", enabled: callbacks.openMonitorWindowCount > 0, action: arrange)
            }
            if let merge = callbacks.closeMonitorWindows {
                menu.button("Close monitor windows", enabled: callbacks.openMonitorWindowCount > 0) {
                    callbacks.releaseInput(); merge()
                }
            }
        }
        menu.separator()
        menu.button("Fit window to the remote screen") {
            callbacks.releaseInput()
            if let window = NSApp.keyWindow { PersonalWindowFit.fill(window) }
        }
        menu.button("Toggle Full Screen") { callbacks.releaseInput(); NSApp.keyWindow?.toggleFullScreen(nil) }
        if let detach = callbacks.openInNewWindow {
            menu.button("Open this computer in a new window") { callbacks.releaseInput(); detach() }
        }
    }

    private func buildActionsMenu(_ menu: AppKitMenuBuilder) {
        if let action = callbacks.secureAttention {
            menu.button("Send Ctrl-Alt-Delete", enabled: canControl) { callbacks.releaseInput(); action() }
        }
        if let action = callbacks.lockScreen {
            menu.button("Lock remote screen", enabled: canControl) { callbacks.releaseInput(); action() }
        }
        if callbacks.restart != nil {
            menu.button("Restart remote computer…", enabled: canControl) { callbacks.releaseInput(); confirmRestart = true }
        }
        menu.button("Release pressed keys and buttons", enabled: controlEnabled, action: callbacks.releaseInput)
        menu.separator()
        menu.toggle("Send ⌘ shortcuts to the other computer", isOn: forwardShortcuts) { forwardShortcuts = $0 }
        if let set = callbacks.setSwapCommandControl {
            menu.toggle("Use ⌘ as Ctrl (Windows)", isOn: callbacks.swapCommandControl, action: set)
        }
        if let setQuality = callbacks.setImageQuality {
            menu.separator()
            menu.picker("Image quality", options: RemoteImageQuality.allCases.map { (L($0.title), $0) },
                        selection: imageQuality) { quality in
                imageQuality = quality
                if quality == .custom { callbacks.releaseInput(); showCustomQuality = true } else { setQuality(quality) }
            }
        }
        if let setAudio = callbacks.setComputerAudioEnabled {
            menu.separator()
            menu.toggle("Computer audio", isOn: callbacks.computerAudioEnabled,
                        enabled: !callbacks.isChangingAudio, action: setAudio)
            menu.picker("Audio volume", options: RemoteAudioPlayer.volumeLevels.map { ("\(Int($0 * 100))%", $0) },
                        selection: RemoteAudioPlayer.volumeLevel(audioVolume),
                        enabled: callbacks.computerAudioEnabled && !callbacks.isChangingAudio) { audioVolume = $0 }
        }
        if let switchSides = callbacks.switchSides {
            menu.separator()
            menu.button("Switch control sides…") { callbacks.releaseInput(); switchSides() }
        }
    }

    private func buildChatMenu(_ menu: AppKitMenuBuilder) {
        if let toggleChat = callbacks.toggleChat {
            menu.button("Show chat", enabled: tools.isActive) { callbacks.releaseInput(); toggleChat() }
        }
        menu.button("Send files…", enabled: tools.canTransferFiles, action: chooseFiles)
        menu.separator()
        menu.button("Capture and annotate…", enabled: canCapture) { withImage { capture.annotateScreenshot($0, peerName: peerName) } }
        menu.button("Capture a region…", enabled: canCapture) { withImage { capture.saveRegion($0, peerName: peerName) } }
        menu.button("Save full screen as PNG…", enabled: canCapture) { withImage { capture.saveScreenshot($0, peerName: peerName) } }
        if capture.isRecording {
            menu.button(LF("Stop recording (%@)", recordingTime)) { Task { await capture.stopRecording() } }
        } else if capture.isFinishingRecording {
            menu.label(L("Finishing recording…"))
        } else {
            menu.button("Record remote screen…", enabled: canCapture && !capture.isPreparingRecording) {
                withImage { capture.startRecording($0, peerName: peerName) }
            }
        }
        menu.button("Open capture folder", action: capture.openCaptureFolder)
    }

    private var recordingTime: String {
        "\(capture.recordingSeconds / 60):\(String(format: "%02d", capture.recordingSeconds % 60))"
    }

    // MARK: Control

    @ViewBuilder
    private func remoteAction(_ title: String, symbol: String, action: (() -> Void)?) -> some View {
        if let action {
            let reason = PersonalRemoteActions.disabledReason(isConnected: isConnected, allowsControl: allowsControl,
                                                              controlEnabled: controlEnabled)
            Button { callbacks.releaseInput(); action() } label: {
                Label(L(title), systemImage: symbol).labelStyle(TitleAndIconLabelStyle())
                    .padding(.horizontal, metrics.size(6)).frame(height: metrics.size(24))
                    .shapeBackground(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            .disabled(reason != nil)
            .help(reason ?? (title == "Lock" ? L("Lock the remote screen (⌃⌥⌘L)") : L("Send Ctrl-Alt-Delete (⌃⌥⌘⌫)")))
        }
    }

    private var controlSwitch: some View {
        Button { controlEnabled.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: controlEnabled ? "cursorarrow.motionlines" : "eye")
                Text(LocalizedStringKey(controlEnabled ? "Controlling" : "View only")).fontWeight(.medium)
            }
            .foregroundColor(controlEnabled ? .white : .primary)
            .padding(.horizontal, metrics.size(10)).frame(height: metrics.size(24))
            .shapeBackground(controlEnabled ? Color.accentColor : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .disabled(!allowsControl)
        .help(LocalizedStringKey(allowsControl
            ? (controlEnabled ? "Click to stop sending your keyboard and mouse" : "Click to control the other computer with your keyboard and mouse")
            : "The other computer has not allowed keyboard and mouse control."))
    }

    private var customQualitySheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Image quality").font(.title2.weight(.semibold))
            Text("Lower quality uses less bandwidth. Higher quality keeps more image detail.").foregroundColor(.secondary)
            Slider(value: $customQuality, in: 1...100, step: 1)
            HStack {
                Text("Quality: \(Int(customQuality))").digitsMonospaced()
                Spacer()
                Button("Cancel") { showCustomQuality = false }
                Button("Apply") { callbacks.setCustomImageQuality?(Int(customQuality)); showCustomQuality = false }
                    .prominentButton()
            }
        }.padding(24).frame(width: 380)
    }

    private func withImage(_ perform: (CGImage) -> Void) {
        guard let image = currentImage() else { return }
        callbacks.releaseInput(); perform(image)
    }

    private func chooseFiles() {
        callbacks.releaseInput()
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.prompt = L("Send")
        guard panel.runModal() == .OK else { return }
        tools.sendFiles(panel.urls)
    }
}

/// Skips re-rendering on every remote frame, which would close open menus.
extension PersonalSessionToolbar: @preconcurrency Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.peerName == rhs.peerName && lhs.isConnected == rhs.isConnected
            && lhs.allowsControl == rhs.allowsControl && lhs.controlEnabled == rhs.controlEnabled
            && lhs.displayScale == rhs.displayScale && lhs.smoothScaling == rhs.smoothScaling
            && lhs.forwardShortcuts == rhs.forwardShortcuts && lhs.imageQuality == rhs.imageQuality
            && lhs.tools === rhs.tools && lhs.capture === rhs.capture && lhs.hasImage == rhs.hasImage
            && lhs.callbacks.monitors == rhs.callbacks.monitors
            && lhs.callbacks.selectedMonitor == rhs.callbacks.selectedMonitor
            && lhs.callbacks.wallpaperVisible == rhs.callbacks.wallpaperVisible
            && lhs.callbacks.computerAudioEnabled == rhs.callbacks.computerAudioEnabled
            && lhs.callbacks.isChangingAudio == rhs.callbacks.isChangingAudio
            && lhs.callbacks.showRemoteCursor == rhs.callbacks.showRemoteCursor
            && lhs.callbacks.swapCommandControl == rhs.callbacks.swapCommandControl
            && lhs.callbacks.unreadChat == rhs.callbacks.unreadChat
            && lhs.callbacks.monitorsEstimated == rhs.callbacks.monitorsEstimated
            && lhs.callbacks.openMonitorWindowCount == rhs.callbacks.openMonitorWindowCount
            && (lhs.callbacks.openInNewWindow == nil) == (rhs.callbacks.openInNewWindow == nil)
    }
}

private struct AvailableWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct IdealWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
