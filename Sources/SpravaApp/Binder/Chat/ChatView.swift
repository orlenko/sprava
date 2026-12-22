import AppKit
import Services
import SwiftUI

/// The conversation drawn on a binder's page: the thread, then the composer (conversation.md §3.1). The person's lines are
/// plain text; Claude's are drawn by `ReplyText`, which loads nothing by itself.
struct ChatView: View {
    private struct Geometry: Equatable {
        let atBottom: Bool
        let viewport: CGSize
        let contentHeight: CGFloat
        let offset: CGFloat
    }
    @ObservedObject var chat: BinderChat
    /// False while the binder is not connected: its saved turns stay in view, but there is nothing to send to, so
    /// there is no second input on the page, unless an unsent line is kept there, which stays in sight.
    var connected = true
    var openAssistant: () -> Void = {}
    var restartBackground: () -> Void = {}
    var suggestion: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }
    @StateObject private var viewport = ConversationViewport()

    static let emptyHint = "Ask about this binder's to-dos and documents, or ask for a draft."
    /// Over a line kept in the composer of a binder that is not connected, so it is not taken for the to-do box.
    static let unsentNote = "Unsent message, kept here until this binder is connected again."

    /// What the conversation shows. A transcript only with turns in it, so an empty one takes no room; the hint only
    /// where there is someone to ask.
    struct Parts: Equatable { var transcript: Bool; var hint: Bool; var composer: Bool }
    /// A queued message is in the composer's care as a draft is, so the composer stays while one waits.
    static func parts(turns: Int, draft: String, connected: Bool, queued: Bool = false) -> Parts {
        Parts(transcript: turns > 0, hint: connected && turns == 0, composer: connected || !draft.isEmpty || queued)
    }

    /// Whether a binder that is not connected shows its conversation at all: saved turns, a note about them (it
    /// could not be read, say), a message, or an unsent line. Nothing when there is truly nothing.
    static func showsWhileDisconnected(_ chat: BinderChat) -> Bool {
        !chat.entries.isEmpty || chat.historyNote != nil || chat.message != nil || !chat.draft.isEmpty || !chat.queued.isEmpty
    }

    var body: some View {
        let parts = Self.parts(turns: chat.entries.count, draft: chat.draft, connected: connected, queued: !chat.queued.isEmpty)
        VStack(alignment: .leading, spacing: 8) {
            if let note = chat.historyNote { Text(note).font(.caption).foregroundStyle(.secondary) }
            if parts.transcript {
                transcript
            } else if parts.hint {
                Text(Self.emptyHint)
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // The connection panel above says what to do.
                Spacer(minLength: 0)
            }
            if let message = chat.message { Text(verbatim: message).font(.callout).foregroundStyle(.secondary) }
            if parts.composer {
                if !connected { Text(Self.unsentNote).font(.caption).foregroundStyle(.secondary) }
                Composer(chat: chat).frame(maxWidth: 820).frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The message line is plain text that appears where the person is not looking, often while the keyboard is in
        // the box: VoiceOver says it when it appears (#570).
        .onChange(of: chat.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    var transcript: some View {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(chat.entries) { entry in
                            VStack(alignment: .leading, spacing: 8) {
                                EntryView(entry: entry, chat: chat, openAssistant: openAssistant, restartBackground: restartBackground)
                                suggestion(entry.id)
                            }
                            .frame(maxWidth: 820).frame(maxWidth: .infinity)
                            .id(entry.id)
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }
                    .padding(12)
                }
                .onScrollPhaseChange { _, phase in
                    viewport.scrolling(phase == .interacting || phase == .decelerating)
                }
                .onScrollGeometryChange(for: Geometry.self) { geometry in
                    Geometry(atBottom: geometry.visibleRect.maxY >= geometry.contentSize.height - 24,
                             viewport: geometry.containerSize, contentHeight: geometry.contentSize.height,
                             offset: geometry.visibleRect.minY)
                } action: { previous, current in
                    viewport.measured(atBottom: current.atBottom,
                        movedEarlier: current.viewport == previous.viewport && current.offset < previous.offset - 1)
                    if viewport.followsLatest,
                       previous.viewport != current.viewport || previous.contentHeight != current.contentHeight {
                        scroller.scrollTo("latest", anchor: .bottom)
                    }
                }
                .onAppear { viewport.jumpToLatest(); scroller.scrollTo("latest", anchor: .bottom) }
                .onChange(of: chat.folder) { _, _ in
                    viewport.jumpToLatest()
                    scroller.scrollTo("latest", anchor: .bottom)
                }
                .onChange(of: chat.entries.last) { previous, last in
                    if last?.speaker == .person, previous?.id != last?.id { viewport.jumpToLatest() }
                    if viewport.followsLatest { scroller.scrollTo("latest", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !viewport.followsLatest {
                        Button("Jump to latest") {
                            viewport.jumpToLatest()
                            scroller.scrollTo("latest", anchor: .bottom)
                        }
                        .buttonStyle(.borderedProminent).padding(12)
                    }
                }
            }
            .id(chat.folder)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EntryView: View {
    let entry: BinderChat.Entry
    @ObservedObject var chat: BinderChat
    let openAssistant: () -> Void
    let restartBackground: () -> Void

    var body: some View {
        VStack(alignment: entry.speaker == .person ? .trailing : .leading, spacing: 4) {
            Text(entry.speaker == .person ? "You" : "Sprava")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if !entry.text.isEmpty {
                Group {
                    if entry.speaker == .person {
                        Text(verbatim: entry.text).font(.system(size: 14)).textSelection(.enabled)
                    } else {
                        ReplyText(text: entry.text, folder: chat.folder)
                    }
                }
                .padding(8)
                .background(entry.speaker == .person ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8))
                if entry.speaker != .person, entry.state != .replying {
                    // Selecting stops at the end of each block, so a whole reply is copied here.
                    Button("Copy reply") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.text, forType: .string)
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
            if let preview = entry.preview {
                Text("Preview · Still working").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: preview).textSelection(.enabled)
                    .padding(8).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                Button("Copy preview") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(preview, forType: .string)
                }
                .buttonStyle(.link).font(.caption)
            }
            if let activity = entry.activity {
                Label { Text(verbatim: activity) } icon: { ProgressView().controlSize(.small) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let question = entry.siteQuestion { SiteQuestionView(question: question, entry: entry, chat: chat) }
            ForEach(Array(entry.changes.enumerated()), id: \.offset) { _, change in
                HStack(spacing: 8) {
                    Text(verbatim: change.summary).font(.callout)
                    if change.undo != nil {
                        if chat.isUndone(change) {
                            Text("Undone").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button("Undo") { Task { await chat.undo(change) } }.controlSize(.small)
                        }
                    }
                }
            }
            ForEach(entry.refusedSites) { site in RefusedSiteView(site: site, chat: chat) }
            if entry.changesCut {
                Text("More changes were made than this page shows; the binder's history has them all.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            status
        }
        .frame(maxWidth: .infinity, alignment: entry.speaker == .person ? .trailing : .leading)
    }

    @ViewBuilder private var status: some View {
        switch entry.state {
        case .sending: Text("Sending\u{2026}").font(.caption).foregroundStyle(.secondary)
        case .notSent(let why):
            HStack(spacing: 8) {
                Text(verbatim: "Not sent. \(why)").font(.caption).foregroundStyle(.secondary)
                Button("Retry") { Task { await chat.retry(entry) } }.controlSize(.small).disabled(chat.isReplying)
            }
        case .replying where entry.text.isEmpty && entry.activity == nil:
            ProgressView().controlSize(.small)
        case .stopped: Text("Stopped. Changes made before Stop keep their Undo.").font(.caption).foregroundStyle(.secondary)
        case .incomplete, .failed:
            if let problem = entry.problem { notice(problem) }
        default: EmptyView()
        }
    }
}

private extension EntryView {
    func notice(_ problem: ReplyProblem) -> some View {
        let words = problem.words(for: entry)
        return Notice(level: problem.level, title: words.title, detail: words.detail) {
            ForEach(chat.actions(for: entry), id: \.self) { action in
                switch action {
                case .checkReply: Button("Check Reply") { chat.checkReply(entry) }
                case .editAndSend: Button("Edit and Send") { chat.putBack(entry) }
                case .openAssistant: Button("Open Assistant", action: openAssistant)
                case .restart: Button("Restart", action: restartBackground)
                }
            }
        }
    }
}

private struct Composer: View {
    @ObservedObject var chat: BinderChat
    @StateObject private var measure = ComposerMeasure()
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !chat.queued.isEmpty { QueuedLines(chat: chat) }
            DraftEditor(text: Binding(get: { chat.draft }, set: { chat.draft = $0 }))
                .focused($focused)
                .onChange(of: chat.focusRequest, initial: true) { _, request in
                    guard let request else { return }
                    focused = true
                    chat.focused(request)
                }
                .frame(height: measure.height(chat.draft))
                .background(MessageBox())
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measure.width = $0 }
                .disabled(!chat.isAvailable)
            HStack {
                if !chat.isAvailable {
                    Text("This binder cannot hold a conversation yet.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if chat.isReplying {
                    Button(chat.isStopping ? "Stopping\u{2026}" : "Stop") { Task { await chat.stop() } }
                        .keyboardShortcut(.escape, modifiers: [])
                        .disabled(chat.isStopping)
                }
                Button(chat.queuesNext ? "Queue" : "Send") { Task { await chat.send() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!chat.canSend)
                    .help(chat.queuesNext ? QueuedLines.sendHelp : "")
            }
        }
    }
}

/// The messages written while a reply runs, above the box they were typed in: each can go now, be changed or be removed.
private struct QueuedLines: View {
    @ObservedObject var chat: BinderChat

    static let heading = "Queued. Sent when this reply finishes."
    static let sendHelp = "Sent when this reply finishes"
    static let sendNowHelp = "Stop the reply and send this now"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.heading).font(.caption).foregroundStyle(.secondary)
            ForEach(chat.queued) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: line.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.callout).lineLimit(2).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Send Now") { Task { await chat.sendNow(line) } }.help(Self.sendNowHelp)
                    Button("Edit") { chat.edit(line) }
                    Button("Remove") { chat.remove(line) }
                }
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Measure only enough text to fill the bounded composer; the editor retains and scrolls the whole draft.
@MainActor
private final class ComposerMeasure: ObservableObject {
    @Published var width: CGFloat = 600
    func height(_ text: String) -> CGFloat {
        let measured = String(text.prefix(8_000)) + "\n"
        let size = (measured as NSString).boundingRect(
            with: NSSize(width: max(60, width - 24), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.preferredFont(forTextStyle: .body)])
        return min(160, max(DraftEditor.minHeight, ceil(size.height) + 20))
    }
}
