import AppKit
import SwiftUI

extension PersonalReconnect {
    private static var instance: PersonalReconnect?

    /// MacViewer has one SessionsModel; Home and the menu bar share its reconnect state.
    static func shared(_ sessions: SessionsModel) -> PersonalReconnect {
        if let instance, instance.sessions === sessions { return instance }
        let created = PersonalReconnect(sessions: sessions)
        instance = created
        return created
    }
}

enum PersonalHomeLayout {
    /// Connect row (~640 pt) plus the sharing column (330 pt) and gaps, at this scale.
    static func stacksHostingCard(width: CGFloat, scale: CGFloat) -> Bool { width < 1040 * scale }

    /// Paused sharing shrinks to a strip so familiar computers get the width.
    static func collapsesSharing(phase: MacHostingModel.Phase, expanded: Bool) -> Bool { phase == .off && !expanded }
}

/// Home that fills the window: connect row on top, familiar computers as the
/// main grid, sharing this Mac in a side column.
struct PersonalHome: View {
    static let focusIDNotification = Notification.Name("MacViewer.personal.focusPartnerID")

    @ObservedObject var sessions: SessionsModel
    @ObservedObject var model: ConnectionModel
    @ObservedObject var reconnect: PersonalReconnect
    let hostingCard: AnyView
    var sharingPhase: MacHostingModel.Phase = .off
    var startSharing: () -> Void = {}
    @Environment(\.personalMetrics) private var metrics
    @State private var focus: Field?
    @State private var renaming: String?
    @State private var nameDraft = ""
    @State private var sharingExpanded = false
    @State private var search = ""
    @State private var confirmClear = false
    @State private var idFieldFocused = false
    @State private var dropdownOpen = false
    @State private var dropdownHover: String?
    private enum Field { case partner, password }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                if PersonalHomeLayout.collapsesSharing(phase: sharingPhase, expanded: sharingExpanded) {
                    VStack(alignment: .leading, spacing: metrics.size(20)) {
                        connectRow
                        sharingStrip
                        computers
                    }
                    .padding(metrics.size(24))
                } else if PersonalHomeLayout.stacksHostingCard(width: geometry.size.width, scale: metrics.scale) {
                    VStack(alignment: .leading, spacing: metrics.size(24)) {
                        connectRow
                        computers
                        hostingCard.frame(maxWidth: metrics.size(520)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(metrics.size(24))
                } else {
                    HStack(alignment: .top, spacing: metrics.size(20)) {
                        VStack(alignment: .leading, spacing: metrics.size(24)) {
                            connectRow
                            computers
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        hostingCard.frame(width: metrics.size(330)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(metrics.size(24))
                }
            }
        }
        .scrollBouncesOnlyWhenNeeded()
        .background(Palette.page)
        .onAppear { if reconnect.tileIDs.isEmpty { focus = .partner } }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusIDNotification)) { _ in focus = .partner }
        .appDialog(L("Rename computer"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                   message: LF("Shown only on this Mac for %@. Leave empty to show the ID.",
                               PersonalCredentials.grouped(renaming ?? "")),
                   textField: (L("Name"), $nameDraft),
                   buttons: [DialogButton(title: L("Save")) { if let id = renaming { model.renamePartner(id, to: nameDraft) } },
                             .cancel()])
    }

    // MARK: Connect row

    private var connectRow: some View {
        VStack(alignment: .leading, spacing: metrics.size(10)) {
            Text("Connect to a computer").font(metrics.font(20, weight: .bold))
            HStack(spacing: metrics.size(10)) {
                field(symbol: "number") {
                    TextField("Windows UltraViewer ID", text: idBinding)
                        .font(metrics.font(17, weight: .semibold, design: .rounded)).digitsMonospaced()
                        .focusOnRequest($focus, equals: .partner, reporting: $idFieldFocused)
                        .submitAction {
                            if dropdownVisible, !model.partnerID.isEmpty, let first = idSuggestions.first {
                                choose(first)
                            } else {
                                focus = .password
                            }
                        }
                        .onExitCommand { dropdownOpen = false }
                }
                .frame(minWidth: metrics.size(220))
                .overlay(idDropdown, alignment: .topLeading)
                .zIndex(1)
                field(symbol: "key") {
                    SecureField("Password from Windows", text: passwordBinding)
                        .font(metrics.font(17, weight: .semibold, design: .rounded))
                        .focusOnRequest($focus, equals: .password)
                        .submitAction { if model.canConnect { sessions.connectFromForm() } }
                }
                .frame(minWidth: metrics.size(160), maxWidth: metrics.size(260))
                Button(action: sessions.connectFromForm) {
                    Text(LocalizedStringKey(sessions.activeSession(for: model.partnerID) != nil ? "Show" : "Connect"))
                        .font(metrics.font(14, weight: .semibold))
                        .padding(.horizontal, 10).frame(minWidth: metrics.size(90), minHeight: metrics.size(30))
                }
                .prominentButton().controlSize(.large)
                .disabled(!model.canConnect && sessions.activeSession(for: model.partnerID) == nil)
            }
            if let error = sessions.formError ?? model.errorMessage { errorLabel(error) }
        }
        .padding(metrics.size(20))
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PersonalPanel())
        .zIndex(1)
        .onChange(of: idFieldFocused) { focused in
            if focused { dropdownOpen = true; return }
            // A click on a dropdown row can take the focus first; let it land.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { if !idFieldFocused { dropdownOpen = false } }
        }
        .onChange(of: model.partnerID) { _ in if idFieldFocused { dropdownOpen = true } }
    }

