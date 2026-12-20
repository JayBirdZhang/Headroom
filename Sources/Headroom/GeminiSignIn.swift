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
    @ObservationIgnored private var window: NSWindow?
    /// Gone once the window has done its job. Whatever is still running then has to stop.
    @ObservationIgnored private var finish: ((Outcome) -> Void)?
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// Not for a second login, as the browser's is the first one's.
    @ObservationIgnored private(set) var offersBrowser = true

    private static let start = URL(string: "https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/app")!

    private override init() {
        web = Self.makeWebView()
        super.init()
    }

    static func run(offersBrowser: Bool = true) async -> Outcome {
        let signIn = GeminiSignIn()
        signIn.offersBrowser = offersBrowser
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
        (NSApp.delegate as? AppDelegate)?.ensureMainMenu()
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

    private func dropPage() {
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
    }

    private func close() {
        reading?.cancel()
        dropPage()
        window?.delegate = nil
        window?.contentViewController = nil
        window?.close()
        window = nil
    }

    func useBrowser() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Read Gemini limits with your browser's login?"
        alert.informativeText = """
            Google has no other way to see them. The app reads the Google cookies your browser saved and sends them \
            only to gemini.google.com, to ask for your limits. It never saves them.

            macOS will ask for your browser's “Safe Storage” key next. Choose Always Allow, or Deny to leave Gemini off.
            """
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.end(.useBrowser) }
        }
    }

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
        guard webView.url?.host() == "gemini.google.com", reading == nil else { return }
        reading = Task {
            await read(webView)
            reading = nil
        }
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
        let store = webView.configuration.websiteDataStore.httpCookieStore
        var cookies = await store.allCookies()
        guard finish != nil, GeminiSession.isSignedIn(cookies) else { return }
        message = "Reading your limits"
        for _ in 0..<10 where !GeminiSession.isComplete(cookies) {
            try? await Task.sleep(for: .milliseconds(400))
            guard finish != nil else { return }
            cookies = await store.allCookies()
        }
        let email = (try? await webView.evaluateJavaScript("window.WIZ_global_data && WIZ_global_data.oPEP7c")) as? String
        let name = email.flatMap { $0.contains("@") && $0.count < 100 ? $0 : nil }
        guard finish != nil else { return }
        do {
            let connected = try await GeminiSession.connect(cookies, email: name)
            guard finish != nil else { return }
            if let (session, snapshot) = connected { return end(.signedIn(session, snapshot)) }
            message = "\(name ?? "That account") has no Gemini limits. Try another account."
            dropPage()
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
                if signIn.offersBrowser {
                    Button("Use my browser's login") { signIn.useBrowser() }
                        .buttonStyle(.plain)
                        .fontWeight(.medium)
                        .fixedSize()
                }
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
