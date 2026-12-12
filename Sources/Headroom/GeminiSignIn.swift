import AppKit
import SwiftUI
import UsageCore
import WebKit

/// Google's own sign-in page in a small window with a session of its own, so it doesn't matter which
/// browser, profile or space the user has. The window and its web view exist only while signing in.
@MainActor @Observable
final class GeminiSignIn: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    enum Outcome { case signedIn(GeminiSession, ProviderSnapshot), useBrowser, cancelled }

    private(set) var web: WKWebView
    /// Below the page, when there's something to say.
    private(set) var message: String?
    private(set) var isReading = false
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var finish: ((Outcome) -> Void)?

    private static let start = URL(string: "https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/app")!

    private override init() {
        web = Self.makeWebView()
        super.init()
    }

    static func run() async -> Outcome {
        let signIn = GeminiSignIn()
        let outcome = await withCheckedContinuation { done in
            signIn.finish = { done.resume(returning: $0) }
            signIn.open()
        }
        signIn.close()
        return outcome
    }

    /// Nothing from this session is written to disk by WebKit.
    private static func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // macOS lets only browsers use passkeys for other sites, yet the page sees support for them and starts
        // with one, which fails. This tells it the truth, so it asks for the password.
        configuration.userContentController.addUserScript(WKUserScript(
            source: "delete window.PublicKeyCredential", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 480, height: 640), configuration: configuration)
    }

    private func open() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: GeminiSignInView(signIn: self)))
        window.title = "Sign in to Gemini"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 480, height: 700))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        load()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func load() {
        web.navigationDelegate = self
        web.uiDelegate = self
        web.load(URLRequest(url: Self.start))
    }

    private func end(_ outcome: Outcome) {
        finish?(outcome)
        finish = nil
    }

    private func close() {
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        window?.delegate = nil
        window?.contentViewController = nil
        window?.close()
        window = nil
    }

    func useBrowser() { end(.useBrowser) }
    func windowWillClose(_ notification: Notification) { end(.cancelled) }

    // MARK: The page

    /// Whose page this is, where the password goes.
    private func showAddress() { window?.subtitle = web.url?.host() ?? "" }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let scheme = action.request.url?.scheme?.lowercased() else { return .cancel }
        return scheme == "https" || scheme == "about" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { showAddress() }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        showAddress()
        guard webView.url?.host() == "gemini.google.com", !isReading else { return }
        Task { await read(webView) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        message = "Google's page didn't load. Check your connection."
    }

    /// Links that want a window of their own open in this one.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(action.request)
        return nil
    }

    private func read(_ webView: WKWebView) async {
        isReading = true
        defer { isReading = false }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        var cookies = await store.allCookies()
        guard GeminiSession.isSignedIn(cookies) else { return }
        message = "Reading your limits"
        for _ in 0..<10 where !GeminiSession.isComplete(cookies) {
            try? await Task.sleep(for: .milliseconds(400))
            cookies = await store.allCookies()
        }
        let email = (try? await webView.evaluateJavaScript("window.WIZ_global_data && WIZ_global_data.oPEP7c")) as? String
        let name = email.flatMap { $0.contains("@") && $0.count < 100 ? $0 : nil }
        do {
            if let (session, snapshot) = try await GeminiSession.connect(cookies, email: name) { return end(.signedIn(session, snapshot)) }
            message = "\(name ?? "That account") has no Gemini limits. Try another account."
            web = Self.makeWebView()
            load()
        } catch {
            message = "Signed in, but your limits couldn't be read. Try again later."
        }
    }
}

private struct GeminiSignInView: View {
    var signIn: GeminiSignIn

    var body: some View {
        VStack(spacing: 0) {
            WebPage(web: signIn.web).id(ObjectIdentifier(signIn.web))
            HStack(spacing: 12) {
                Text(signIn.message ?? "Stays on this Mac, only to read your limits")
                    .foregroundStyle(Surface.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button("Use my browser's login") { signIn.useBrowser() }
                    .buttonStyle(.plain)
                    .fontWeight(.medium)
                    .fixedSize()
            }
            .font(.system(size: 12))
            .padding(.horizontal, 16)
            .frame(height: 48)
            .background(.black)
        }
        .frame(minWidth: 420, minHeight: 520)
    }
}

private struct WebPage: NSViewRepresentable {
    var web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
