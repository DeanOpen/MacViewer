import AppKit
import SwiftUI
import UltraViewerProtocol

/// Upstream's single long General page, split into tabs. Same settings and keys.
struct PersonalSettingsTabs: View {
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    @ObservedObject var model: ConnectionModel
    @ObservedObject var hosting: MacHostingModel
    @ObservedObject var updater: UpdateChecker
    @ObservedObject var agents: AgentBridge
    @Environment(\.personalMetrics) private var metrics
    @AppStorage(MacHostingModel.masterPasswordAutoAcceptKey) private var masterPasswordAutoAccept = false
    @AppStorage(MacHostingModel.autoAcceptAllKey) private var autoAcceptAll = false
    @State private var editingMasterPassword = false
    @State private var confirmMasterPasswordRemoval = false
    @AppStorage(ConnectionModel.rememberPartnersKey) private var rememberPartners = true
    @AppStorage("MacViewer.smoothScreen") private var smoothScreen = true
    @AppStorage("MacViewer.scrollSensitivity") private var scrollSensitivity = 1.0
    @AppStorage(AppLanguage.defaultsKey) private var language = AppLanguage.system.rawValue
    @AppStorage(UpdateChecker.automaticKey) private var checkForUpdates = true
    @AppStorage(SessionToolsModel.shareClipboardKey) private var shareClipboard = true
    @AppStorage(MacRegistrationProfile.displayNameKey) private var displayName = ""
    @AppStorage(ReceivedFilesFolder.key) private var receivedFolder = ""
    @AppStorage(FramedTCPTransport.skipCertificateCheckKey) private var skipCertificateCheck = false

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            remote.tabItem { Label("Remote screen", systemImage: "display") }
            chat.tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
            sharing.tabItem { Label("Share this Mac", systemImage: "laptopcomputer") }
            AgentSettingsView(agents: agents).tabItem { Label("AI Agents", systemImage: "sparkles") }
            about.tabItem { Label("About", systemImage: "info.circle") }
        }
        .font(metrics.font(13))
        .frame(width: metrics.size(600), height: metrics.size(520))
    }

    private func caption(_ text: String, warning: Bool = false) -> some View {
        Text(LocalizedStringKey(text)).font(metrics.font(11)).foregroundColor(warning ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: General

    private var general: some View {
        Form {
            PersonalSettingsSection()
            Section(header: Text("Language")) {
                Picker("App language", selection: $language) {
                    ForEach(AppLanguage.allCases) { option in Text(LocalizedStringKey(option.title)).tag(option.rawValue) }
                }
                caption("Language changes apply immediately.")
            }
            Section(header: Text("History")) {
                Toggle("Remember successfully connected partner IDs", isOn: $rememberPartners)
                    .onChange(of: rememberPartners) { enabled in if !enabled { model.clearRecentPartners() } }
                Button("Clear Recent Partners") { model.clearRecentPartners() }.disabled(model.recentPartners.isEmpty)
                Button("Delete old saved passwords", action: model.forgetSavedPasswords)
                caption("MacViewer no longer saves passwords. This removes any left in macOS Keychain from earlier versions.")
            }
            Section(header: Text("Received files")) {
                LabeledRow("Save to") {
                    Text(ReceivedFilesFolder.current().map { ($0.path as NSString).abbreviatingWithTildeInPath }
                         ?? L("Ask when the first file arrives"))
                        .lineLimit(1).truncationMode(.middle).foregroundColor(.secondary)
                }
                HStack {
                    Button("Choose Folder…") { _ = ReceivedFilesFolder.choose() }
                    if let folder = ReceivedFilesFolder.current() {
                        Button("Show in Finder") { NSWorkspace.shared.open(folder) }
                    }
                }
                caption("Files you save from chat go straight into this folder. Names are never overwritten.")
            }
            .id(receivedFolder)
        }
        .groupedForm()
    }

    // MARK: Remote screen

    private var remote: some View {
        Form {
            Section(header: Text("Remote screen")) {
                Toggle("Smooth image scaling", isOn: $smoothScreen)
                Slider(value: $scrollSensitivity, in: 0.25...2, step: 0.25) { Text("Scroll speed") }
                LabeledRow("Scroll speed", value: String(format: "%.2g×", scrollSensitivity))
                caption("The remote cursor and wallpaper are always off in this build.")
            }
            Section(header: Text("Clipboard")) {
                Toggle("Share clipboard with the other computer", isOn: $shareClipboard)
                caption("Text copied on either computer can be pasted on the other. Applies to new sessions.")
            }
            Section(header: Text("Connection security")) {
                Toggle("Skip the relay certificate check", isOn: $skipCertificateCheck)
                caption("Only turn this on if connecting fails with a certificate error. While it is on, someone on your network could pose as the UltraViewer relay and see or change the session.",
                        warning: skipCertificateCheck)
            }
        }
        .groupedForm()
    }

    // MARK: Chat

    private var chat: some View {
        Form {
            Section(header: Text("Quick replies")) { PersonalQuickRepliesEditor() }
        }
        .groupedForm()
    }

    // MARK: Share this Mac

    private var sharing: some View {
        Form {
            Section(header: Text("This Mac")) {
                if #available(macOS 12, *) {
                    TextField("Display name", text: $displayName, prompt: Text(MacRegistrationProfile.defaultDisplayName))
                } else {
                    TextField(MacRegistrationProfile.defaultDisplayName, text: $displayName)
                }
                Text(LF("English letters only (no accents), up to 20 characters. The other computer sees this Mac as “%@”. Applies to new connections.",
                        MacRegistrationProfile.loginWireName(displayName).isEmpty
                            ? MacRegistrationProfile.defaultDisplayName : MacRegistrationProfile.loginWireName(displayName)))
                    .font(metrics.font(11)).foregroundColor(.secondary)
            }
            Section(header: Text("Master password")) {
                LabeledRow("Master password", value: L(hosting.hasMasterPassword ? "On" : "Off"))
                HStack {
                    Button(hosting.hasMasterPassword ? "Change Master Password…" : "Set Master Password…") {
                        editingMasterPassword = true
                    }
                    if hosting.hasMasterPassword { Button("Remove") { confirmMasterPasswordRemoval = true } }
                }.disabled(!hosting.canResetPassword)
                Toggle("Allow master-password connections without asking", isOn: $masterPasswordAutoAccept)
                    .disabled(!hosting.hasMasterPassword)
                caption(hosting.canResetPassword
                        ? "A fixed password that works alongside this Mac’s changing password. Without asking, anyone who knows it can see and control this Mac while sharing is on."
                        : "End the current connection to change the master password.",
                        warning: masterPasswordAutoAccept && hosting.hasMasterPassword)
            }
            .sheet(isPresented: $editingMasterPassword) { MasterPasswordSheet(hosting: hosting) }
            .appDialog(L("Remove the master password?"), isPresented: $confirmMasterPasswordRemoval, confirmation: true,
                       message: L("Only this Mac’s changing password will work."),
                       buttons: [DialogButton(title: L("Remove"), action: { hosting.setMasterPassword(nil) }), .cancel()])
            Section(header: Text("Incoming connections")) {
                Toggle("Allow all connections without asking", isOn: $autoAcceptAll)
                caption("Skips the approval prompt. Anyone with this Mac’s ID and password can see and control it while sharing is on.",
                        warning: autoAcceptAll)
            }
        }
        .groupedForm()
    }

    // MARK: About

    private var about: some View {
        Form {
            Section(header: Text("About")) {
                LabeledRow("Application", value: "MacViewer \(Self.version)")
                LabeledRow("Author", value: MacViewerAbout.author)
                Link("github.com/DeanOpen/MacViewer", destination: MacViewerAbout.repository)
                Link("UltraViewer (ultraviewer.net)", destination: MacViewerAbout.ultraViewer)
                Toggle("Automatically check for updates", isOn: $checkForUpdates)
                Button(L("Check for Updates…")) { updater.check(userInitiated: true) }.disabled(updater.state == .checking)
                caption("An independent native Mac app for UltraViewer interoperability.")
            }
        }
        .groupedForm()
    }
}
