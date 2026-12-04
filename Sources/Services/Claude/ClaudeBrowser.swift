import Brains
import Foundation
import SpravaKit

/// The binder's browser, as a session's tools see it (decisions.md D53, conversation.md 18.3.4). The browser itself is
/// a pane in the app, with the person's hands on it: they pass a "are you human" check or sign in there, and the
/// session then reads the pages in the same browser session. A tool call waits here until the app has done it:
/// `chat_poll` carries the request to the app, which is how the turn is watched anyway, and `chat_browser_result`
/// brings the answer back. Nothing of a page is logged: its address and text go to the session and the app only.
final class ClaudeBrowser: @unchecked Sendable {
    struct Request: Sendable, Equatable {
        let id: UUID
        /// `open`, `text`, `run` or `ask`.
        let action: String
        let fields: [String: String]
    }

    static let server = "browser"
    static let names: Set<String> = ["browser_open", "browser_text", "browser_run", "browser_ask_person"]
    /// How long a request may wait for the app to pick it up, in seconds, before the session is told the binder's
    /// window is not open; and how long the app has to do it once it did. Asking the person has no limit but the turn's.
    static let pickup: TimeInterval = 20, doing: TimeInterval = 120
    /// The app repeats its poll while it watches a turn. A request it took and has not asked about for this long is
    /// one whose window is gone, so a wait for the person ends too when the app has quit.
    static let absent: TimeInterval = 60
    static let maximumText = 256 * 1024, maximumScript = 64 * 1024, maximumAddress = 8 * 1024, maximumMessage = 500

    private struct Held { let request: Request; var taken: Date?; var seen: Date?; var result: JSONObject? }
    private let lock = NSCondition()
    private var held: [Held] = []
    private var ended = false
    private let pickup: TimeInterval, doing: TimeInterval, absent: TimeInterval
    private let stopped: @Sendable () -> Bool
    private let now: @Sendable () -> Date

    /// `stopped` is the turn's own stop flag. A call waits on the thread that also watches the session's process, so
    /// the wait looks at the flag itself: whatever stops the turn (Stop, disconnecting, a binder turned off) ends
    /// the wait with no one having to remember this object.
    init(pickup: TimeInterval = ClaudeBrowser.pickup, doing: TimeInterval = ClaudeBrowser.doing, absent: TimeInterval = ClaudeBrowser.absent,
         stopped: @escaping @Sendable () -> Bool = { false }, now: @escaping @Sendable () -> Date = { Date() }) {
        self.pickup = pickup; self.doing = doing; self.absent = absent; self.stopped = stopped; self.now = now
    }

    static let closed = "The binder's window is not open in Sprava, so its browser cannot be used now. Tell the person, and go on with what does not need it."
    static let slow = "The browser did not finish in time. The page may still be loading; read it again with browser_text, or tell the person."
    static let stopped = "The turn was stopped."

