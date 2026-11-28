import AppKit
import SpravaKit
import SwiftUI
import WebKit

/// A binder's browser (decisions.md D53, conversation.md 18.3.4): a window with a web view that the person and the
/// binder's Claude both use. The person passes a "are you human" check or signs in there; Claude's browser tools then
/// read and work in the same pages. Cookies are kept per binder and last between conversations. Nothing of a page is
/// logged.
@MainActor
final class BinderBrowser: NSObject, ObservableObject, WKNavigationDelegate, NSWindowDelegate {
    /// What a turn's browser tool waits for, as `chat_poll` carries it.
    struct Request: Equatable {
        let id: UUID
        let action: String
        let fields: [String: String]
    }
    struct Asking: Equatable { let id: UUID; let message: String }

    nonisolated static let maximumText = 256 * 1024
    private static var open: [String: BinderBrowser] = [:]

    /// The browser of the binder with this id, made the first time it is asked for.
    static func of(binder id: String, name: String) -> BinderBrowser {
        if let browser = open[id] { browser.name = name; return browser }
        let browser = BinderBrowser(binder: id, name: name)
        open[id] = browser
        return browser
    }

    /// The binder's browser if one was made, for what only matters when it exists.
    static func existing(binder id: String) -> BinderBrowser? { open[id] }

    @Published private(set) var address = ""
    @Published private(set) var loading = false
    @Published private(set) var asking: Asking?
    @Published var typed = ""
    let web: WKWebView
    private var name: String
    private var window: NSWindow?
    private var loads: [CheckedContinuation<String?, Never>] = []
    private var answers: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var doing: Set<UUID> = []
    /// What a finished request found, kept until the turn ends, and the requests whose result is on its way.
    private var results: [UUID: [(String, JSONValue)]] = [:]
    private var sending: Set<UUID> = []

    /// `store` is given by tests, which keep nothing on disk.
    init(binder id: String, name: String, store: WKWebsiteDataStore? = nil) {
        self.name = name
        let configuration = WKWebViewConfiguration()
        // The binder's own cookies and site data, apart from Safari's and from other binders'.
        configuration.websiteDataStore = store ?? WKWebsiteDataStore(forIdentifier: Self.store(id))
        // Sites that sort visitors by browser take a web view with no version for something unknown.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 760), configuration: configuration)
        super.init()
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
    }

