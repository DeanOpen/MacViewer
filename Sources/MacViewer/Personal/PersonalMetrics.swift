import SwiftUI

/// How large Home, the tab bar and the session toolbar are drawn.
enum PersonalInterfaceSize: String, CaseIterable, Identifiable {
    case small, medium, large, extraLarge

    static let storageKey = "MacViewer.personal.uiScale"
    static let menuBarIconKey = "MacViewer.personal.menuBarIcon"

    var id: Self { self }

    var scale: CGFloat {
        switch self {
        case .small: 0.9
        case .medium: 1.0
        case .large: 1.2
        case .extraLarge: 1.4
        }
    }

    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra large"
        }
    }

    static func current(_ defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .medium
    }
}

struct PersonalMetrics {
    var scale: CGFloat = 1

    func size(_ value: CGFloat) -> CGFloat { value * scale }

    func font(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: self.size(size), weight: weight, design: design)
    }
}

private struct PersonalMetricsKey: EnvironmentKey {
    static let defaultValue = PersonalMetrics()
}

extension EnvironmentValues {
    var personalMetrics: PersonalMetrics {
        get { self[PersonalMetricsKey.self] }
        set { self[PersonalMetricsKey.self] = newValue }
    }
}

private struct PersonalMetricsModifier: ViewModifier {
    @AppStorage(PersonalInterfaceSize.storageKey) private var raw = PersonalInterfaceSize.medium.rawValue

    func body(content: Content) -> some View {
        content.environment(\.personalMetrics,
                            PersonalMetrics(scale: (PersonalInterfaceSize(rawValue: raw) ?? .medium).scale))
    }
}

extension View {
    func personalMetrics() -> some View { modifier(PersonalMetricsModifier()) }
}

/// Personal rows at the top of Settings › General.
struct PersonalSettingsSection: View {
    @AppStorage(PersonalInterfaceSize.storageKey) private var size = PersonalInterfaceSize.medium.rawValue
    @AppStorage(PersonalInterfaceSize.menuBarIconKey) private var menuBarIcon = true

    var body: some View {
        Section(header: Text("Appearance")) {
            Picker("Interface size", selection: $size) {
                ForEach(PersonalInterfaceSize.allCases) { option in
                    Text(LocalizedStringKey(option.title)).tag(option.rawValue)
                }
            }
            Text("Scales Home, tabs and the session toolbar. Useful on large or distant screens.")
                .font(.caption).foregroundColor(.secondary)
            Toggle("Show MacViewer in the menu bar", isOn: $menuBarIcon)
            Text("Connect to recent computers from the menu bar. Closing the window keeps sessions running.")
                .font(.caption).foregroundColor(.secondary)
        }
        Section(header: Text("Chat")) {
            PersonalQuickRepliesEditor()
        }
    }
}