    private var idSuggestions: [String] {
        PersonalIDSuggestions.matches(typed: model.partnerID, recent: model.recentPartners)
    }

    /// Opens with the field's focus (macOS 12 and later report it); older
    /// systems show it once digits are typed.
    private var dropdownVisible: Bool {
        guard !idSuggestions.isEmpty else { return false }
        if #available(macOS 12, *) { return dropdownOpen }
        return !model.partnerID.isEmpty
    }

    /// Familiar computers like UltraViewer's ID box: name, ID and when it was
    /// last used. Typing filters it; Return takes the first row.
    @ViewBuilder private var idDropdown: some View {
        if dropdownVisible {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(idSuggestions, id: \.self) { id in
                    let info = PersonalComputerHistory.info(for: id)
                    Button { choose(id) } label: {
                        HStack(spacing: metrics.size(10)) {
                            Image(systemName: "desktopcomputer").foregroundColor(.secondary)
                            let name = model.partnerName(id) ?? info?.name
                            VStack(alignment: .leading, spacing: 1) {
                                Text(name ?? PersonalCredentials.grouped(id))
                                    .font(metrics.font(13, weight: .semibold)).lineLimit(1).digitsMonospaced()
                                // The ID once: under the name, or "Windows computer" when it is the title.
                                Text(name == nil ? L("Windows computer") : PersonalCredentials.grouped(id))
                                    .font(metrics.font(11)).foregroundColor(.secondary).digitsMonospaced()
                            }
                            Spacer(minLength: metrics.size(12))
                            if let date = info?.lastConnected {
                                Text(PersonalComputerHistory.timeAgo(date))
                                    .font(metrics.font(11)).foregroundColor(.secondary).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, metrics.size(10)).padding(.vertical, metrics.size(6))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(dropdownHover == id ? Color.accentColor.opacity(0.15) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { dropdownHover = $0 ? id : (dropdownHover == id ? nil : dropdownHover) }
                }
            }
            .padding(.vertical, 4)
            .frame(width: max(metrics.size(340), 0))
            .shapeBackground(Palette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.border))
            .shadow(color: Color.black.opacity(0.18), radius: 10, y: 4)
            .offset(y: metrics.size(42) + 4)
        }
    }

    private func choose(_ id: String) {
        model.partnerID = id
        dropdownOpen = false
        focus = .password
    }

    /// Shown in groups of three; only digits are kept. A pasted "ID … Pass …"
    /// message fills both fields.
    private var idBinding: Binding<String> {
        Binding(get: { PersonalCredentials.grouped(model.partnerID) }, set: { value in
            let parsed = PersonalCredentials.parse(value)
            if let id = parsed.id, let password = parsed.password {
                model.partnerID = id
                model.password = password
                focus = .password
            } else {
                model.partnerID = parsed.id ?? PersonalCredentials.cleanID(value)
            }
        })
    }

    private var passwordBinding: Binding<String> {
        Binding(get: { model.password }, set: { value in
            let parsed = PersonalCredentials.parsePasswordInput(value)
            if let id = parsed.id, let password = parsed.password {
                model.partnerID = id
                model.password = password
            } else {
                model.password = PersonalCredentials.cleanPassword(value)
            }
        })
    }

    private func field<Content: View>(symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundColor(.secondary).frame(width: metrics.size(16))
            content().textFieldStyle(.plain)
        }
        .padding(.horizontal, 12).frame(height: metrics.size(42))
        .shapeBackground(Palette.field, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.border))
    }

    // MARK: Computers

    private var computers: some View {
        VStack(alignment: .leading, spacing: metrics.size(10)) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("My computers").font(metrics.font(15, weight: .semibold))
                    Text("Click a computer and type its password. Right-click to rename or remove.")
                        .font(metrics.font(11)).foregroundColor(.secondary)
                }
                Spacer()
                if sessions.activeSessions.count > 1 {
                    Button("Disconnect all", action: sessions.closeAll).buttonStyle(.borderless)
                        .foregroundColor(.red).font(metrics.font(11))
                }
                if reconnect.tileIDs.count > 10 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField("Search name or ID", text: $search).textFieldStyle(.plain)
                    }
                    .font(metrics.font(12))
                    .padding(.horizontal, 10).frame(width: metrics.size(220), height: metrics.size(28))
                    .shapeBackground(Palette.field, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.border))
                }
                if !model.recentPartners.isEmpty {
                    Button("Clear history") { confirmClear = true }.buttonStyle(.borderless).font(metrics.font(11))
                }
            }
            .appDialog(L("Clear the list of computers?"), isPresented: $confirmClear, confirmation: true,
                       message: L("Names and last connection details on this Mac are removed. Computers can be added again by connecting."),
                       buttons: [DialogButton(title: L("Clear history"), role: .destructive, action: model.clearRecentPartners), .cancel()])
            if reconnect.tileIDs.isEmpty {
                Text("Computers you connect to appear here. Next time, one click reconnects.")
                    .font(metrics.font(12)).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: metrics.size(80))
                    .modifier(PersonalPanel())
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.size(260)), spacing: metrics.size(12), alignment: .top)],
                          spacing: metrics.size(12)) {
                    ForEach(visibleIDs, id: \.self) { id in
                        let info = PersonalComputerHistory.info(for: id)
                        PersonalComputerTile(id: id, name: model.partnerName(id) ?? info?.name, info: info,
                                             state: reconnect.state(for: id),
                                             reconnect: reconnect, rename: { nameDraft = model.partnerName(id) ?? ""; renaming = id },
                                             remove: { model.removeRecent(id) })
                    }
                }
            }
        }
    }

    private var visibleIDs: [String] {
        reconnect.tileIDs.filter { id in
            PersonalHomeFilter.matches(id: id, name: model.partnerName(id) ?? PersonalComputerHistory.info(for: id)?.name,
                                       query: search)
        }
    }

    private var sharingStrip: some View {
        HStack(spacing: metrics.size(12)) {
            Image(systemName: "laptopcomputer").foregroundColor(.systemTeal)
            Text("Share this Mac").font(metrics.font(13, weight: .semibold))
            Text("Paused").font(metrics.font(12)).foregroundColor(.secondary)
            Spacer()
            Button("Details") { sharingExpanded = true }.buttonStyle(.borderless).font(metrics.font(12))
            Button(action: startSharing) { Label("Start sharing this Mac", systemImage: "network") }
                .prominentButton(tint: .systemTeal).controlSize(.regular)
        }
        .padding(.horizontal, metrics.size(16)).padding(.vertical, metrics.size(10))
        .modifier(PersonalPanel())
    }

    private func errorLabel(_ text: String) -> some View {
        Label(L(text), systemImage: "exclamationmark.circle.fill")
            .font(metrics.font(12)).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
    }
}

