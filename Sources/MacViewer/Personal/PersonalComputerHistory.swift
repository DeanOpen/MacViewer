import Combine
import Foundation

/// What Home knows about each familiar computer, saved on this Mac only.
enum PersonalComputerHistory {
    static let storageKey = "MacViewer.personal.computerInfo"
    /// Familiar computers kept in history (upstream keeps 10).
    static let limit = 30

    struct Info: Codable, Equatable {
        var name: String?
        var monitors: Int
        var lastConnected: Date
    }

    static func info(for id: String, defaults: UserDefaults = .standard) -> Info? {
        load(defaults)[PersonalCredentials.cleanID(id)]
    }

    static func record(id: String, name: String?, monitors: Int, at date: Date = Date(),
                       defaults: UserDefaults = .standard) {
        let key = PersonalCredentials.cleanID(id)
        guard !key.isEmpty else { return }
        var all = load(defaults)
        let previous = all[key]
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        all[key] = Info(name: trimmed?.isEmpty == false ? trimmed : previous?.name,
                        monitors: monitors > 0 ? monitors : (previous?.monitors ?? 0),
                        lastConnected: date)
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: storageKey) }
    }

    static func lastSeen(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = DateFormatter()
        time.calendar = calendar; time.timeZone = calendar.timeZone
        time.locale = Locale(identifier: "en_US_POSIX"); time.dateFormat = "HH:mm"
        if calendar.isDate(date, inSameDayAs: now) { return LF("Today %@", time.string(from: date)) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return LF("Yesterday %@", time.string(from: date))
        }
        time.dateFormat = "dd/MM/yyyy"
        return time.string(from: date)
    }

    private static func load(_ defaults: UserDefaults) -> [String: Info] {
        guard let data = defaults.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Info].self, from: data)) ?? [:]
    }
}

/// Records each session's computer name and monitor count once it is connected.
@MainActor
final class PersonalComputerRecorder {
    static let shared = PersonalComputerRecorder()
    private var sessionsObserver: AnyCancellable?
    private var observers: [ObjectIdentifier: AnyCancellable] = [:]

    func install(sessions: SessionsModel) {
        guard sessionsObserver == nil else { return }
        sessionsObserver = sessions.$sessions.sink { [weak self] models in
            Task { @MainActor in self?.attach(models) }
        }
    }

    private func attach(_ models: [ConnectionModel]) {
        let live = Set(models.map(ObjectIdentifier.init))
        for key in observers.keys where !live.contains(key) { observers[key] = nil }
        for model in models where observers[ObjectIdentifier(model)] == nil {
            observers[ObjectIdentifier(model)] = model.$remoteInfo.combineLatest(model.$phase)
                .compactMap { info, phase -> (String, String?, Int)? in
                    guard phase == .connected, let info else { return nil }
                    return (info.partnerID, info.displayName, info.monitors.count)
                }
                .removeDuplicates { $0 == $1 }
                .sink { id, name, monitors in
                    Task { @MainActor in PersonalComputerHistory.record(id: id, name: name, monitors: monitors) }
                }
        }
    }
}

enum PersonalHomeFilter {
    static func matches(id: String, name: String?, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let digits = PersonalCredentials.cleanID(trimmed)
        if !digits.isEmpty, digits.count == trimmed.filter({ !$0.isWhitespace && $0 != "-" }).count {
            return id.contains(digits)
        }
        let fold = { (text: String) in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "đ", with: "d") }
        return fold(name ?? "").contains(fold(trimmed)) || id.contains(digits.isEmpty ? trimmed : digits)
    }
}

/// Familiar computers offered in the ID box's dropdown, as UltraViewer's ID
/// box completes from its history: the latest ones on an empty field, then
/// IDs that start with the typed digits, then IDs that contain them, in
/// recent order.
enum PersonalIDSuggestions {
    static let limit = 8

    static func matches(typed: String, recent: [String]) -> [String] {
        let digits = PersonalCredentials.cleanID(typed)
        let candidates = recent.map(PersonalCredentials.cleanID).filter { !$0.isEmpty && $0 != digits }
        guard !digits.isEmpty else {
            var seen = Set<String>()
            return Array(candidates.filter { seen.insert($0).inserted }.prefix(limit))
        }
        var seen = Set<String>()
        let ordered = (candidates.filter { $0.hasPrefix(digits) }
            + candidates.filter { !$0.hasPrefix(digits) && $0.contains(digits) })
            .filter { seen.insert($0).inserted }
        return Array(ordered.prefix(limit))
    }
}

extension PersonalComputerHistory {
    /// "5 minutes ago" in the app's language, for the ID dropdown.
    static func timeAgo(_ date: Date, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguage.current.locale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }
}
