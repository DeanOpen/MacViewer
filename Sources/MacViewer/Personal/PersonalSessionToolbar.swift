import AppKit
import SwiftUI
import UltraViewerProtocol

/// Frequent controls stay named and visible; infrequent settings are explicitly expandable.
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
    @State private var showMoreOptions = false
    @State private var confirmRestart = false
    @State private var customQuality = 45.0
    @AppStorage(RemoteAudioPlayer.volumeKey) private var audioVolume = 1.0

    private var canControl: Bool { isConnected && allowsControl && controlEnabled }
    private var canCapture: Bool { isConnected && hasImage && !capture.isSaving }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            monitorControls
            row("Remote tools") {
                choice("Fit to window", selected: displayScale == .fit, enabled: isConnected) {
                    callbacks.releaseInput(); displayScale = .fit
                }
                action("Toggle Full Screen", enabled: isConnected) {
                    callbacks.releaseInput(); NSApp.keyWindow?.toggleFullScreen(nil)
                }
                Toggle("Control Remote Computer", isOn: $controlEnabled)
                    .disabled(!isConnected || !allowsControl)
                SessionToolsButton(tools: tools, peerName: peerName, onOpen: callbacks.releaseInput,
                                   toggleSidebar: callbacks.toggleChat)
                action("Send files…", enabled: tools.canTransferFiles, chooseFiles)
                Toggle("Share clipboard", isOn: Binding(
                    get: { tools.clipboardEnabled }, set: { tools.setClipboardEnabled($0) }))
                    .disabled(!tools.isActive || tools.isUpdatingClipboard)
                Button("Disconnect", action: callbacks.disconnect).foregroundColor(.red).disabled(!isConnected)
            }
            DisclosureGroup("More options", isExpanded: $showMoreOptions) {
                expandedTools.padding(.top, 6)
            }
            .onChange(of: showMoreOptions) { _ in callbacks.releaseInput() }
        }
        .font(.system(size: 11)).buttonStyle(.bordered).controlSize(.small)
        .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading).barBackground()
    }

    private var expandedTools: some View {
        VStack(alignment: .leading, spacing: 7) {
            row("Display") {
                choice("Actual size (100%)", selected: displayScale == .actualSize, enabled: isConnected) {
                    callbacks.releaseInput(); displayScale = .actualSize
                }
                Toggle("Smooth scaling", isOn: $smoothScaling)
                    .disabled(!isConnected)
                Toggle("Show remote cursor", isOn: Binding(
                    get: { callbacks.showRemoteCursor }, set: { callbacks.setShowRemoteCursor?($0) }))
                    .disabled(!isConnected || callbacks.setShowRemoteCursor == nil)
                Toggle("Show remote wallpaper", isOn: Binding(
                    get: { callbacks.wallpaperVisible }, set: { callbacks.setWallpaper?($0) }))
                    .disabled(!canControl || callbacks.setWallpaper == nil)
            }
            row("Keyboard & mouse") {
                Toggle("Send ⌘ shortcuts to the other computer", isOn: $forwardShortcuts)
                    .disabled(!isConnected)
                Toggle("Use ⌘ as Ctrl (Windows)", isOn: Binding(
                    get: { callbacks.swapCommandControl }, set: { callbacks.setSwapCommandControl?($0) }))
                    .disabled(!isConnected || callbacks.setSwapCommandControl == nil)
                action("Release pressed keys and buttons", enabled: canControl, callbacks.releaseInput)
            }
            row("Sharing & audio") {
                SessionClipboardButton(tools: tools)
                Toggle("Computer audio", isOn: Binding(
                    get: { callbacks.computerAudioEnabled }, set: { callbacks.setComputerAudioEnabled?($0) }))
                    .disabled(!isConnected || callbacks.isChangingAudio || callbacks.setComputerAudioEnabled == nil)
                HStack(spacing: 4) {
                    Text("Audio volume")
                    Slider(value: $audioVolume, in: 0...1, step: 0.05)
                        .accessibilityLabel("Audio volume")
                    Text("\(Int(audioVolume * 100))%").digitsMonospaced()
                }.disabled(!isConnected || !callbacks.computerAudioEnabled)
            }
            HStack(spacing: 10) {
                heading("Image quality")
                Picker("Image quality", selection: $imageQuality) {
                    ForEach(RemoteImageQuality.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 430)
                .disabled(!isConnected || callbacks.setImageQuality == nil)
                .onChange(of: imageQuality) { quality in
                    callbacks.releaseInput()
                    if quality != .custom { callbacks.setImageQuality?(quality) }
                }
                Text("Quality: \(Int(customQuality))").digitsMonospaced()
                Slider(value: $customQuality, in: 1...100, step: 1)
                    .frame(minWidth: 70).accessibilityLabel("Custom image quality")
                    .disabled(!isConnected || callbacks.setCustomImageQuality == nil)
                action("Apply", enabled: isConnected && callbacks.setCustomImageQuality != nil) {
                    callbacks.releaseInput(); imageQuality = .custom
                    callbacks.setCustomImageQuality?(Int(customQuality))
                }
            }
            row("Capture & recording") {
                action("Capture and annotate…", enabled: canCapture) {
                    withImage { capture.annotateScreenshot($0, peerName: peerName) }
                }
                action("Capture a region…", enabled: canCapture) {
                    withImage { capture.saveRegion($0, peerName: peerName) }
                }
                action("Save full screen as PNG…", enabled: canCapture) {
                    withImage { capture.saveScreenshot($0, peerName: peerName) }
                }
                action(capture.isRecording
                       ? LF("Stop recording (%@)", "\(capture.recordingSeconds / 60):\(String(format: "%02d", capture.recordingSeconds % 60))")
                       : "Record remote screen…",
                       enabled: capture.isRecording || (canCapture && !capture.isPreparingRecording && !capture.isFinishingRecording)) {
                    callbacks.releaseInput()
                    if capture.isRecording { Task { await capture.stopRecording() } }
                    else { withImage { capture.startRecording($0, peerName: peerName) } }
                }
                .foregroundColor(capture.isRecording ? .red : .primary)
                action("Open capture folder", enabled: true, capture.openCaptureFolder)
            }
            row("Remote actions") {
                action("Send Ctrl-Alt-Delete", enabled: canControl && callbacks.secureAttention != nil) {
                    callbacks.releaseInput(); callbacks.secureAttention?()
                }
                action("Lock remote screen", enabled: canControl && callbacks.lockScreen != nil) {
                    callbacks.releaseInput(); callbacks.lockScreen?()
                }
                action("Restart remote computer…", enabled: canControl && callbacks.restart != nil) {
                    callbacks.releaseInput(); confirmRestart = true
                }
                action("Switch control sides…", enabled: isConnected && callbacks.switchSides != nil) {
                    callbacks.releaseInput(); callbacks.switchSides?()
                }
            }
            if !isConnected {
                Text("Remote tools stay visible. Connect to a computer to use them.")
                    .foregroundColor(.secondary)
            } else if !allowsControl {
                Text("The other computer has not allowed keyboard and mouse control.")
                    .foregroundColor(.secondary)
            }
        }
        .font(.system(size: 11)).buttonStyle(.bordered).controlSize(.small)
        .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading).barBackground()
        .appDialog(LF("Restart %@?", peerName), isPresented: $confirmRestart, confirmation: true,
                   message: L("The remote session will disconnect. Unsaved work on that computer may be lost."),
                   buttons: [DialogButton(title: L("Restart remote computer"), role: .destructive) {
                       callbacks.restart?()
                   }, .cancel()])
        .appDialog(L("Capture failed"), isPresented: Binding(
            get: { capture.errorMessage != nil }, set: { if !$0 { capture.clearError() } }),
                   message: capture.errorMessage, buttons: [.cancel(L("OK"), action: capture.clearError)])
    }

    private var monitorControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            row("Remote monitors") {
                choice("All monitors", selected: callbacks.selectedMonitor == 0, enabled: isConnected) {
                    callbacks.selectMonitor?(0)
                }
                ForEach(callbacks.monitors) { monitor in
                    VStack(alignment: .leading, spacing: 4) {
                        choice(LF("Monitor %ld · %ld × %ld", monitor.index, monitor.width, monitor.height),
                           selected: callbacks.selectedMonitor == monitor.index, enabled: isConnected) {
                            callbacks.selectMonitor?(monitor.index)
                        }
                        action(LF("Open monitor %ld in a fit window", monitor.index),
                               enabled: isConnected && callbacks.openMonitorWindow != nil) {
                            callbacks.openMonitorWindow?(monitor.index)
                        }
                    }
                }
                action("Open monitors in separate windows",
                       enabled: isConnected && !callbacks.monitors.isEmpty && callbacks.openMonitorWindows != nil) {
                    callbacks.releaseInput(); callbacks.openMonitorWindows?()
                }
            }
            if callbacks.monitors.isEmpty {
                Text(isConnected
                     ? "The remote computer has not provided a monitor list. Separate monitor views require that information."
                     : "Connect to see the remote monitors. Each can open in its own fit window.")
                    .foregroundColor(.secondary).padding(.leading, 105)
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(LocalizedStringKey(title)).fontWeight(.semibold)
            .frame(width: 95, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            heading(title).padding(.top, 5)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 8, alignment: .leading)],
                      alignment: .leading, spacing: 5, content: content)
        }
    }

    private func action(_ title: String, enabled: Bool, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(L(title)).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .shapeBackground(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.45)
    }

    private func choice(_ title: String, selected: Bool, enabled: Bool, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 4) {
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(L(title)).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }.foregroundColor(selected ? .accentColor : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .shapeBackground(selected ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.05),
                                 in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.55)
        .accessibilityValue(selected ? L("Selected") : "")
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

/// Before connection, show a brief guide instead of a panel of disabled tools.
struct PersonalToolsPreview: View {
    @ObservedObject var model: ConnectionModel
    var body: some View {
        Text("After connecting, choose a remote monitor or open each monitor in its own fit window.")
            .font(.system(size: 12)).foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 10)
    }
}