    /// The id of the binder's site data: the binder's own id when it is a UUID, or one made from its text.
    nonisolated static func store(_ id: String) -> UUID {
        if let uuid = UUID(uuidString: id) { return uuid }
        var bytes = [UInt8](repeating: 0, count: 16)
        for (index, byte) in id.utf8.enumerated() { bytes[index % 16] = bytes[index % 16] &* 31 &+ byte }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The request in a poll's reply, if it carries one this page can do.
    nonisolated static func request(_ value: JSONObject) -> Request? {
        guard let wanted = value["browser_request"], let id = wanted["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
              let action = wanted["action"]?.stringValue, ["open", "text", "run", "ask"].contains(action) else { return nil }
        var fields: [String: String] = [:]
        for name in ["url", "javascript", "message"] { if let text = wanted[name]?.stringValue { fields[name] = text } }
        return Request(id: id, action: action, fields: fields)
    }

    /// Does what a turn's tool asked, once per request however often the poll repeats it, and hands the result to
    /// `send`, which takes it to the runtime and says whether it arrived. The poll repeats a request until the
    /// runtime has its result, so a result that did not arrive is sent again on the next poll, with nothing done
    /// twice in the page.
    func take(_ request: Request, send: @escaping @MainActor (UUID, [(String, JSONValue)]) async -> Bool) {
        if doing.insert(request.id).inserted {
            Task { @MainActor in
                let result = await perform(request)
                results[request.id] = result
                await deliver(request.id, result, send)
            }
        } else if let result = results[request.id] {
            Task { @MainActor in await deliver(request.id, result, send) }
        }
    }

    private func deliver(_ id: UUID, _ result: [(String, JSONValue)], _ send: @MainActor (UUID, [(String, JSONValue)]) async -> Bool) async {
        guard sending.insert(id).inserted else { return }
        defer { sending.remove(id) }
        if await send(id, result) { results[id] = nil }
    }

    func perform(_ request: Request) async -> [(String, JSONValue)] {
        switch request.action {
        case "open":
            guard let url = request.fields["url"].flatMap(URL.init(string:)) else { return [("error", .str("That is not a web address."))] }
            show(front: false)
            if let problem = await load(url) { return [("error", .str(problem))] }
            return await page()
        case "text":
            return await page()
        case "run":
            do {
                let value = try await web.callAsyncJavaScript(request.fields["javascript"] ?? "", arguments: [:], in: nil, contentWorld: .page)
                // What the script did may have started a load; give it a moment so the address read next is the new one.
                try? await Task.sleep(for: .milliseconds(300))
                return [("url", .str(web.url?.absoluteString ?? "")), ("value", .str(Self.text(of: value)))]
            } catch {
                return [("error", .str("The script failed: \((error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription)"))]
            }
        case "ask":
            asking = Asking(id: request.id, message: request.fields["message"] ?? "")
            show(front: true)
            await withCheckedContinuation { answers[request.id] = $0 }
            return [("done", .bool(true))] + (await page())
        default:
            return [("error", .str("The browser cannot do that."))]
        }
    }

    /// The person's tap on Done: Claude goes on.
    func done() {
        guard let asking else { return }
        self.asking = nil
        answers.removeValue(forKey: asking.id)?.resume()
    }

    /// The turn that asked is over: its line goes, and whatever it waited for is let go.
    func turnEnded() {
        asking = nil
        results = [:]
        let waiting = answers
        answers = [:]
        for continuation in waiting.values { continuation.resume() }
    }

    /// The address the person typed: a whole one, a site's name, or words to search for.
    func go() {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = Self.address(typed: text) else { return }
        web.load(URLRequest(url: url))
    }

    nonisolated static func address(typed: String) -> URL? {
        if typed.contains("://"), let url = URL(string: typed), ["https", "http", "file"].contains(url.scheme?.lowercased() ?? "") { return url }
        if !typed.contains(" "), typed.contains("."), let url = URL(string: "https://" + typed), url.host?.isEmpty == false { return url }
        var search = URLComponents(string: "https://duckduckgo.com/")
        search?.queryItems = [URLQueryItem(name: "q", value: typed)]
        return search?.url
    }

    /// A script's value as text: JSON when it is JSON, its description when it is not.
    nonisolated static func text(of value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let text = value as? String { return text }
        if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(value)"
    }

    /// The page as a session reads it: its address, its title and its visible text, cut at the limit.
    func page() async -> [(String, JSONValue)] {
        let text = (try? await web.evaluateJavaScript("document.body ? document.body.innerText : ''")) as? String ?? ""
        var result: [(String, JSONValue)] = [("url", .str(web.url?.absoluteString ?? "")), ("title", .str(web.title ?? ""))]
        if text.utf8.count > Self.maximumText {
            result.append(("text", .str(String(decoding: text.utf8.prefix(Self.maximumText), as: UTF8.self))))
            result.append(("truncated", .bool(true)))
        } else {
            result.append(("text", .str(text)))
        }
        return result
    }

    /// Loads `url` and waits until the page has loaded or failed; the reason when it failed.
    func load(_ url: URL) async -> String? {
        web.load(URLRequest(url: url))
        return await finishLoading()
    }

    func load(html: String) async -> String? {
        web.loadHTMLString(html, baseURL: nil)
        return await finishLoading()
    }

    private func finishLoading() async -> String? {
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            self?.loaded("The page did not finish loading in a minute. What has loaded can still be read.")
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { loads.append($0) }
    }

    private func loaded(_ problem: String?) {
        let waiting = loads
        loads = []
        for continuation in waiting { continuation.resume(returning: problem) }
    }

    func show(front: Bool) {
        // Under tests there is no app to show a window in.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        if window == nil {
            let made = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
            made.isReleasedWhenClosed = false
            made.delegate = self
            made.contentView = NSHostingView(rootView: BinderBrowserView(browser: self))
            made.center()
            window = made
        }
        window?.title = "\(name): browser"
        if front { NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil) } else { window?.orderFront(nil) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { loading = true }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { address = webView.url?.absoluteString ?? ""; typed = address }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false; address = webView.url?.absoluteString ?? ""; typed = address
        loaded(nil)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        loaded("The page did not load: \(error.localizedDescription)")
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        loaded("The page did not load: \(error.localizedDescription)")
    }
}

/// The browser window's content: where the person types an address, the line Claude asks with, and the page.
struct BinderBrowserView: View {
    @ObservedObject var browser: BinderBrowser

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { browser.web.goBack() } label: { Image(systemName: "chevron.left") }.help("Back")
                Button { browser.web.goForward() } label: { Image(systemName: "chevron.right") }.help("Forward")
                Button { browser.web.reload() } label: { Image(systemName: "arrow.clockwise") }.help("Reload")
                TextField("Address or search", text: $browser.typed).textFieldStyle(.roundedBorder).autocorrectionDisabled().onSubmit { browser.go() }
                if browser.loading { ProgressView().controlSize(.small) }
            }
            .padding(8)
            if let asking = browser.asking {
                HStack(spacing: 10) {
                    Text(verbatim: "Claude asks: \(asking.message)").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Done") { browser.done() }.keyboardShortcut(.defaultAction)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.15))
            }
            Divider()
            WebPage(web: browser.web)
        }
        .frame(minWidth: 600, minHeight: 400)
    }
}

private struct WebPage: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
