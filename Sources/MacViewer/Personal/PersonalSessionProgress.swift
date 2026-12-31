import SwiftUI

enum PersonalRetry {
    /// Reconnects the same tab; passwords are never saved, so one is typed each time.
    @MainActor
    static func retry(_ model: ConnectionModel, password: String) {
        let cleaned = PersonalCredentials.cleanPassword(password)
        guard !cleaned.isEmpty, !model.isSessionActive else { return }
        model.password = cleaned
        model.connect()
    }
}

/// The session canvas until the first image: steps while connecting, and on
/// failure the reason with Retry right there instead of only Close tab.
struct PersonalSessionProgressView: View {
    @ObservedObject var model: ConnectionModel
    let close: () -> Void
    @Environment(\.personalMetrics) private var metrics
    @State private var reachedStep = 0
    @State private var started = Date()
    @State private var now = Date()
    @State private var password = ""
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private static let steps = [
        "Registering this Mac",
        "Finding the Windows computer",
        "Connecting to the Windows computer",
        "Waiting for Windows to accept",
        "Loading the screen",
    ]

    /// Same mapping as upstream's SessionProgressView.
    private static func step(for status: String) -> Int? {
        if status.hasPrefix("Registering this Mac") || status.hasPrefix("Connecting to "),
           !status.hasPrefix("Connecting to the Windows") { return 0 }
        if status.hasPrefix("Finding the Windows") { return 1 }
        if status.hasPrefix("Connecting to the Windows") || status.hasPrefix("Restoring the Windows relay") { return 2 }
        if status.hasPrefix("Waiting for Windows") { return 3 }
        if status.hasPrefix("Refreshing the Windows screen") || status.hasPrefix("Connected") { return 4 }
        return nil
    }

    var body: some View {
        Group {
            if model.phase == .connecting || model.phase == .connected { progressCard } else { endedCard }
        }
        .frame(maxWidth: metrics.size(400))
        .padding(metrics.size(24))
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(NSColor.controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
        .onAppear { reachedStep = Self.step(for: model.status) ?? 0; started = Date(); now = started }
        .onReceive(clock) { now = $0 }
        .onChange(of: model.status) { text in if let step = Self.step(for: text) { reachedStep = step } }
        .onChange(of: model.phase) { phase in
            if phase == .connecting { reachedStep = Self.step(for: model.status) ?? 0; started = Date(); now = started }
        }
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: metrics.size(16)) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L("Connecting")).font(metrics.font(15, weight: .semibold))
                Spacer()
                Text(elapsed).font(metrics.font(11)).digitsMonospaced().foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: metrics.size(9)) {
                ForEach(Self.steps.indices, id: \.self) { stepRow($0) }
            }
            if now.timeIntervalSince(started) > 15 {
                Label(L(reachedStep == 3 ? "Someone at the Windows computer needs to click Accept."
                        : "This is taking longer than usual. MacViewer keeps trying other servers."),
                      systemImage: "clock")
                    .font(metrics.font(11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack { Spacer(); Button(L("Cancel"), action: close).keyboardShortcut(.cancelAction) }
        }
    }

    private func stepRow(_ index: Int) -> some View {
        HStack(spacing: 10) {
            Group {
                if index < reachedStep { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) }
                else if index == reachedStep { Image(systemName: "circle.dotted").foregroundColor(.accentColor) }
                else { Image(systemName: "circle").foregroundColor(.secondary.opacity(0.5)) }
            }
            .frame(width: metrics.size(16))
            Text(L(Self.steps[index]))
                .foregroundColor(index <= reachedStep ? .primary : .secondary)
                .fontWeight(index == reachedStep ? .medium : .regular)
        }
        .font(metrics.font(13))
    }

    private var endedCard: some View {
        VStack(spacing: metrics.size(12)) {
            Image(systemName: "bolt.horizontal.circle").font(metrics.font(34)).foregroundColor(.secondary)
            Text(L(model.errorMessage ?? model.status)).font(metrics.font(13)).multilineTextAlignment(.center)
                .foregroundColor(model.errorMessage == nil ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Password from Windows", text: Binding(get: { password }, set: { value in
                password = PersonalCredentials.parsePasswordInput(value).password ?? PersonalCredentials.cleanPassword(value)
            }))
                .textFieldStyle(.roundedBorder).font(metrics.font(14))
                .submitAction(retry)
            HStack {
                Button(L("Close tab"), action: close)
                Spacer()
                Button(action: retry) { Label("Try again", systemImage: "arrow.clockwise") }
                    .prominentButton().keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var elapsed: String {
        let total = max(0, Int(now.timeIntervalSince(started)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func retry() {
        guard !password.isEmpty else { return }
        PersonalRetry.retry(model, password: password)
        password = ""
    }
}
