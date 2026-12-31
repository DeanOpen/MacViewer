import AppKit
import SwiftUI
import UltraViewerProtocol
import WebKit

/// Stops the check → register → check loop when the ID server keeps asking
/// after it was answered (#42).
struct SecurityCheckRetryLimit {
    static let maxAnswers = 2
    private var answers = 0

    mutating func answered() { answers += 1 }
    mutating func passed() { answers = 0 }

    /// Whether another check may be shown. A refusal starts a new round, so a
    /// later attempt by the user can try again.
    mutating func allowsAnother() -> Bool {
        guard answers >= Self.maxAnswers else { return true }
        answers = 0
        return false
    }
}

/// UltraViewer's security check (command 60). The page and its answer work as
/// in the Windows client; see `UltraViewerVerification`.
@MainActor
final class SecurityCheckCenter: ObservableObject {
    static let shared = SecurityCheckCenter()

    @Published private(set) var challenge: UltraViewerVerification.Challenge?
    /// Bumped to reload the page after an error.
    @Published private(set) var attempt = 0
    private var retries: [() -> Void] = []
    private var limit = SecurityCheckRetryLimit()

    static let stillRequiredMessage = "UltraViewer keeps asking for the security check even after it was completed, so MacViewer stopped retrying. Wait 30–60 minutes or switch networks, then try again."

    nonisolated private static let lock = NSLock()
    nonisolated(unsafe) private static var storedAnswer = ""

    /// The last answer. Like the Windows client, every later registration sends
    /// it (field 27) until another check replaces it. Kept for this launch only.
    nonisolated static var answer: String {
        lock.lock(); defer { lock.unlock() }
        return storedAnswer
    }

    /// Shows the check; `retry` runs once it is completed, not if it is canceled.
    /// Returns false, showing nothing, when earlier answers did not help.
    func present(_ challenge: UltraViewerVerification.Challenge, retry: @escaping () -> Void) -> Bool {
        if self.challenge == nil, !limit.allowsAnother() { return false }
        if self.challenge != challenge { attempt += 1 }
        self.challenge = challenge
        retries.append(retry)
        return true
    }

    /// The ID server let this Mac through.
    func passed() { limit.passed() }

    func complete(with answer: String) {
        guard challenge != nil, let answer = UltraViewerVerification.validAnswer(answer) else { return }
        Self.lock.lock(); Self.storedAnswer = answer; Self.lock.unlock()
        limit.answered()
        let pending = retries
        retries = []; challenge = nil
        for retry in pending { retry() }
    }

    func cancel() {
        retries = []; challenge = nil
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
