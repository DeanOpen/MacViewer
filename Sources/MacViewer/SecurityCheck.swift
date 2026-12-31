import AppKit
import SwiftUI
import UltraViewerProtocol
import WebKit

/// UltraViewer's security check (command 60). The page and its answer work as
/// in the Windows client; see `UltraViewerVerification`.
@MainActor
final class SecurityCheckCenter: ObservableObject {
    /// Outgoing viewer sessions (`Client`) and incoming hosting (`Host`) register
    /// with separate `deviceIdentity` profiles, so their security check answers
    /// and pending challenges must not overwrite each other.
    enum Profile: Hashable, Sendable {
        case client
        case host
    }

    private struct Pending {
        let profile: Profile
        var challenge: UltraViewerVerification.Challenge
        var retries: [() -> Void]
    }

    private final class AnswerStore: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Profile: String] = [:]

        func value(for profile: Profile) -> String {
            lock.lock(); defer { lock.unlock() }
            return values[profile] ?? ""
        }

        func set(_ answer: String, for profile: Profile) {
            lock.lock(); values[profile] = answer; lock.unlock()
        }
    }

    nonisolated private static let sharedAnswers = AnswerStore()
    static let shared = SecurityCheckCenter(answers: sharedAnswers)

    @Published private(set) var challenge: UltraViewerVerification.Challenge?
    /// Bumped to reload the page after an error.
    @Published private(set) var attempt = 0
    private var active: Pending?
    private var queue: [Pending] = []
    nonisolated private let answers: AnswerStore

    convenience init() { self.init(answers: AnswerStore()) }

    private init(answers: AnswerStore) { self.answers = answers }

    /// The last answer for a profile. Like the Windows client, every later
    /// registration sends it (field 27) until another check replaces it. Kept
    /// for this launch only.
    nonisolated func answer(for profile: Profile) -> String {
        answers.value(for: profile)
    }

    nonisolated static func answer(for profile: Profile) -> String {
        sharedAnswers.value(for: profile)
    }

    /// Shows the check for `profile` (or queues it behind an active check for
    /// the other profile); `retry` runs once that profile's check is completed,
    /// not if it is canceled.
    func present(_ challenge: UltraViewerVerification.Challenge, for profile: Profile,
                 retry: @escaping () -> Void) {
        if var current = active {
            if current.profile == profile {
                if current.challenge != challenge {
                    current.challenge = challenge
                    attempt += 1
                }
                current.retries.append(retry)
                active = current
                self.challenge = current.challenge
            } else if let index = queue.firstIndex(where: { $0.profile == profile }) {
                queue[index].challenge = challenge
                queue[index].retries.append(retry)
            } else {
                queue.append(Pending(profile: profile, challenge: challenge, retries: [retry]))
            }
            return
        }
        active = Pending(profile: profile, challenge: challenge, retries: [retry])
        attempt += 1
        self.challenge = challenge
    }

    func complete(with answer: String) {
        guard let finished = active, let answer = UltraViewerVerification.validAnswer(answer) else { return }
        answers.set(answer, for: finished.profile)
        if queue.isEmpty {
            active = nil
            challenge = nil
        } else {
            let next = queue.removeFirst()
            active = next
            attempt += 1
            challenge = next.challenge
        }
        for retry in finished.retries { retry() }
    }

    func cancel() {
        active = nil
        queue = []
        challenge = nil
    }

    func reload() { attempt += 1 }

    /// The `lang` value the Windows client sends: its language brief.
    static var languageBrief: String {
        switch AppLanguage.current {
        case .vi: "vi"
        case .en: "en"
        case .system: Locale.preferredLanguages.first?.hasPrefix("vi") == true ? "vi" : "en"
        }
    }
}

