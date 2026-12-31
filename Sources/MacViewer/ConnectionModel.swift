import AppKit
import Combine
import Foundation
import UltraViewerProtocol

@MainActor
protocol RemoteAudioPlayback: AnyObject {
    var onPlaybackError: ((Swift.Error) -> Void)? { get set }
    func setEnabled(_ enabled: Bool) throws
    func play(_ pcm: Data) throws
    func stop()
}

extension RemoteAudioPlayer: RemoteAudioPlayback {}

@MainActor
final class ConnectionModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case disconnected

        var title: String {
            switch self {
            case .idle: "Not connected"
            case .connecting: "Connecting"
            case .connected: "Connected"
            case .disconnected: "Disconnected"
            }
        }
    }

    static let rememberPartnersKey = "MacViewer.rememberPartners"
    static let rememberPasswordKey = "MacViewer.rememberPassword"
    static let computerAudioKey = "MacViewer.computerAudio"
    /// Persisted remote-cursor overlay preference; on when no value is stored.
    static let showRemoteCursorKey = "MacViewer.showRemoteCursor"
    static let localPointerKey = "MacViewer.localPointer"
    private static let recentPartnersKey = "MacViewer.recentPartners"
    private static let partnerNamesKey = "MacViewer.partnerNames"

    /// Per-partner ⌘ → Control mapping; on unless turned off for that computer.
    static func swapCommandControlKey(for partnerID: String) -> String {
        "MacViewer.swapCommandControl.\(partnerID)"
    }

    /// Per-partner monitor choice; 0 means "all monitors". Kept on this Mac only.
    static func selectedMonitorKey(for partnerID: String) -> String {
        "MacViewer.selectedMonitor.\(partnerID)"
    }

    @Published var partnerID = "" {
        didSet {
            guard Self.normalizeID(oldValue) != normalizedPartnerID, !isSessionActive else { return }
            fillSavedPassword()
        }
    }
    @Published var password = ""
    @Published private(set) var rememberPassword: Bool
    @Published private(set) var credentialMessage: String?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status = "Enter the ID and password from the Windows computer."
    @Published private(set) var errorMessage: String?
    @Published private(set) var remoteInfo: RemoteSessionInfo?
    // Frames and the remote cursor change many times per second. They are not
    // @Published: republishing them re-rendered the whole window on every
    // frame. The screen view reads them from `screenFeed` instead, and SwiftUI
    // only sees the sizes, which change rarely.
    private(set) var frame: RemoteScreenFrame? {
        didSet {
            let size = frame.map { CGSize(width: $0.image.width, height: $0.image.height) }
            if remoteScreenSize != size { remoteScreenSize = size }
        }
    }
    private(set) var displayedFrame: RemoteScreenFrame? {
        didSet {
            let size = displayedFrame.map { CGSize(width: $0.image.width, height: $0.image.height) }
            if displayedSize != size { displayedSize = size }
            screenFeed.show(displayedFrame?.image)
            // PERSONAL-HOOK: independent monitor windows share this decoded desktop.
            monitorWindows.refreshFrames()
        }
    }
    /// Pixel size of the whole remote desktop, or nil before the first frame.
    @Published private(set) var remoteScreenSize: CGSize?
    /// Pixel size of the shown monitor, or nil while no image is shown.
    @Published private(set) var displayedSize: CGSize?
    let screenFeed = RemoteScreenFeed()
    // PERSONAL-HOOK: presentation only; no extra relay or decoder.
    lazy var monitorWindows = PersonalMonitorWindows(model: self)
    // PERSONAL-HOOK: typed wrong-password signal for one-click reconnect.
    @Published private(set) var lastFailureIsWrongPassword = false
    // PERSONAL-HOOK: monitors guessed from the desktop size when the host sends none.
    @Published private(set) var monitorsAreEstimated = false
    @Published private(set) var selectedMonitor = 0
    /// Explains a selected monitor that cannot be cropped from the received
    /// desktop image. The whole desktop is shown (and input is not offset), so
    /// the UI must say this instead of silently claiming the monitor is active.
    @Published private(set) var monitorNotice: String?
    @Published private(set) var recentPartners: [String]
    /// Local nicknames for partner IDs; never sent to the other computer.
    @Published private(set) var partnerNames: [String: String]
    @Published private(set) var controlEnabled = false
    @Published private(set) var computerAudioEnabled = false
    @Published private(set) var isChangingAudio = false
    @Published private(set) var showRemoteCursor = true
    /// Draws the remote cursor shape at the local mouse position while in
    /// control, so the pointer does not wait for a frame round trip.
    @Published private(set) var localPointer = false
    /// Every screen view (main and per-monitor windows) needs the cursor shape.
    var drawsRemoteCursor: Bool { showRemoteCursor || localPointer }
    /// Latest round trip to the other computer, or nil before the first ping.
    @Published private(set) var pingMilliseconds: Int?
    /// Mac shortcuts reach the other computer with Control (⌘C → Ctrl+C).
    @Published private(set) var swapCommandControl = true
    /// Explains that this peer version cannot receive keyboard messages; the UI
    /// must not claim working typing while the encoder drops every key.
    @Published private(set) var keyboardNotice: String?
    private(set) var remoteCursor: RemoteCursorPresenter.Snapshot? {
        didSet { screenFeed.showCursor(remoteCursor) }
    }

    let adapter: any MacViewerSessionAdapter
    let tools = SessionToolsModel()
    private let defaults: UserDefaults
    private let credentials: any PartnerCredentialStore
    private let audioPlayer: any RemoteAudioPlayback
    private let cursorPresenter = RemoteCursorPresenter()
    private let inputBufferCapacity: Int
    private var pendingCredential: (identifier: String, password: String)?
    private var connectionTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var inputBuffer: RemoteInputBuffer?
    private var inputOverflow: Swift.Error?
    private var inputGeneration = UUID()
    private var generation = UUID()
    private var audioTask: Task<Void, Never>?
    private var audioRevision: UInt64 = 0
    private var desiredAudioEnabled = false
    /// Control was cut by a screen refresh (not a host revocation) and may be
    /// restored once the refreshed screen still allows input.
    private var controlWasEnabledBeforePermissionLoss = false
    private var restoreControlAfterRefresh = false

    init(adapter: any MacViewerSessionAdapter, defaults: UserDefaults = .standard,
         credentials: (any PartnerCredentialStore)? = nil,
         audioPlayer: (any RemoteAudioPlayback)? = nil, inputBufferCapacity: Int = 8192) {
        precondition(inputBufferCapacity > 0)
        self.adapter = adapter
        self.defaults = defaults
        self.credentials = credentials ?? KeychainPartnerCredentialStore()
        self.audioPlayer = audioPlayer ?? RemoteAudioPlayer(defaults: defaults)
        self.inputBufferCapacity = inputBufferCapacity
        defaults.register(defaults: [Self.rememberPartnersKey: true, Self.rememberPasswordKey: true,
                                      Self.showRemoteCursorKey: true,
                                      Self.localPointerKey: false])
        rememberPassword = defaults.bool(forKey: Self.rememberPasswordKey) && PersonalPrivacy.savesPasswords // PERSONAL-HOOK
        showRemoteCursor = defaults.bool(forKey: Self.showRemoteCursorKey) && PersonalPrivacy.showsRemoteCursor // PERSONAL-HOOK
        localPointer = defaults.bool(forKey: Self.localPointerKey)
        recentPartners = defaults.bool(forKey: Self.rememberPartnersKey)
            ? Array((defaults.stringArray(forKey: Self.recentPartnersKey) ?? []).prefix(PersonalComputerHistory.limit)) // PERSONAL-HOOK
            : []
        partnerNames = defaults.dictionary(forKey: Self.partnerNamesKey) as? [String: String] ?? [:]
        self.audioPlayer.onPlaybackError = { [weak self] error in self?.audioPlaybackFailed(error) }
    }

    var canConnect: Bool {
        phase != .connecting && phase != .connected && !normalizedPartnerID.isEmpty && !password.isEmpty
    }

    var isSessionActive: Bool { phase == .connecting || phase == .connected }

    private var normalizedPartnerID: String {
        Self.normalizeID(partnerID)
    }

    static let maximumPartnerIDDigits = 10

    private static func normalizeID(_ identifier: String) -> String {
        identifier.filter { !$0.isWhitespace && $0 != "-" }
    }

    func setRememberPassword(_ enabled: Bool) {
        let enabled = enabled && PersonalPrivacy.savesPasswords // PERSONAL-HOOK: never save passwords.
        rememberPassword = enabled
        defaults.set(enabled, forKey: Self.rememberPasswordKey)
        credentialMessage = nil
        if enabled, !isSessionActive, password.isEmpty { fillSavedPassword() }
    }

    // PERSONAL-HOOK: forget one computer's saved password from a Home tile.
    func forgetSavedPassword(forID identifier: String) { try? credentials.remove(forID: Self.normalizeID(identifier)) }

    func forgetSavedPasswords() {
        pendingCredential = nil
        do {
            try credentials.removeAll()
            if !isSessionActive { password = "" }
            credentialMessage = "Saved partner passwords were removed from Keychain."
        } catch { credentialMessage = "Saved passwords could not be removed: \(error.localizedDescription)" }
    }

    private func fillSavedPassword() {
        password = ""
        credentialMessage = nil
        let identifier = normalizedPartnerID
        guard rememberPassword, !identifier.isEmpty, identifier.utf8.count <= 64,
              identifier.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
        do { password = try credentials.password(forID: identifier) ?? "" }
        catch { credentialMessage = "Saved password unavailable: \(error.localizedDescription) Enter it manually." }
    }

    func connect() {
        guard !isSessionActive else { return }
        let identifier = normalizedPartnerID
        guard !identifier.isEmpty, identifier.count <= 64,
              identifier.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) && $0.isASCII }) else {
            errorMessage = NativeSessionError.invalidPartnerID.localizedDescription
            return
        }
        // UltraViewer IDs have 9 digits today. Allow one more for growth, and
        // catch an ID pasted twice before the ID server answers "code 11".
        guard identifier.drop(while: { $0 == "0" }).count <= Self.maximumPartnerIDDigits else {
            errorMessage = NativeSessionError.partnerIDTooLong.localizedDescription
            return
        }
        guard !password.isEmpty else {
            errorMessage = NativeSessionError.missingPassword.localizedDescription
            return
        }

        let suppliedPassword = password
        password = ""
        partnerID = identifier
        swapCommandControl = defaults.object(forKey: Self.swapCommandControlKey(for: identifier)) as? Bool ?? true
        errorMessage = nil
        credentialMessage = nil
        pingMilliseconds = nil
        remoteInfo = nil
        frame = nil
        displayedFrame = nil; selectedMonitor = 0
        monitorNotice = nil
        keyboardNotice = nil
        controlWasEnabledBeforePermissionLoss = false
        restoreControlAfterRefresh = false
        phase = .connecting
        status = "Connecting to \(identifier)…"
        lastFailureIsWrongPassword = false // PERSONAL-HOOK: typed wrong-password signal.
        monitorsAreEstimated = false // PERSONAL-HOOK: estimated monitors.
        let activeGeneration = UUID()
        generation = activeGeneration
        pendingCredential = (identifier, suppliedPassword)
        stopAudio()
        cursorPresenter.reset()
        remoteCursor = nil

        connectionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let events = try await adapter.connect(partnerID: identifier, password: suppliedPassword)
                try Task.checkCancellation()
                for try await event in events {
                    try Task.checkCancellation()
                    guard generation == activeGeneration else { return }
                    receive(event)
                    if phase == .disconnected { break }
                }
                guard generation == activeGeneration else { return }
                if phase == .connecting {
                    fail(NativeSessionError.endedBeforeAuthentication)
                } else if phase == .connected {
                    endSession(message: "The remote session ended.")
                }
            } catch is CancellationError {
                // Disconnect already updated visible state and invalidated this task.
            } catch {
                guard generation == activeGeneration else { return }
                fail(error)
                if case let UltraViewerRelaySession.Failure.verificationRequired(challenge) = error {
                    let failedGeneration = generation
                    SecurityCheckCenter.shared.present(challenge) { [weak self] in
                        // Retry only if nothing else happened in this tab meanwhile.
                        guard let self, generation == failedGeneration, !isSessionActive else { return }
                        partnerID = identifier; password = suppliedPassword
                        connect()
                    }
                }
            }
        }
    }

    func disconnect() {
        generation = UUID()
        connectionTask?.cancel()
        connectionTask = nil
        pendingCredential = nil
        stopInput()
        stopAudio()
        cursorPresenter.reset()
        remoteCursor = nil
        tools.deactivate()
        adapter.disconnect()
        phase = .disconnected
        pingMilliseconds = nil
        status = "You disconnected from the remote computer."
        frame = nil
        displayedFrame = nil
        selectedMonitor = 0
        monitorNotice = nil
        keyboardNotice = nil
        controlWasEnabledBeforePermissionLoss = false
        restoreControlAfterRefresh = false
        remoteInfo = nil
        password = ""
    }

    /// Disconnects and waits until the remote computer has been told.
    func shutdown() async {
        disconnect()
        await adapter.waitUntilClosed()
    }

    func setControlEnabled(_ enabled: Bool) {
        guard phase == .connected, remoteInfo?.allowsRemoteInput == true else { return }
        if enabled {
            // A failed queue cannot be reused. Wait for its ordered release to
            // finish; a later explicit toggle creates a fresh sender.
            if inputBuffer == nil { startInput(); errorMessage = nil }
            guard inputBuffer?.isFinished == false else { return }
        } else { enqueueInput(.releaseAll) }
        controlEnabled = enabled
        if enabled { setWallpaperVisible(false) } // PERSONAL-HOOK: remote wallpaper always off.
    }

    func send(_ input: RemoteInput) {
        guard phase == .connected, controlEnabled else { return }
        let translated: RemoteInput
        if let region = selectedRegion {
            switch input {
            case let .pointerMoved(x, y): translated = .pointerMoved(x: x + region.x, y: y + region.y)
            case let .pointerButton(button, pressed, x, y):
                translated = .pointerButton(button: button, pressed: pressed, x: x + region.x, y: y + region.y)
            case let .doubleClick(button, x, y):
                translated = .doubleClick(button: button, x: x + region.x, y: y + region.y)
            default: translated = input
            }
        } else { translated = input }
        sendCanvasInput(translated)
    }

    // PERSONAL-HOOK: detached monitors already translate into canvas pixels.
    func sendCanvasInput(_ input: RemoteInput) {
        guard phase == .connected, controlEnabled else { return }
        let mapped = swapCommandControl ? input.sendingCommandAsControl() : input
        if heldForPaste != nil { heldForPaste?.append(mapped); return }
        if mapped.isPastePress, tools.mayHaveUnsentClipboard {
            // The clipboard poll runs every 0.5 s and the keys go at once, so a
            // quick copy-then-paste could paste the old text on Windows. Send
            // the new text first and hold this and later input until it is out.
            heldForPaste = [mapped]
            let hold = UUID()
            pasteHold = hold
            Task { [weak self] in
                await self?.tools.pollClipboardOnce()
                self?.releaseHeldPaste(hold)
            }
            // A stalled send must not freeze the keyboard: paste anyway.
            Task { [weak self] in
                try? await Task.sleep(seconds: 1)
                self?.releaseHeldPaste(hold)
            }
            return
        }
        enqueueInput(mapped)
    }

    func setSwapCommandControl(_ enabled: Bool) {
        guard enabled != swapCommandControl else { return }
        // Release keys held under the old mapping before it changes.
        if phase == .connected, controlEnabled { enqueueInput(.releaseAll) }
        swapCommandControl = enabled
        defaults.set(enabled, forKey: Self.swapCommandControlKey(for: normalizedPartnerID))
    }

    func selectMonitor(_ index: Int) {
        releaseRemoteInput()
        selectedMonitor = index
        rememberMonitorSelection()
        updateDisplayedFrame()
    }

    /// Cycles [all monitors, M1, M2, …] to the next monitor. Selection is a local
    /// crop change: held input is released, the choice is remembered per partner.
    func selectNextMonitor() { cycleMonitor(forward: true) }

    /// Cycles [all monitors, M1, M2, …] to the previous monitor.
    func selectPreviousMonitor() { cycleMonitor(forward: false) }

    private func cycleMonitor(forward: Bool) {
        guard phase == .connected, let monitors = remoteInfo?.monitors, monitors.count > 1 else { return }
        selectMonitor(RemoteMonitorCycle.next(current: selectedMonitor, monitors: monitors, forward: forward))
    }

    /// Keeps the last explicit choice for this partner, including "all monitors".
    private func rememberMonitorSelection() {
        guard let identifier = remoteInfo?.partnerID ?? (isSessionActive ? normalizedPartnerID : nil),
              !identifier.isEmpty else { return }
        defaults.set(selectedMonitor, forKey: Self.selectedMonitorKey(for: identifier))
    }

    /// The saved choice only applies while that monitor still exists.
    private func savedMonitorSelection(for info: RemoteSessionInfo) -> Int {
        let index = defaults.integer(forKey: Self.selectedMonitorKey(for: info.partnerID))
        return index != 0 && info.monitors.contains(where: { $0.index == index }) ? index : 0
    }

    func performRemoteAction(_ action: RemoteControlCommands.Action) {
        sendCommands([RemoteControlCommands.action(action)], requiresControl: true)
    }

    func setImageQuality(_ quality: RemoteImageQuality) {
        let preset: RemoteControlCommands.QualityPreset
        switch quality {
        case .automatic: preset = .automatic
        case .speed: preset = .speed
        case .quality: preset = .quality
        case .custom: return
        }
        sendCommands(RemoteControlCommands.qualityPreset(preset), requiresControl: false)
    }

    func setCustomImageQuality(_ value: Int) {
        guard let quality = Int32(exactly: value) else { return }
        sendCommands([RemoteControlCommands.rgb555ColorMode, RemoteControlCommands.quality(quality)],
                     requiresControl: false)
    }

    func setShowRemoteCursor(_ enabled: Bool) {
        let enabled = enabled && PersonalPrivacy.showsRemoteCursor // PERSONAL-HOOK: remote cursor always off.
        showRemoteCursor = enabled
        defaults.set(enabled, forKey: Self.showRemoteCursorKey)
        updateRemoteCursor()
        sendCommands([RemoteControlCommands.cursorPositions(enabled: enabled || localPointer)], requiresControl: false)
    }

    func setLocalPointer(_ enabled: Bool) {
        localPointer = enabled
        defaults.set(enabled, forKey: Self.localPointerKey)
        updateRemoteCursor()
        sendCommands([RemoteControlCommands.cursorPositions(enabled: showRemoteCursor || enabled)], requiresControl: false)
    }

    func setComputerAudioEnabled(_ enabled: Bool) {
        guard phase == .connected else { return }
        defaults.set(enabled, forKey: Self.computerAudioKey)
        requestAudio(enabled, clearError: true)
    }

    private func requestAudio(_ enabled: Bool, clearError: Bool) {
        guard phase == .connected else { return }
        if clearError { errorMessage = nil }
        desiredAudioEnabled = enabled
        audioRevision &+= 1
        isChangingAudio = true
        if !enabled { audioPlayer.stop(); computerAudioEnabled = false }
        guard audioTask == nil else { return }
        let token = generation
        audioTask = Task { [weak self] in await self?.runAudioRequests(generation: token) }
    }

    private func runAudioRequests(generation token: UUID) async {
        while generation == token, phase == .connected {
            let revision = audioRevision
            let wanted = desiredAudioEnabled
            do {
                try await adapter.setComputerAudioEnabled(wanted)
                guard generation == token, phase == .connected else { return }
                guard audioRevision == revision else { continue }
                try audioPlayer.setEnabled(wanted)
                computerAudioEnabled = wanted
                isChangingAudio = false
                audioTask = nil
                return
            } catch {
                guard generation == token, phase == .connected else { return }
                guard audioRevision == revision else { continue }
                audioPlayer.stop()
                computerAudioEnabled = false
                errorMessage = "Computer audio stopped: \(error.localizedDescription)"
                if wanted {
                    defaults.set(false, forKey: Self.computerAudioKey)
                    // One serialized disable after a failed enable also covers
                    // a local output-device failure after the wire enable sent.
                    desiredAudioEnabled = false
                    audioRevision &+= 1
                    continue
                }
                isChangingAudio = false
                audioTask = nil
                return
            }
        }
    }

    private func audioPlaybackFailed(_ error: Swift.Error) {
        guard phase == .connected else { return }
        audioPlayer.stop()
        computerAudioEnabled = false
        errorMessage = "Computer audio stopped: \(error.localizedDescription)"
        defaults.set(false, forKey: Self.computerAudioKey)
        requestAudio(false, clearError: false)
    }

    private func stopAudio() {
        audioRevision &+= 1
        desiredAudioEnabled = false
        audioTask?.cancel()
        audioTask = nil
        isChangingAudio = false
        computerAudioEnabled = false
        audioPlayer.stop()
    }

    func setWallpaperVisible(_ visible: Bool) {
        let visible = visible && PersonalPrivacy.showsRemoteWallpaper // PERSONAL-HOOK: remote wallpaper always off.
        sendCommands([RemoteControlCommands.wallpaper(visible: visible)], requiresControl: true)
    }

    func sendCommands(_ messages: [RemoteControlCommands.Message], requiresControl: Bool) {
        guard phase == .connected, !requiresControl || controlEnabled else { return }
        let token = generation
        Task { [weak self] in
            guard let self else { return }
            do {
                for message in messages {
                    guard generation == token, phase == .connected,
                          !requiresControl || controlEnabled else { return }
                    try await adapter.sendCommand(message, requiresControl: requiresControl)
                }
            } catch {
                if generation == token { errorMessage = "The remote action could not be completed: \(error.localizedDescription)" }
            }
        }
    }

    private var selectedRegion: ScreenRegion? {
        guard let image = frame?.image, let info = remoteInfo,
              let monitor = info.monitors.first(where: { $0.index == selectedMonitor }) else { return nil }
        return try? monitor.region(virtualLeft: info.virtualLeft, virtualTop: info.virtualTop,
                                  canvasWidth: image.width, canvasHeight: image.height)
    }

    private func updateDisplayedFrame() {
        guard let image = frame?.image else {
            setMonitorNotice(nil)
            displayedFrame = nil; updateRemoteCursor(); return
        }
        let region = selectedRegion
        if selectedMonitor != 0, region == nil, remoteInfo?.monitors.isEmpty == false {
            setMonitorNotice(LF("Monitor %ld does not fit the received desktop image, so all monitors are shown. Refresh the screen or reconnect, or select All monitors.",
                                selectedMonitor))
        } else {
            setMonitorNotice(nil)
        }
        if let region,
           let cropped = image.cropping(to: CGRect(x: region.x, y: region.y, width: region.width, height: region.height)) {
            displayedFrame = RemoteScreenFrame(image: cropped)
        } else { displayedFrame = frame }
        updateRemoteCursor()
    }

    /// Assign only on change: an @Published write on every frame would rebuild
    /// the whole session window while the notice is showing.
    private func setMonitorNotice(_ notice: String?) {
        if monitorNotice != notice { monitorNotice = notice }
    }

    /// Tells the user when this peer version cannot receive keyboard messages.
    private func updateKeyboardNotice(for info: RemoteSessionInfo) {
        let notice: String? = info.keyboardSupported ? nil
            : LF("Keyboard input is unavailable with this Windows UltraViewer version. Mouse and clipboard still work; update UltraViewer on the Windows computer to type.")
        if keyboardNotice != notice { keyboardNotice = notice }
    }

    private func updateRemoteCursor() {
        // PERSONAL-HOOK: each monitor projects the original cursor independently.
        monitorWindows.refreshCursor(cursorPresenter.snapshot)
        guard drawsRemoteCursor, phase == .connected, displayedFrame != nil, let info = remoteInfo else {
            remoteCursor = nil
            return
        }
        let snapshot = cursorPresenter.snapshot
        let region = selectedRegion
        let position = snapshot.position.map {
            CGPoint(x: $0.x - CGFloat(info.virtualLeft) - CGFloat(region?.x ?? 0),
                    y: $0.y - CGFloat(info.virtualTop) - CGFloat(region?.y ?? 0))
        }
        remoteCursor = .init(image: snapshot.image, hotSpot: snapshot.hotSpot,
                             position: position, isFallback: snapshot.isFallback)
    }

    func releaseRemoteInput() {
        guard phase == .connected else { return }
        enqueueInput(.releaseAll)
    }

    func selectRecent(_ identifier: String) {
        guard !isSessionActive else { return }
        let previous = normalizedPartnerID
        partnerID = identifier
        if previous == normalizedPartnerID { fillSavedPassword() }
        errorMessage = nil
    }

    func removeRecent(_ identifier: String) {
        recentPartners.removeAll { $0 == identifier }
        defaults.set(recentPartners, forKey: Self.recentPartnersKey)
        renamePartner(identifier, to: "")
    }

    func clearRecentPartners() {
        recentPartners = []
        defaults.removeObject(forKey: Self.recentPartnersKey)
        partnerNames = [:]
        defaults.removeObject(forKey: Self.partnerNamesKey)
    }

    /// Re-reads history and nicknames that another session's model changed.
    func reloadHistory() {
        recentPartners = defaults.bool(forKey: Self.rememberPartnersKey)
            ? Array((defaults.stringArray(forKey: Self.recentPartnersKey) ?? []).prefix(PersonalComputerHistory.limit)) // PERSONAL-HOOK
            : []
        partnerNames = defaults.dictionary(forKey: Self.partnerNamesKey) as? [String: String] ?? [:]
    }

    /// The ID this model connects to, without spaces or dashes.
    var normalizedTarget: String { normalizedPartnerID }

    func partnerName(_ identifier: String) -> String? {
        partnerNames[Self.normalizeID(identifier)]
    }

    /// An empty name removes the nickname.
    func renamePartner(_ identifier: String, to name: String) {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(50))
        partnerNames[Self.normalizeID(identifier)] = trimmed.isEmpty ? nil : trimmed
        defaults.set(partnerNames, forKey: Self.partnerNamesKey)
    }

    private func receive(_ event: RemoteSessionEvent) {
        switch event {
        case let .status(message):
            status = message
        case let .connected(info):
            guard phase == .connecting else { return }
            remoteInfo = info
            phase = .connected
            status = "Connected to \(info.displayName ?? info.partnerID)."
            selectedMonitor = savedMonitorSelection(for: info)
            monitorNotice = nil
            controlWasEnabledBeforePermissionLoss = false
            restoreControlAfterRefresh = false
            updateKeyboardNotice(for: info)
            rememberPartner(info.partnerID)
            if defaults.bool(forKey: Self.computerAudioKey) { requestAudio(true, clearError: false) }
            if let pending = pendingCredential {
                pendingCredential = nil
                if rememberPassword, Self.normalizeID(info.partnerID) == pending.identifier {
                    do { try credentials.store(password: pending.password, forID: pending.identifier) }
                    catch { credentialMessage = "Connected, but the password could not be saved: \(error.localizedDescription)" }
                }
            }
            startInput()
            // Start in control when the partner allows it; View only stays one click away.
            if info.allowsRemoteInput { controlEnabled = true }
            if controlEnabled { setWallpaperVisible(false) } // PERSONAL-HOOK: remote wallpaper always off.
            sendCommands([RemoteControlCommands.cursorPositions(enabled: drawsRemoteCursor)], requiresControl: false)
            let token = generation
            tools.activate(sendChat: { [weak self] text in
                guard let self, generation == token, phase == .connected else { throw CancellationError() }
                try await adapter.sendChat(text)
            }, sendClipboard: { [weak self] text in
                guard let self, generation == token, phase == .connected else { throw CancellationError() }
                try await adapter.sendClipboard(text)
            }, setSharing: { [weak self] enabled in
                guard let self, generation == token, phase == .connected else { throw CancellationError() }
                try await adapter.setClipboardSharing(enabled)
            }, sendTyping: { [weak self] typing in
                guard let self, generation == token, phase == .connected else { throw CancellationError() }
                try await adapter.sendTyping(typing)
            }, files: SessionFileActions(send: { [weak self] url in
                guard let self, generation == token, phase == .connected else { throw CancellationError() }
                return try await adapter.sendFile(url)
            }, accept: { [weak self] id, destination in
                guard let self, generation == token, phase == .connected else { throw CancellationError() }
                try await adapter.acceptFile(id, to: destination)
            }, cancel: { [weak self] id in
                guard let self, generation == token else { return }
                try await adapter.cancelFile(id)
            }))
        case let .frame(newFrame):
            guard phase == .connected else { return }
            frame = newFrame
            // PERSONAL-HOOK: estimate monitors when the host sends no monitor list.
            if let info = remoteInfo, let estimate = PersonalEstimatedMonitors.update(
                info, image: newFrame.image, wasEstimated: monitorsAreEstimated) {
                remoteInfo = estimate.info
                monitorsAreEstimated = estimate.isEstimated
                selectedMonitor = savedMonitorSelection(for: estimate.info)
            }
            updateDisplayedFrame()
        case let .screenGeometryChanged(info):
            guard phase == .connected else { return }
            if !info.monitors.isEmpty { monitorsAreEstimated = false } // PERSONAL-HOOK: the host's list wins.
            let previous = remoteInfo
            var merged = info
            // A re-init that omits part 8 (monitor metadata) is not evidence that
            // the host has no monitors. Keep the last list and origin so the
            // user's selected monitor keeps cropping instead of silently
            // jumping back to the whole desktop.
            if merged.monitors.isEmpty, let previous, !previous.monitors.isEmpty {
                merged.monitors = previous.monitors
                merged.virtualLeft = previous.virtualLeft
                merged.virtualTop = previous.virtualTop
            }
            remoteInfo = merged
            if !merged.monitors.isEmpty,
               !merged.monitors.contains(where: { $0.index == selectedMonitor }) {
                selectedMonitor = 0
            }
            // A screen refresh re-initialises the screen while the peer still
            // allows input; remember that so control can come back afterwards.
            if !controlEnabled, controlWasEnabledBeforePermissionLoss,
               merged.allowsRemoteInput {
                restoreControlAfterRefresh = true
            }
            updateKeyboardNotice(for: merged)
            updateDisplayedFrame()
        case let .inputPermissionChanged(allowed):
            guard phase == .connected else { return }
            let wasAllowed = remoteInfo?.allowsRemoteInput == true
            if !allowed {
                if controlEnabled { controlWasEnabledBeforePermissionLoss = true }
                enqueueInput(.releaseAll)
                controlEnabled = false
            }
            if var info = remoteInfo {
                info.allowsRemoteInput = allowed
                remoteInfo = info
            }
            if allowed {
                if restoreControlAfterRefresh, controlWasEnabledBeforePermissionLoss,
                   remoteInfo?.allowsRemoteInput == true {
                    // The refresh finished and the peer still allows input: put
                    // the Control toggle back where the user left it.
                    restoreControlAfterRefresh = false
                    controlWasEnabledBeforePermissionLoss = false
                    if inputBuffer == nil || inputBuffer?.isFinished == true { startInput() }
                    controlEnabled = true
                    errorMessage = nil
                } else if !wasAllowed {
                    // A real host revocation/re-grant is never auto-restored; the
                    // user must switch Control back on explicitly.
                    controlWasEnabledBeforePermissionLoss = false
                    restoreControlAfterRefresh = false
                    // A screen refresh may have suspended an in-flight input write.
                    // Restore an ordered release even if resetting the old queue
                    // discarded one behind a successfully completed held key.
                    startInput(releasingHeldInput: true)
                    errorMessage = nil
                }
            }
        case let .disconnected(reason):
            endSession(message: reason ?? "The remote computer disconnected.")
        case let .fileOffer(id, name, size): tools.receiveFileOffer(id: id, name: name, size: size)
        case let .fileProgress(id, bytes): tools.fileProgress(id, bytes: bytes)
        case let .fileCompleted(id): tools.fileCompleted(id)
        case let .fileCanceled(id): tools.fileCanceled(id)
        case let .fileFailed(id, reason): tools.fileFailed(id, reason: reason)
        case let .chat(text): tools.receiveChat(text)
        case let .typing(typing): tools.receiveTyping(typing)
        case let .clipboard(text): tools.receiveClipboard(text)
        case let .computerAudio(pcm):
            guard phase == .connected, computerAudioEnabled else { return }
            do { try audioPlayer.play(pcm) }
            catch { audioPlaybackFailed(error) }
        case let .latency(milliseconds):
            guard phase == .connected else { return }
            pingMilliseconds = Int(milliseconds.rounded())
        case let .cursor(message):
            guard phase == .connected else { return }
            if let hash = cursorPresenter.consume(message) {
                let request = RemoteControlCommands.Message(payload: CursorMessage.shapeRequest(hash: hash), formatFlag: false)
                sendCommands([request], requiresControl: false)
            }
            updateRemoteCursor()
        }
    }

    private func rememberPartner(_ identifier: String) {
        guard defaults.bool(forKey: Self.rememberPartnersKey) else { return }
        recentPartners.removeAll { $0 == identifier }
        recentPartners.insert(identifier, at: 0)
        recentPartners = Array(recentPartners.prefix(PersonalComputerHistory.limit)) // PERSONAL-HOOK: keep 30
        defaults.set(recentPartners, forKey: Self.recentPartnersKey)
    }

    private func fail(_ error: Error) {
        let hadConnected = phase == .connected
        generation = UUID()
        connectionTask?.cancel(); connectionTask = nil
        pendingCredential = nil
        stopInput()
        stopAudio()
        cursorPresenter.reset(); remoteCursor = nil
        tools.deactivate()
        adapter.disconnect()
        pingMilliseconds = nil
        phase = .disconnected
        status = hadConnected ? "The remote session ended with an error." : "The connection could not be established."
        errorMessage = connectionErrorText(error)
        // PERSONAL-HOOK: typed wrong-password signal.
        if case UltraViewerRelaySession.Failure.wrongPassword = error { lastFailureIsWrongPassword = true }
        frame = nil
        displayedFrame = nil; selectedMonitor = 0
        monitorNotice = nil
        keyboardNotice = nil
        controlWasEnabledBeforePermissionLoss = false
        restoreControlAfterRefresh = false
        remoteInfo = nil
    }

    private func endSession(message: String) {
        generation = UUID()
        connectionTask?.cancel(); connectionTask = nil
        pendingCredential = nil
        stopInput()
        stopAudio()
        cursorPresenter.reset(); remoteCursor = nil
        tools.deactivate()
        adapter.disconnect()
        phase = .disconnected
        status = message
        frame = nil
        displayedFrame = nil; selectedMonitor = 0
        monitorNotice = nil
        keyboardNotice = nil
        controlWasEnabledBeforePermissionLoss = false
        restoreControlAfterRefresh = false
        remoteInfo = nil
    }

    private func startInput(releasingHeldInput: Bool = false) {
        stopInput()
        let buffer = RemoteInputBuffer(capacity: inputBufferCapacity)
        inputBuffer = buffer
        inputOverflow = nil
        if releasingHeldInput { enqueueInput(.releaseAll) }
        let activeGeneration = generation
        let activeInputGeneration = inputGeneration
        inputTask = Task { [weak self] in
            guard let self else { return }
            do {
                for await _ in buffer.stream {
                    while let input = buffer.popNext() {
                        try Task.checkCancellation()
                        guard generation == activeGeneration, inputGeneration == activeInputGeneration,
                              phase == .connected else { return }
                        if input != .releaseAll && !controlEnabled { continue }
                        try await adapter.send(input)
                    }
                }
                if let error = inputOverflow {
                    await failInput(error, buffer: buffer, generation: activeGeneration, inputGeneration: activeInputGeneration)
                }
            } catch is CancellationError {
            } catch {
                await failInput(error, buffer: buffer, generation: activeGeneration, inputGeneration: activeInputGeneration)
            }
        }
    }

    /// Input waiting for a just-copied clipboard to be sent before a paste.
    private var heldForPaste: [RemoteInput]?
    /// Identifies the current hold, so an older paste's timer cannot release it.
    private var pasteHold: UUID?

    private func releaseHeldPaste(_ hold: UUID) {
        guard pasteHold == hold, let held = heldForPaste else { return }
        heldForPaste = nil
        pasteHold = nil
        guard phase == .connected else { return }
        for input in held { enqueueInput(input) }
    }

    private func enqueueInput(_ input: RemoteInput) {
        // A release must follow the held paste, never overtake it: otherwise
        // the paste keys arrive after the release and stay down on Windows.
        if heldForPaste != nil {
            heldForPaste?.append(input)
            return
        }
        guard let buffer = inputBuffer, !buffer.isFinished else { return }
        do { try buffer.enqueue(input) }
        catch {
            // Keep the existing sender responsible for release after its
            // in-flight write completes. Do not reorder a concurrent release.
            inputOverflow = error
            controlEnabled = false
            buffer.finish()
            errorMessage = "Remote input stopped because its queue filled. Enable control again to retry."
        }
    }

    private func failInput(_ error: Swift.Error, buffer: RemoteInputBuffer,
                           generation token: UUID, inputGeneration inputToken: UUID) async {
        guard generation == token, inputGeneration == inputToken, phase == .connected else { return }
        controlEnabled = false
        buffer.finish()
        if inputOverflow == nil, remoteInfo?.allowsRemoteInput == true {
            errorMessage = "Remote input stopped: \(error.localizedDescription)"
        }
        try? await adapter.send(.releaseAll)
        guard generation == token, inputGeneration == inputToken else { return }
        inputBuffer = nil
        inputTask = nil
        inputOverflow = nil
    }

    private func stopInput() {
        // Adapters must release remote held input as part of disconnect as well.
        controlEnabled = false
        inputGeneration = UUID()
        inputBuffer?.finish()
        inputBuffer = nil
        inputOverflow = nil
        heldForPaste = nil
        pasteHold = nil
        inputTask?.cancel()
        inputTask = nil
    }
}

/// Pure monitor cycle used by the View-menu shortcuts and the ⌃⌥⌘1…9 hook.
/// Order is [all monitors (0), M1, M2, …]; a single/no monitor stays on all, an
/// unknown current value falls back to all.
enum RemoteMonitorCycle {
    static func next(current: Int, monitors: [RemoteMonitor], forward: Bool) -> Int {
        // A single (or absent) monitor has nothing to switch between.
        guard monitors.count > 1 else { return 0 }
        let options = [0] + monitors.map(\.index)
        guard let position = options.firstIndex(of: current) else { return 0 }
        let offset = forward ? 1 : options.count - 1
        return options[(position + offset) % options.count]
    }
}
