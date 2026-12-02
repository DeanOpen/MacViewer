import AppKit
import SwiftUI

/// Every keyboard shortcut on one page (Help › Keyboard Shortcuts…).
enum PersonalShortcuts {
    struct Item: Hashable { let keys: String; let title: String }
    struct Section: Identifiable { let title: String; let items: [Item]; var id: String { title } }

    static let all: [Section] = [
        Section(title: "Connecting", items: [
            Item(keys: "⌘K", title: "Connect"),
            Item(keys: "⌘L", title: "Connect to Another Computer…"),
            Item(keys: "⇧⌘D", title: "Disconnect"),
        ]),
        Section(title: "Tabs and windows", items: [
            Item(keys: "⌃⌥⌘H", title: "Home"),
            Item(keys: "⌃⌥⌘→", title: "Next Tab"),
            Item(keys: "⌃⌥⌘←", title: "Previous Tab"),
            Item(keys: "⌃⌥⌘W", title: "Close Tab"),
            Item(keys: "⌃⌥⌘N", title: "Open in New Window"),
            Item(keys: "⌃⌘F", title: "Toggle Full Screen"),
        ]),
        Section(title: "Remote computer", items: [
            Item(keys: "⌃⌥⌘R", title: "Control Remote Computer"),
            Item(keys: "⌃⌥⌘⌫", title: "Send Ctrl-Alt-Delete"),
            Item(keys: "⌃⌥⌘L", title: "Lock remote screen"),
            Item(keys: "⌃⌥⌘K", title: "Send Keyboard Shortcuts to Other Computer"),
            Item(keys: "⌃⌥⌘S", title: "Use ⌘ as Ctrl (Windows)"),
        ]),
        Section(title: "Monitors and view", items: [
            Item(keys: "⌃⌥⌘0", title: "All monitors"),
            Item(keys: "⌃⌥⌘1…9", title: "Monitor 1–9"),
            Item(keys: "⌃⌥⌘]", title: "Next monitor"),
            Item(keys: "⌃⌥⌘[", title: "Previous monitor"),
            Item(keys: "⌃⌥⌘F", title: "Fit to window"),
        ]),
        Section(title: "Chat", items: [
            Item(keys: "⌃⌥⌘C", title: "Show Chat"),
            Item(keys: "Esc", title: "Back to the remote screen from chat"),
            Item(keys: "⇧↩", title: "New line in a message"),
        ]),
    ]
}

@MainActor
enum PersonalShortcutsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            created.title = L("Keyboard Shortcuts")
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: PersonalShortcutsView().personalMetrics().appLanguage())
            created.center()
            window = created
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activateApp()
    }
}

private struct PersonalShortcutsView: View {
    @Environment(\.personalMetrics) private var metrics

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: metrics.size(18)) {
                Text("⌃⌥⌘ shortcuts always stay on this Mac, even while keys go to the other computer.")
                    .font(metrics.font(12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(PersonalShortcuts.all) { section in
                    VStack(alignment: .leading, spacing: metrics.size(6)) {
                        Text(LocalizedStringKey(section.title)).font(metrics.font(13, weight: .semibold))
                        ForEach(section.items, id: \.self) { item in
                            HStack {
                                Text(L(item.title)).font(metrics.font(13))
                                Spacer()
                                Text(item.keys).font(metrics.font(13, weight: .medium, design: .rounded))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .shapeBackground(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
            }
            .padding(metrics.size(20))
        }
    }
}