struct SecurityCheckSheet: View {
    @ObservedObject var center: SecurityCheckCenter
    @State private var loadError: String?
    @State private var isLoading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 28)).foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Security check").font(.title3.weight(.semibold))
                    Text("UltraViewer runs a quick security check for this Mac. This can happen after many connections in a short time. It completes on its own — just keep this window open for a moment.")
                        .font(.callout).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ZStack {
                if let url = pageURL {
                    SecurityCheckWebView(url: url, attempt: center.attempt,
                                         onAnswer: { center.complete(with: $0) },
                                         onLoading: { isLoading = $0; if $0 { loadError = nil } },
                                         onError: { loadError = $0 })
                } else {
                    Color.clear
                }
                if let message = loadError ?? (pageURL == nil ? "The security check page could not be opened." : nil) {
                    VStack(spacing: 10) {
                        Label(L(message), systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.secondary).multilineTextAlignment(.center)
                        Button("Try again", action: center.reload)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(NSColor.windowBackgroundColor))
                } else if isLoading {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(minHeight: 420)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Button { center.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                Spacer()
                Button("Cancel", action: center.cancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    private var pageURL: URL? {
        guard let challenge = center.challenge else { return nil }
        return challenge.pageURL(language: SecurityCheckCenter.languageBrief,
                                 clientVersion: MacRegistrationProfile.clientVersion)
    }
}

/// The Windows client shows the page in a WebBrowser that exposes
/// `window.external.FromJS_CaptchaCorrect(a, b)` and also polls the page for
/// `//captcha_correct::a::b||`. Both routes are provided here.
private struct SecurityCheckWebView: NSViewRepresentable {
    let url: URL
    let attempt: Int
    let onAnswer: (String) -> Void
    let onLoading: (Bool) -> Void
    let onError: (String) -> Void

    private static let handlerName = "macviewerSecurityCheck"
    /// UltraViewer's page branches on the embedded browser's capabilities. The
    /// Windows client hosts it in an Internet Explorer `WebBrowser` control, where
    /// `String.prototype.includes` does not exist; there the page's own script
    /// takes its automatic branch and calls `FromJS_CaptchaCorrect` immediately,
    /// so a real UltraViewer user never sees a captcha. WebKit *has* `includes`,
    /// which sends the page down its manual-captcha branch and then rejects every
    /// entered code. Presenting the same capability profile as the official client
    /// restores its normal behaviour: the check completes on its own.
    private static let bridge = """
    (function () {
      try { delete String.prototype.includes; } catch (e) {}
      var post = function (name, args) {
        try { window.webkit.messageHandlers.\(handlerName).postMessage({ name: String(name), args: Array.prototype.map.call(args, String) }); } catch (e) {}
      };
      var external = new Proxy({}, { get: function (target, name) {
        if (typeof name !== 'string' || name === 'then') { return undefined; }
        return function () { post(name, arguments); };
      } });
      try { Object.defineProperty(window, 'external', { value: external, configurable: true }); }
      catch (e) { try { window.external = external; } catch (e2) {} }
    })();
    """

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(context.coordinator, name: Self.handlerName)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        context.coordinator.load(url, attempt: attempt, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.load(url, attempt: attempt, in: view)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: handlerName)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: SecurityCheckWebView
        private var loaded: (URL, Int)?
        private var poll: Timer?
        private var answered = false

        init(_ parent: SecurityCheckWebView) { self.parent = parent }

        func load(_ url: URL, attempt: Int, in view: WKWebView) {
            guard loaded?.0 != url || loaded?.1 != attempt else { return }
            loaded = (url, attempt); answered = false
            parent.onLoading(true)
            view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
            poll?.invalidate()
            // tmManualCheckCaptchaSuccess: read the page in case the callback is missed.
            poll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self, weak view] _ in
                Task { @MainActor in
                    guard let self, let view else { return }
                    self.readPage(view)
                }
            }
        }

        func stop() { poll?.invalidate(); poll = nil }

        private func readPage(_ view: WKWebView) {
            guard !answered, !view.isLoading else { return }
            view.evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''") { [weak self] result, _ in
                guard let html = result as? String, let answer = UltraViewerVerification.answer(inPage: html) else { return }
                Task { @MainActor in self?.finish(answer) }
            }
        }

        private func finish(_ answer: String) {
            guard !answered else { return }
            answered = true; stop()
            parent.onAnswer(answer)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let name = body["name"] as? String,
                  name.caseInsensitiveCompare("FromJS_CaptchaCorrect") == .orderedSame,
                  let args = body["args"] as? [String], args.count >= 2,
                  let answer = UltraViewerVerification.validAnswer(args[1].trimmingCharacters(in: .whitespacesAndNewlines))
            else { return }
            finish(answer)
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            parent.onLoading(false)
            readPage(view)
        }

        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }

        private func failed(_ error: Error) {
            if (error as NSError).code == NSURLErrorCancelled { return }
            parent.onLoading(false)
            parent.onError("The security check page could not be opened. Check the internet connection and try again.")
        }
    }
}
