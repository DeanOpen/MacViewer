import AppKit
import SwiftUI

/// Ctrl-Alt-Delete and Lock live on the toolbar; this says why they are off.
enum PersonalRemoteActions {
    static func disabledReason(isConnected: Bool, allowsControl: Bool, controlEnabled: Bool) -> String? {
        if !isConnected { return L("Connect to a computer to use this.") }
        if !allowsControl { return L("The other computer has not allowed keyboard and mouse control.") }
        if !controlEnabled { return L("Turn on Control to use this.") }
        return nil
    }
}

/// One line for the toolbar while files are moving or waiting to be accepted.
struct PersonalTransferSummary: Equatable {
    let title: String
    /// An incoming file waits for Save on this Mac.
    let needsAttention: Bool

    init?(transfers: [SessionFileTransfer]) {
        let offers = transfers.filter { $0.state == .offered }
        if !offers.isEmpty {
            title = LF("%ld files to accept", offers.count)
            needsAttention = true
            return
        }
        let active = transfers.filter { $0.state == .transferring || $0.state == .waiting }
        guard !active.isEmpty else { return nil }
        let size = active.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let bytes = active.reduce(Int64(0)) { $0 + min(max(0, $1.bytes), max(0, $1.size)) }
        let percent = size > 0 ? Int(bytes * 100 / size) : 0
        let arrow = active.allSatisfy(\.isOutgoing) ? "↑" : (active.contains(where: \.isOutgoing) ? "↕" : "↓")
        title = "\(arrow) " + LF("%ld files", active.count) + " · \(percent)%"
        needsAttention = false
    }
}

enum PersonalChatLayout {
    static let widthKey = "MacViewer.personal.chatWidth"
    static func clampedWidth(_ width: CGFloat) -> CGFloat { min(640, max(240, width)) }
}

enum PersonalChatPreview {
    static func text(for message: SessionChatMessage) -> String? {
        guard !message.isOutgoing else { return nil }
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.count > 120 ? String(text.prefix(120)) + "…" : text
    }
}

/// Drop files anywhere on the remote screen to send them to that computer.
struct PersonalRemoteDropTarget: ViewModifier {
    @ObservedObject var tools: SessionToolsModel
    let peerName: String
    @Environment(\.personalMetrics) private var metrics
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay(Group {
                if targeted {
                    ZStack {
                        Color.accentColor.opacity(0.18)
                        Label(LF("Drop to send to %@", peerName), systemImage: "arrow.up.doc.fill")
                            .font(metrics.font(16, weight: .semibold))
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .materialBackground(in: RoundedRectangle(cornerRadius: 12))
                    }
                    .allowsHitTesting(false)
                }
            })
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                guard tools.canTransferFiles, !providers.isEmpty else { return false }
                let tools = tools
                for provider in providers {
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url, url.isFileURL else { return }
                        Task { @MainActor in if tools.canTransferFiles { tools.sendFiles([url]) } }
                    }
                }
                return true
            }
    }
}

/// A few seconds of the newest incoming message while chat is closed.
struct PersonalChatPreviewBubble: View {
    @ObservedObject var tools: SessionToolsModel
    let chatOpen: Bool
    let open: () -> Void
    @Environment(\.personalMetrics) private var metrics
    @State private var shown: String?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let shown, !chatOpen {
                Button(action: { self.shown = nil; open() }) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "bubble.left.fill").foregroundColor(.accentColor)
                        Text(shown).font(metrics.font(12)).foregroundColor(.primary)
                            .lineLimit(3).multilineTextAlignment(.leading)
                    }
                    .padding(10).frame(maxWidth: metrics.size(320), alignment: .leading)
                    .materialBackground(in: RoundedRectangle(cornerRadius: 10))
                    .shadow(radius: 3)
                }
                .buttonStyle(.plain)
                .help("Open chat")
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: shown)
        .onChange(of: tools.messages.count) { _ in
            guard !chatOpen, let last = tools.messages.last, let text = PersonalChatPreview.text(for: last) else { return }
            shown = text
            hideTask?.cancel()
            hideTask = Task { @MainActor in
                try? await Task.sleep(seconds: 6)
                if !Task.isCancelled { shown = nil }
            }
        }
        .onChange(of: chatOpen) { open in if open { shown = nil } }
    }
}

/// Drag the chat sidebar's left edge to resize it; the width is remembered.
struct PersonalChatResizeHandle: View {
    @Binding var width: Double

    var body: some View {
        Rectangle().fill(Color.clear).frame(width: 6)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { value in
                width = Double(PersonalChatLayout.clampedWidth(CGFloat(width) - value.translation.width
                                                                + (lastTranslation ?? 0)))
                lastTranslation = value.translation.width
            }.onEnded { _ in lastTranslation = nil })
            .help("Drag to resize the chat")
    }

    @State private var lastTranslation: CGFloat?
}

enum PersonalFormat {
    /// Plain digits: SwiftUI's localized interpolation printed "3.840 × 1.241".
    static func size(_ size: CGSize) -> String { "\(Int(size.width)) × \(Int(size.height))" }
}
