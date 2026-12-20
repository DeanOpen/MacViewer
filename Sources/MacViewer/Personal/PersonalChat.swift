import AppKit
import Combine
import SwiftUI
import UserNotifications

/// One-click support phrases above the chat composer, editable in Settings.
enum PersonalQuickReplies {
    static let storageKey = "MacViewer.personal.quickReplies"
    static let defaults = [
        "Đợi em chút nhé",
        "Anh/chị đóng file đang mở giúp em",
        "Em đang kết nối, anh/chị đừng tắt máy nhé",
        "Xong rồi ạ",
        "Cảm ơn anh/chị",
    ]

    static func load(_ store: UserDefaults = .standard) -> [String] {
        store.stringArray(forKey: storageKey) ?? defaults
    }

    static func save(_ replies: [String], defaults store: UserDefaults = .standard) {
        store.set(replies.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
                  forKey: storageKey)
    }

    /// Sends the phrase and leaves whatever the user was typing in the composer.
    @MainActor
    static func send(_ phrase: String, tools: SessionToolsModel) {
        let draft = tools.draft
        tools.draft = phrase
        tools.sendDraft()
        tools.draft = draft
    }
}

struct PersonalQuickRepliesBar: View {
    @ObservedObject var tools: SessionToolsModel
    @Environment(\.personalMetrics) private var metrics
    @State private var replies = PersonalQuickReplies.load()

    var body: some View {
        Group { if !replies.isEmpty { bar } }
            // didChangeNotification can be posted off the main thread; deliver
            // on main so the @MainActor-isolated closure is safe.
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: RunLoop.main)) { _ in
                let current = PersonalQuickReplies.load()
                if current != replies { replies = current }
            }
    }

    private var bar: some View {
        Group {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(replies, id: \.self) { reply in
                        Button { PersonalQuickReplies.send(reply, tools: tools) } label: {
                            Text(reply).font(metrics.font(11)).lineLimit(1)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .shapeBackground(Color.accentColor.opacity(0.1), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.35)))
                        }
                        .buttonStyle(.plain)
                        .help("Send this message")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
            .disabled(!tools.isActive || tools.isSending)
        }
    }
}

/// Settings editor: one quick reply per line.
struct PersonalQuickRepliesEditor: View {
    @State private var text = PersonalQuickReplies.load().joined(separator: "\n")

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Quick replies")
            TextEditor(text: $text)
                .font(.body).frame(minHeight: 90)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.quaternaryLabel))
                .onChange(of: text) { value in PersonalQuickReplies.save(value.components(separatedBy: "\n")) }
            Text("One message per line. They appear as buttons above the chat box and send with one click.")
                .font(.caption).foregroundColor(.secondary)
        }
    }
}

/// Moves the keyboard between the chat composer and the remote screen.
@MainActor
enum PersonalChatFocus {
    static let composerNotification = Notification.Name("MacViewer.personal.focusChatComposer")

    static func focusComposer(_ tools: SessionToolsModel) {
        // After the sidebar has been inserted into the window.
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: composerNotification, object: tools)
        }
    }

    static func returnToRemoteScreen() {
        guard let window = NSApp.keyWindow, let remote = PersonalWindowFit.remoteScreen(in: window.contentView) else { return }
        window.makeFirstResponder(remote)
    }
}

/// Unread replies while MacViewer is in the background: Dock badge and a notification.
@MainActor
final class PersonalChatNotifier {
    static let shared = PersonalChatNotifier()

    static func newIncoming(in messages: [SessionChatMessage], after count: Int) -> [SessionChatMessage] {
        guard count < messages.count else { return [] }
        return messages[count...].filter { !$0.isOutgoing && $0.transferID == nil }
    }

    static func badge(_ unread: Int) -> String? {
        unread <= 0 ? nil : (unread > 99 ? "99+" : String(unread))
    }

    private weak var sessions: SessionsModel?
    private var counts: [ObjectIdentifier: Int] = [:]
    private var observers: [ObjectIdentifier: AnyCancellable] = [:]
    private var sessionsObserver: AnyCancellable?
    private var activeObserver: NSObjectProtocol?
    private var unread = 0
    private var askedPermission = false

    func install(sessions: SessionsModel) {
        guard self.sessions == nil else { return }
        self.sessions = sessions
        sessionsObserver = sessions.$sessions.sink { [weak self] current in
            Task { @MainActor in self?.attach(current) }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in PersonalChatNotifier.shared.clear() }
        }
    }

    private func attach(_ models: [ConnectionModel]) {
        let live = Set(models.map(ObjectIdentifier.init))
        for key in observers.keys where !live.contains(key) { observers[key] = nil; counts[key] = nil }
        for model in models where observers[ObjectIdentifier(model)] == nil {
            let key = ObjectIdentifier(model)
            counts[key] = model.tools.messages.count
            observers[key] = model.tools.$messages.sink { [weak self, weak model] messages in
                guard let self, let model else { return }
                Task { @MainActor in self.received(messages, from: model) }
            }
        }
    }

    private func received(_ messages: [SessionChatMessage], from model: ConnectionModel) {
        let key = ObjectIdentifier(model)
        let new = Self.newIncoming(in: messages, after: counts[key] ?? messages.count)
        counts[key] = messages.count
        guard !new.isEmpty, !NSApp.isActive else { return }
        unread += new.count
        NSApp.dockTile.badgeLabel = Self.badge(unread)
        let name = sessions?.form.partnerName(model.normalizedTarget) ?? model.remoteInfo?.displayName
            ?? PersonalCredentials.grouped(model.normalizedTarget)
        for message in new { notify(title: name, body: message.text) }
    }

    private func notify(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let post = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        if askedPermission { post(); return }
        askedPermission = true
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in if granted { post() } }
    }

    private func clear() {
        unread = 0
        NSApp.dockTile.badgeLabel = nil
    }
}

/// Incoming chat messages a tab has not shown yet, for the tab bar badge.
@MainActor
final class PersonalUnreadTracker: ObservableObject {
    static let shared = PersonalUnreadTracker()
    @Published private var seen: [ObjectIdentifier: Int] = [:]

    func unread(_ key: ObjectIdentifier, messages: [SessionChatMessage]) -> Int {
        let start = min(seen[key] ?? 0, messages.count)
        return messages[start...].filter { !$0.isOutgoing && $0.transferID == nil }.count
    }

    func markSeen(_ key: ObjectIdentifier, count: Int) {
        if seen[key] != count { seen[key] = count }
    }
}
