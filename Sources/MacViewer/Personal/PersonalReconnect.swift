import Combine
import Foundation

enum PersonalTileState: Equatable {
    case idle, connecting, open
    case needsPassword(error: String?)
    case failed(String)
}

/// One-click reconnect from Home tiles. A rejected password brings the prompt
/// to the tile instead of leaving a dead tab; nothing is retried automatically,
/// because the host locks out after wrong passwords.
@MainActor
final class PersonalReconnect: ObservableObject {
    let sessions: SessionsModel
    @Published private var prompts: [String: PersonalTileState] = [:]
    private var watchers: [ObjectIdentifier: AnyCancellable] = [:]
    private var sessionsObserver: AnyCancellable?

    init(sessions: SessionsModel) {
        self.sessions = sessions
        sessionsObserver = sessions.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Same normalization as `SessionsModel.activeSession(for:)`.
    private static func key(_ id: String) -> String { id.filter { !$0.isWhitespace && $0 != "-" } }

    /// Recent computers newest first, then open sessions missing from history.
    var tileIDs: [String] {
        let recents = sessions.form.recentPartners
        let open = sessions.activeSessions.map(\.normalizedTarget).filter { !recents.contains($0) }
        return recents + open.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    func state(for id: String) -> PersonalTileState {
        if let session = sessions.activeSession(for: id) {
            return session.phase == .connected ? .open : .connecting
        }
        return prompts[Self.key(id)] ?? .idle
    }

    func tap(_ id: String) {
        if let session = sessions.activeSession(for: id) { sessions.select(session); return }
        // The saved password was just rejected: only a newly typed one may be tried.
        if case .needsPassword = prompts[Self.key(id)] { return }
        start(id, password: "")
    }

    func submit(_ id: String, password: String, remember: Bool) {
        guard !password.isEmpty else { return }
        sessions.form.setRememberPassword(remember)
        start(id, password: password)
    }

    func cancel(_ id: String) { prompts[Self.key(id)] = nil }

    func connectWithDifferentPassword(_ id: String) { prompts[Self.key(id)] = .needsPassword(error: nil) }

    func forgetPassword(_ id: String) { sessions.form.forgetSavedPassword(forID: id) }

    private func start(_ id: String, password: String) {
        let key = Self.key(id)
        prompts[key] = nil
        guard let model = sessions.connect(partnerID: key, password: password) else {
            // Upstream refuses before connecting when no password is saved.
            sessions.formError = nil
            prompts[key] = .needsPassword(error: nil)
            return
        }
        watch(model, key: key)
    }

    private func watch(_ model: ConnectionModel, key: String) {
        let identifier = ObjectIdentifier(model)
        watchers[identifier] = model.$phase.dropFirst().sink { [weak self, weak model] phase in
            guard let self, let model, phase == .disconnected else { return }
            // The phase publishes before the failure details are written.
            Task { @MainActor in self.finished(model, key: key) }
        }
    }

    private func finished(_ model: ConnectionModel, key: String) {
        watchers[ObjectIdentifier(model)] = nil
        if model.lastFailureIsWrongPassword {
            let error = model.errorMessage
            sessions.close(model)
            if sessions.selected == nil || sessions.selected === model { sessions.select(nil) }
            prompts[key] = .needsPassword(error: error)
        } else if let error = model.errorMessage {
            prompts[key] = .failed(error)
        }
    }
}
