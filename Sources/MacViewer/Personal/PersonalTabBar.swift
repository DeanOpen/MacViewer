import AppKit
import SwiftUI

/// Home plus one tab per remote session. Drag a tab out of the window, or use
/// its context menu, to open that computer in its own window.
struct PersonalTabBar: View {
    @ObservedObject var sessions: SessionsModel
    @ObservedObject var windows = PersonalSessionWindows.shared
    let names: [String: String]
    let newConnection: () -> Void
    @Environment(\.personalMetrics) private var metrics

    var body: some View {
        HStack(spacing: 4) {
            Button { sessions.select(nil) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "house").font(metrics.font(12, weight: .medium))
                    Text("Home")
                }
                .font(metrics.font(12, weight: sessions.selected == nil ? .semibold : .regular))
                .padding(.horizontal, 10).frame(height: metrics.size(26))
                .shapeBackground(sessions.selected == nil ? Palette.card : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(sessions.selected == nil ? Palette.border : Color.clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Connect to another computer or share this Mac")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(sessions.sessions.enumerated()), id: \.offset) { _, session in
                        PersonalSessionTab(session: session, tools: session.tools, name: names[session.normalizedTarget],
                                           isSelected: sessions.selected === session,
                                           isDetached: windows.isDetached(session),
                                           select: { select(session) }, close: { sessions.close(session) },
                                           detach: { windows.detach(session, at: $0) },
                                           reattach: { windows.reattach(session) })
                    }
                }
            }
            Button(action: newConnection) { Image(systemName: "plus").font(metrics.font(12, weight: .semibold)) }
                .buttonStyle(.borderless).help("Connect to another computer")
                .padding(.horizontal, 6)
        }
        .padding(.vertical, 5)
    }

    private func select(_ session: ConnectionModel) {
        if windows.isDetached(session) { windows.focus(session) } else { sessions.select(session) }
    }
}

private struct PersonalSessionTab: View {
    @ObservedObject var session: ConnectionModel
    @ObservedObject var tools: SessionToolsModel
    @ObservedObject private var tracker = PersonalUnreadTracker.shared
    let name: String?
    let isSelected: Bool
    let isDetached: Bool
    let select: () -> Void
    let close: () -> Void
    let detach: (CGPoint?) -> Void
    let reattach: () -> Void
    @Environment(\.personalMetrics) private var metrics
    @State private var hovering = false
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: isDetached ? "macwindow.on.rectangle" : "pc").font(metrics.font(11, weight: .medium))
                .foregroundColor(isSelected ? .accentColor : .secondary)
                .overlay(Circle().fill(statusColor).frame(width: 6, height: 6)
                    .overlay(Circle().strokeBorder(Palette.page, lineWidth: 1))
                    .offset(x: 2, y: 2), alignment: .bottomTrailing)
            Text(name ?? session.remoteInfo?.displayName ?? PersonalCredentials.grouped(session.normalizedTarget))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if unread > 0 {
                Text(unread > 99 ? "99+" : String(unread))
                    .font(metrics.font(10, weight: .bold)).digitsMonospaced().foregroundColor(.white)
                    .padding(.horizontal, 5).frame(minHeight: metrics.size(15))
                    .shapeBackground(Color.red, in: Capsule())
                    .help(LF("%ld unread messages", unread))
            }
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundColor(.secondary)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Disconnect and close this tab")
            .opacity(hovering || isSelected ? 1 : 0)
        }
        .font(metrics.font(12, weight: isSelected ? .semibold : .medium))
        .foregroundColor(isSelected ? .primary : .secondary)
        .padding(.leading, 10).padding(.trailing, 6).frame(height: metrics.size(28))
        .frame(minWidth: metrics.size(130), maxWidth: metrics.size(240), alignment: .leading)
        .shapeBackground(isSelected ? Palette.card : (hovering ? Color.primary.opacity(0.05) : Color.clear),
                         in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isSelected ? Palette.border : Color.clear))
        .offset(dragOffset)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .gesture(DragGesture(minimumDistance: 8)
            .onChanged { dragOffset = $0.translation }
            .onEnded { _ in
                dragOffset = .zero
                let drop = NSEvent.mouseLocation
                if !isDetached, let frame = PersonalMainWindow.window?.frame,
                   PersonalTabDrag.shouldDetach(drop: drop, windowFrame: frame) {
                    detach(drop)
                }
            })
        .onHover { hovering = $0 }
        .onAppear(perform: markSeenIfShown)
        .onChange(of: tools.messages.count) { _ in markSeenIfShown() }
        .onChange(of: isSelected) { _ in markSeenIfShown() }
        .help(isDetached ? L("Open in its own window. Click to bring that window forward.") : L(session.status))
        .contextMenu {
            if isDetached {
                Button("Bring Back to Main Window", action: reattach)
            } else {
                Button("Open in New Window") { detach(nil) }
            }
            Button("Disconnect and close this tab", action: close)
        }
    }

    /// The selected tab and detached windows are on screen, so their messages are seen.
    private var unread: Int {
        isSelected || isDetached ? 0 : tracker.unread(ObjectIdentifier(session), messages: tools.messages)
    }

    private func markSeenIfShown() {
        if isSelected || isDetached { tracker.markSeen(ObjectIdentifier(session), count: tools.messages.count) }
    }

    private var statusColor: Color {
        switch session.phase {
        case .connected: .green
        case .connecting: .orange
        default: .secondary
        }
    }
}