    /// One tool call from the session, on the thread that answers it: queued for the app, and answered when the app
    /// brings the result, the app is found not to be watching, or the turn ends.
    func call(_ name: String, _ args: JSONObject) -> ClaudeAppTools.Answer {
        func refuse(_ message: String) -> ClaudeAppTools.Answer { .init(content: .obj([("error", .str("refused")), ("message", .str(message))]), refused: true) }
        var fields: [String: String] = [:]
        let action: String
        switch name {
        case "browser_open":
            guard let address = args["url"]?.stringValue, (1...Self.maximumAddress).contains(address.utf8.count),
                  let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
                return refuse("Give one web address that starts with https:// or http://.")
            }
            action = "open"; fields["url"] = address
        case "browser_text":
            action = "text"
        case "browser_run":
            guard let script = args["javascript"]?.stringValue, (1...Self.maximumScript).contains(script.utf8.count) else {
                return refuse("Give the JavaScript to run in the page, at most \(Self.maximumScript / 1024) KB.")
            }
            action = "run"; fields["javascript"] = script
        case "browser_ask_person":
            guard let message = args["message"]?.stringValue.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
                  (1...Self.maximumMessage).contains(message.count), !message.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                return refuse("Say in one line, at most \(Self.maximumMessage) characters, what the person should do in the browser.")
            }
            action = "ask"; fields["message"] = message
        default:
            return refuse("No such browser tool.")
        }
        let request = Request(id: UUID(), action: action, fields: fields)
        lock.lock(); defer { lock.unlock() }
        guard !ended, !stopped() else { return refuse(Self.stopped) }
        held.append(Held(request: request, taken: nil, seen: nil, result: nil))
        let queued = now()
        while true {
            guard let index = held.firstIndex(where: { $0.request.id == request.id }) else { return refuse(Self.stopped) }
            if let result = held[index].result {
                held.remove(at: index)
                return .init(content: .obj(result.entries.map { ($0.key, $0.value) }), refused: result["error"] != nil)
            }
            if ended || stopped() { held.remove(at: index); return refuse(Self.stopped) }
            let now = now()
            if let taken = held[index].taken {
                if now >= (held[index].seen ?? taken).addingTimeInterval(absent) { held.remove(at: index); return refuse(Self.closed) }
                if action != "ask", now >= taken.addingTimeInterval(doing) { held.remove(at: index); return refuse(Self.slow) }
            } else if now >= queued.addingTimeInterval(pickup) {
                held.remove(at: index); return refuse(Self.closed)
            }
            // Woken by a result or the end; otherwise it looks again soon, for the stop flag and the times above.
            _ = lock.wait(until: Date().addingTimeInterval(0.2))
        }
    }

    /// The request for the app to do now, if any: the oldest one with no result. `chat_poll` calls this, and a
    /// request's time to be done starts the first time it is returned. Returned again on every poll until answered, so
    /// an app that restarted its view still finds it.
    func request() -> Request? {
        lock.lock(); defer { lock.unlock() }
        guard let index = held.firstIndex(where: { $0.result == nil }) else { return nil }
        let now = now()
        if held[index].taken == nil { held[index].taken = now }
        held[index].seen = now
        return held[index].request
    }

    /// Whether a tool call waits for the app. Asking takes nothing: the call's times run as if nobody had asked.
    var waits: Bool {
        lock.lock(); defer { lock.unlock() }
        return held.contains { $0.result == nil }
    }

    /// The app's result for the request with `id`; false when it is no longer waited for.
    @discardableResult
    func finish(_ id: UUID, _ result: JSONObject) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let index = held.firstIndex(where: { $0.request.id == id && $0.result == nil }) else { return false }
        held[index].result = result
        lock.broadcast()
        return true
    }

    /// The turn is over or stopped: every waiting call is answered, and nothing more is taken.
    func end() {
        lock.lock(); defer { lock.unlock() }
        ended = true
        lock.broadcast()
    }

    static func requestJSON(_ request: Request) -> JSONValue {
        .obj([("id", .str(request.id.uuidString)), ("action", .str(request.action))] + request.fields.keys.sorted().map { ($0, .str(request.fields[$0]!)) })
    }

    /// What the app sent back, cut to what a session is given: the page's address, title and text, a script's value,
    /// or the reason it could not be done. A page chooses its own title, address and text, so nothing here refuses
    /// for size: whatever is too long is cut, and cut text is marked. A result always settles the call that waits.
    static func result(_ request: JSONObject) -> JSONObject {
        func cut(_ text: String, _ limit: Int) -> String { text.utf8.count <= limit ? text : String(decoding: text.utf8.prefix(limit), as: UTF8.self) }
        var result = JSONObject()
        if let error = request["error"]?.stringValue {
            result.set("error", .str("refused")); result.set("message", .str(cut(error, 2_000)))
            return result
        }
        for name in ["url", "title"] {
            if let value = request[name]?.stringValue { result.set(name, .str(cut(value, maximumAddress))) }
        }
        var truncated = request["truncated"] == .bool(true)
        for name in ["text", "value"] {
            guard let value = request[name]?.stringValue else { continue }
            if value.utf8.count > maximumText { truncated = true }
            result.set(name, .str(cut(value, maximumText)))
        }
        if truncated { result.set("truncated", .bool(true)) }
        if request["done"] == .bool(true) { result.set("done", .bool(true)) }
        return result
    }

    private static func schema(_ properties: [(String, JSONValue)], required: [String]) -> JSONValue {
        .obj([("type", .str("object")), ("properties", .obj(properties)), ("required", .array(required.map { .str($0) })), ("additionalProperties", .bool(false))])
    }
    static let tools: [ClaudeAppTools.Tool] = [
        .init(name: "browser_open",
              description: "Opens a web address in this binder's browser, a pane in Sprava that the person sees and can use, and returns the page's address, title and visible text once it has loaded. The browser keeps its cookies for this binder, so a sign-in or a check the person passed there still holds. Use it for a site that refuses WebFetch or needs the person: one that asks whether the visitor is human, or needs a sign-in.",
              schema: schema([("url", .obj([("type", .str("string")), ("description", .str("An https:// or http:// address."))]))], required: ["url"])),
        .init(name: "browser_text",
              description: "Returns the address, title and visible text of the page now shown in this binder's browser, after whatever the person or a script did there.",
              schema: schema([], required: [])),
        .init(name: "browser_run",
              description: "Runs JavaScript in the page now shown in this binder's browser and returns its value as JSON text: the body of an async function, so use return, and await where needed. Use it to click, fill a form, follow a link (location.href = ...), or pull out a table. Go at a person's pace on sites that limit automated requests.",
              schema: schema([("javascript", .obj([("type", .str("string")), ("description", .str("For example: return [...document.querySelectorAll('a')].map(a => a.href)"))]))], required: ["javascript"])),
        .init(name: "browser_ask_person",
              description: "Shows the person a line above this binder's browser saying what you need them to do there, such as pass the check or sign in, and waits until they tap Done. Then read the page with browser_text.",
              schema: schema([("message", .obj([("type", .str("string")), ("description", .str("One line, in the person's language."))]))], required: ["message"])),
    ]

    /// The browser tools beside a turn's other tools.
    func appTools(with other: ClaudeAppTools?) -> ClaudeAppTools {
        ClaudeAppTools(tools: (other?.tools ?? []) + Self.tools) { [self] name, args in
            if Self.names.contains(name) { return call(name, args) }
            return other?.call(name, args) ?? .init(content: .obj([("error", .str("refused")), ("message", .str("No such tool."))]), refused: true)
        }
    }
}