/// A familiar computer: one click connects, a rejected password is asked here.
private struct PersonalComputerTile: View {
    let id: String
    let name: String?
    let info: PersonalComputerHistory.Info?
    let state: PersonalTileState
    @ObservedObject var reconnect: PersonalReconnect
    let rename: () -> Void
    let remove: () -> Void
    @Environment(\.personalMetrics) private var metrics
    @State private var password = ""
    @State private var hovering = false

    private var formattedID: String { PersonalCredentials.grouped(id) }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.size(10)) {
            // Not .disabled: that greys out the name and ID while the password is asked.
            Button { reconnect.tap(id) } label: { header }
                .buttonStyle(.plain)
                .allowsHitTesting(!isAsking)
            if case let .needsPassword(error) = state { passwordForm(error: error) }
            if case let .failed(error) = state {
                HStack(alignment: .firstTextBaseline) {
                    Text(L(error)).font(metrics.font(11)).foregroundColor(.red).lineLimit(3)
                    Spacer(minLength: 4)
                    Button("Try again") { reconnect.tap(id) }.controlSize(.small)
                }
            }
        }
        .padding(metrics.size(14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .shapeBackground(Palette.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(hovering || isAsking ? Color.accentColor.opacity(0.5) : Palette.border))
        .onHover { hovering = $0 }
        .contextMenu {
            Button(state == .open ? "Show this computer" : "Connect") { reconnect.tap(id) }
            Divider()
            Button("Rename…", action: rename)
            Button("Remove from history", action: remove)
        }
    }

    private var isAsking: Bool { if case .needsPassword = state { true } else { false } }

    private var header: some View {
        HStack(spacing: metrics.size(12)) {
            Image(systemName: "pc").font(metrics.font(18)).foregroundColor(.blue)
                .frame(width: metrics.size(38), height: metrics.size(38))
                .shapeBackground(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .overlay(statusDot, alignment: .bottomTrailing)
            VStack(alignment: .leading, spacing: 3) {
                Text(name ?? formattedID)
                    .font(metrics.font(14, weight: .semibold, design: name == nil ? .rounded : .default)).digitsMonospaced()
                    .foregroundColor(.primary).lineLimit(1)
                Text(subtitle).font(metrics.font(11)).foregroundColor(.secondary).lineLimit(1).digitsMonospaced()
                if let info, state == .idle || state == .open {
                    Text(LF("Last connected %@", PersonalComputerHistory.lastSeen(info.lastConnected)))
                        .font(metrics.font(10)).foregroundColor(.secondary.opacity(0.8)).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if state == .connecting { ProgressView().controlSize(.small) }
            else {
                Image(systemName: state == .open ? "arrow.right.circle.fill" : "play.circle.fill")
                    .font(metrics.font(20)).foregroundColor(.accentColor)
                    .opacity(hovering || state == .open ? 1 : 0.4)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusDot: some View {
        if state == .open || state == .connecting {
            Circle().fill(state == .open ? Color.green : Color.orange)
                .frame(width: metrics.size(10), height: metrics.size(10))
                .overlay(Circle().strokeBorder(Palette.card, lineWidth: 2)).offset(x: 2, y: 2)
        }
    }

    private var subtitle: String {
        switch state {
        case .open: return L("Open — click to show")
        case .connecting: return L("Connecting…")
        case .needsPassword: return L("Password needed")
        default:
            let base = name == nil ? L("Windows computer") : formattedID
            guard let monitors = info?.monitors, monitors > 1 else { return base }
            return base + " · " + LF("%ld monitors", monitors)
        }
    }

    private func passwordForm(error: String?) -> some View {
        VStack(alignment: .leading, spacing: metrics.size(8)) {
            if let error { Text(L(error)).font(metrics.font(11)).foregroundColor(.red).fixedSize(horizontal: false, vertical: true) }
            SecureField("Password from Windows", text: Binding(get: { password }, set: { value in
                password = PersonalCredentials.parsePasswordInput(value).password ?? PersonalCredentials.cleanPassword(value)
            }))
                .textFieldStyle(.roundedBorder).font(metrics.font(13))
                .submitAction(submit)
            HStack {
                Spacer()
                Button("Cancel") { password = ""; reconnect.cancel(id) }.controlSize(.small)
                Button("Connect", action: submit).prominentButton().controlSize(.small).disabled(password.isEmpty)
            }
        }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        reconnect.submit(id, password: password, remember: false)
        password = ""
    }
}

private struct PersonalPanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .shapeBackground(Palette.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.border))
    }
}
