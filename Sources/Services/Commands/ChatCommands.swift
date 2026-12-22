import Foundation

/// An authenticated line from the app's binder composer (conversation §§3.2, 6.2).
/// binderID is the binder owner's opaque identity, never a path or a display name.
/// Repeating requestID must recover the same recorded turn, never append or execute the line twice.
public struct ChatSendRequest: Sendable, Equatable {
    public let binderID: String
    public let requestID: UUID
    public let text: String
    public let attachments: [ChatAttachmentReference]
    public init(binderID: String, requestID: UUID, text: String, attachments: [ChatAttachmentReference] = []) {
        self.binderID = binderID; self.requestID = requestID; self.text = text; self.attachments = attachments
    }
}

public enum ChatCommandFailure: Error, Sendable, Equatable {
    case invalidRequest, busy, unavailable, cancelled
    /// The binder's back office refused the line and said why in a fixed line of its own, which the page shows.
    case refused(String)
    /// The turn started and failed; the runtime's reason code, or nil when it no longer knows one.
    /// Why a turn failed, and the Claude account it used, which is the person's own name for it. `engine` is
    /// "codex" when the turn ran on Codex, and nil for Claude.
    case turnFailed(String?, account: String? = nil, engine: String? = nil)
}
public enum ChatTurnCompletion: Sendable, Equatable { case replied, interrupted }

/// A running turn's question about a site new to the binder (conversation.md 18.3.1). The host is for this binder's
/// page only, never logging, notifications or the heartbeat.
public struct ChatSiteQuestion: Sendable, Equatable {
    public let id: UUID
    public let host: String
    /// A command Claude ran asked, not Claude reading: a command can send the binder's files there.
    public let byCommand: Bool
    public init(id: UUID, host: String, byCommand: Bool) { self.id = id; self.host = host; self.byCommand = byCommand }
}
public enum ChatSiteAnswer: String, Sendable, Equatable { case once, always, deny }

/// A site a turn was refused with no answer from the person, which they can allow for the binder under the reply
/// (conversation.md 18.3.1, "Allowing afterwards"). The host is for this binder's page only.
public struct ChatRefusedSite: Sendable, Equatable, Identifiable {
    public let host: String
    /// A command asked, not Claude reading: allowing it lets commands use it too.
    public let byCommand: Bool
    public var id: String { (byCommand ? "command " : "reads ") + host }
    public init(host: String, byCommand: Bool) { self.host = host; self.byCommand = byCommand }
}

/// Text is for this binder's UI only, never logging, notifications or the heartbeat (§3.3).
/// End-of-stream without finished/failed is an incomplete turn, never a successful reply.
public enum ChatReplyEvent: Sendable, Equatable {
    case textDelta(String)
    case preview(String)
    case activity(String)
    /// The question the turn waits on now, or nil once there is none.
    case siteQuestion(ChatSiteQuestion?)
    case binderChanged(ChatBinderChange)
    /// The sites the turn was refused that the person can still allow, sent once the turn has ended.
    case refusedSites([ChatRefusedSite])
    case finished(ChatTurnCompletion)
    case failed(ChatCommandFailure)
}

public struct ChatTurn: Sendable {
    public let binderID: String
    public let requestID: UUID
    public let turnID: UUID
    public let events: AsyncStream<ChatReplyEvent>
    public init(binderID: String, requestID: UUID, turnID: UUID, events: AsyncStream<ChatReplyEvent>) {
        self.binderID = binderID; self.requestID = requestID; self.turnID = turnID; self.events = events
    }
}

/// The screen's injectable send/stream/Stop contract; no engine, transcript or XPC implementation here.
/// A real send handler returns only AFTER the original line and turn identity are durably recorded by
/// BinderStore. This return is acceptance, not completion; the stream reports later engine progress.
/// Dropping a UI subscription is not Stop. Interrupt is scoped to binderID + turnID, is repeatable,
/// and completes only when the supervisor has stopped that turn; earlier applied changes keep Undo (§11).
public struct ChatCommands: Sendable {
    public typealias Send = @Sendable (ChatSendRequest) async throws -> ChatTurn
    public typealias Interrupt = @Sendable (_ binderID: String, _ turnID: UUID) async throws -> Void
    public typealias AnswerSite = @Sendable (_ binderID: String, _ turnID: UUID, _ question: UUID, _ answer: ChatSiteAnswer) async throws -> Void
    /// Adds a site to the binder's list; false when the binder's list would not take it.
    public typealias AllowSite = @Sendable (_ binderID: String, _ site: ChatRefusedSite) async throws -> Bool
    public static let maximumLineBytes = 4 * 1024 * 1024
    public static let maximumAttachments = 64
    private let sendLine: Send
    private let interruptTurn: Interrupt
    private let answerSiteQuestion: AnswerSite?
    private let allowRefusedSite: AllowSite?
    public init(send: @escaping Send, interrupt: @escaping Interrupt, answerSite: AnswerSite? = nil, allowSite: AllowSite? = nil) {
        sendLine = send; interruptTurn = interrupt; answerSiteQuestion = answerSite; allowRefusedSite = allowSite
    }
    public func send(_ request: ChatSendRequest) async throws -> ChatTurn {
        guard Self.validID(request.binderID), request.text.utf8.count <= Self.maximumLineBytes,
              request.attachments.count <= Self.maximumAttachments,
              request.attachments.allSatisfy({ Self.validID($0.captureID) }),
              Set(request.attachments.map(\.captureID)).count == request.attachments.count,
              !request.attachments.isEmpty || !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ChatCommandFailure.invalidRequest
        }
        return try await perform {
            let turn = try await sendLine(request)
            guard turn.binderID == request.binderID, turn.requestID == request.requestID else { throw ChatCommandFailure.unavailable }
            return turn
        }
    }
    public func interrupt(binderID: String, turnID: UUID) async throws {
        guard Self.validID(binderID) else { throw ChatCommandFailure.invalidRequest }
        try await perform { try await interruptTurn(binderID, turnID) }
    }
    /// The person's tap on a running turn's question about a site.
    public func answerSite(binderID: String, turnID: UUID, question: UUID, answer: ChatSiteAnswer) async throws {
        guard Self.validID(binderID), let answerSiteQuestion else { throw ChatCommandFailure.invalidRequest }
        try await perform { try await answerSiteQuestion(binderID, turnID, question, answer) }
    }
    /// The person's tap on Allow for a site an earlier turn was refused.
    public func allowSite(binderID: String, site: ChatRefusedSite) async throws -> Bool {
        guard Self.validID(binderID), (1...253).contains(site.host.utf8.count), let allowRefusedSite else { throw ChatCommandFailure.invalidRequest }
        return try await perform { try await allowRefusedSite(binderID, site) }
    }
    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 1024 && !id.contains("/") && !id.contains("\\") &&
            !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    private func perform<T>(_ action: () async throws -> T) async throws -> T {
        do { try Task.checkCancellation(); return try await action() }
        catch is CancellationError { throw ChatCommandFailure.cancelled }
        catch let error as ChatCommandFailure { throw error }
        catch { throw ChatCommandFailure.unavailable }
    }
}
