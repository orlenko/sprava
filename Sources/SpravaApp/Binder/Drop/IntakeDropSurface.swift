import AppKit
import SwiftUI

/// A binder's whole page as a drop target: emails dragged from Outlook or Mail, attachments, and files from Finder go to the
/// binder's `intake/`, where each becomes a card to file. Text dragged onto a text being edited stays that text's own.
/// ⌘V on the page takes the clipboard the same way (`ClipboardPaste`): copied files, a screenshot, a PDF, text.
/// A file dropped on the box a message is written in (`MessageBox`), or pasted while the person writes in it, goes to
/// `intake/` like any other and is also named in that message, so the binder's agent reads it (plan section 8 row 17).
struct IntakeDropSurface<Content: View>: View {
    let folder: URL
    let enabled: Bool
    let content: Content
    /// Given the binder and the paths in it of files added for the message being written.
    let mentioned: @MainActor (URL, [String]) -> Void
    @StateObject private var model: IntakeDropModel
    @State private var targeted = false
    @State private var overMessage = false

    init(folder: URL, enabled: Bool, model: @autoclosure @escaping () -> IntakeDropModel = IntakeDropModel(),
         mentioned: @escaping @MainActor (URL, [String]) -> Void = { _, _ in }, @ViewBuilder content: () -> Content) {
        self.folder = folder
        self.enabled = enabled
        self.content = content()
        self.mentioned = mentioned
        _model = StateObject(wrappedValue: model())
    }

    private func take(_ drop: DropTargetView.Drop, mention: Bool) -> Bool {
        model.mentioned = mentioned
        switch drop {
        case .files(let urls, let promises): return model.drop(urls, promises: promises, into: folder, mention: mention)
        case .text(let html, let plain): return model.dropText(html: html, plain: plain, into: folder)
        case .pasted(let content, let withoutAttachments):
            return model.paste(content, withoutAttachments: withoutAttachments, into: folder, mention: mention)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let report = model.report {
                HStack(alignment: .firstTextBaseline) {
                    // No vertical fixedSize: outside a List, it would make the window's minimum height that of the
                    // report wrapped at no width, thousands of points, and push the page above the window's top.
                    Text(verbatim: report).font(.callout).foregroundStyle(model.problem ? .orange : .secondary)
                        .lineLimit(8).textSelection(.enabled).help(report)
                    Spacer(minLength: 0)
                    Button { model.dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Dismiss")
                }
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 6)
            }
            content
        }
        .overlay {
            if enabled {
                ZStack {
                    DropTarget(targeted: $targeted, overMessage: $overMessage, refused: { model.explainWebDrag() },
                               forMessage: { take($0, mention: true) }) { take($0, mention: false) }
                    if targeted {
                        RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.06))
                        RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
                        Label(overMessage ? "Release to add to intake and to your message" : "Release to add to this binder's intake",
                              systemImage: overMessage ? "paperclip" : "tray.and.arrow.down")
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.accentColor))
                            .allowsHitTesting(false)
                    }
                    if model.busy {
                        ProgressView().controlSize(.small).padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .allowsHitTesting(false)
                    }
                }
                .padding(2)
            }
        }
    }
}

/// The AppKit view that takes the drag: file URLs; the file promises Outlook, Mail and Photos send instead, which must
/// be asked for while the drop is performed; and selected text, which is how a message leaves a web app such as
/// Outlook on the web, whose dragged messages carry only the page's own data.
private struct DropTarget: NSViewRepresentable {
    @Binding var targeted: Bool
    @Binding var overMessage: Bool
    let refused: () -> Void
    let forMessage: (DropTargetView.Drop) -> Bool
    let dropped: (DropTargetView.Drop) -> Bool

    func makeNSView(context: Context) -> DropTargetView {
        let view = DropTargetView()
        view.registerForDraggedTypes(DropTargetView.types)
        return view
    }

    func updateNSView(_ view: DropTargetView, context: Context) {
        let binding = $targeted
        view.onTargeted = { value in if binding.wrappedValue != value { binding.wrappedValue = value } }
        let over = $overMessage
        view.onOverMessage = { value in if over.wrappedValue != value { over.wrappedValue = value } }
        view.onRefused = refused
        view.onDrop = dropped
        view.onMessageDrop = forMessage
    }
}

/// Put behind the box a message is written in, so the page knows where that box is: `.background(MessageBox())`.
/// A drop there, or a paste while the person writes in it, is for the message.
struct MessageBox: NSViewRepresentable {
    func makeNSView(context: Context) -> MessageBoxView { MessageBoxView() }
    func updateNSView(_ view: MessageBoxView, context: Context) {}
}

final class MessageBoxView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static func boxes(in view: NSView) -> [MessageBoxView] {
        guard !view.isHidden else { return [] }
        return ((view as? MessageBoxView).map { [$0] } ?? []) + view.subviews.flatMap(boxes)
    }

    /// Whether a point of the window is over a message box somewhere in `content`.
    static func holds(windowPoint point: NSPoint, in content: NSView) -> Bool {
        boxes(in: content).contains { $0.convert($0.bounds, to: nil).contains(point) }
    }

    /// Whether `text`, the text being edited, is a message box's: its middle lies in one.
    static func holds(_ text: NSView, in content: NSView) -> Bool {
        guard text.isDescendant(of: content) else { return false }
        let shown = text.convert(text.visibleRect, to: nil)
        return !shown.isEmpty && holds(windowPoint: NSPoint(x: shown.midX, y: shown.midY), in: content)
    }
}

final class DropTargetView: NSView {
    enum Drop { case files([URL], [NSFilePromiseReceiver]), text(html: String?, plain: String?), pasted(ClipboardPaste.Content, withoutAttachments: Bool) }
    /// What a drag offers: files or promises; selected text; only a web page's private data (a message dragged out of
    /// a web app); or nothing Sprava can take.
    enum Offer: Equatable { case files, text, webOnly, nothing }
    static let webData = NSPasteboard.PasteboardType("org.chromium.web-custom-data")
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .html, .string, webData]
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    private static let classes: [AnyClass] = [NSFilePromiseReceiver.self, NSURL.self]
    private static let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    var onTargeted: (Bool) -> Void = { _ in }
    var onRefused: () -> Void = {}
    var onDrop: (Drop) -> Bool = { _ in false }
    /// Files dropped on a message box, or files, a PDF or an image pasted while the person writes in one. Without
    /// it they go the way every drop goes.
    var onMessageDrop: ((Drop) -> Bool)?
    var onOverMessage: (Bool) -> Void = { _ in }
    /// The text being edited that a text drag is over, which gets that drag instead of this view.
    private var editor: NSTextView?
    /// The clipboard ⌘V reads; a test gives its own.
    var clipboard: () -> NSPasteboard = { .general }

    /// ⌘V anywhere on the page. A window offers a key press to every view in it before the menu gets it, so this
    /// view sees the paste wherever the insertion point is. While a text is being edited, text on the clipboard is
    /// that text's own and goes on to the Edit menu's Paste; files, a PDF and an image come to the binder even then.
    /// With no text being edited, text comes to the binder too, as a dragged selection does. A press that brings
    /// nothing the page takes goes on untouched.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard ClipboardPaste.isPaste(event), !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
        let pasteboard = clipboard(), kind = ClipboardPaste.kind(of: pasteboard)
        let editing = (window?.firstResponder as? NSTextView)?.isEditable == true
        guard kind != .nothing, !(editing && ClipboardPaste.staysInEditor(kind)), let content = ClipboardPaste.content(of: pasteboard) else {
            return super.performKeyEquivalent(with: event)
        }
        // The press was the binder's; when the page is still busy with the last one, it says so with the system's sound.
        let writing = (window?.firstResponder as? NSTextView).flatMap { text in window?.contentView.map { MessageBoxView.holds(text, in: $0) } } ?? false
        let take = writing ? onMessageDrop ?? onDrop : onDrop
        if !take(.pasted(content, withoutAttachments: ClipboardPaste.leavesAttachments(pasteboard))) { NSSound.beep() }
        return true
    }

    /// Clicks and scrolling go on to the page underneath; only drags stop here.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func editor(in content: NSView, atWindowPoint point: NSPoint) -> NSTextView? {
        let inParent = content.superview?.convert(point, from: nil) ?? point
        guard let text = content.hitTest(inParent) as? NSTextView, text.isEditable else { return nil }
        return text
    }

    /// Follows a drag of text onto and off a text being edited. Files always come to the binder.
    private func routeToEditor(_ sender: NSDraggingInfo) -> NSTextView? {
        let current = Self.offer(sender.draggingPasteboard) == .text ? window?.contentView.flatMap { Self.editor(in: $0, atWindowPoint: sender.draggingLocation) } : nil
        if current !== editor {
            editor?.draggingExited(sender)
            editor = current
            _ = editor?.draggingEntered(sender)
        }
        return current
    }

    static func offer(_ pasteboard: NSPasteboard) -> Offer {
        if pasteboard.canReadObject(forClasses: classes, options: options) { return .files }
        let types = pasteboard.types ?? []
        if types.contains(.html) || types.contains(.string) { return .text }
        return types.contains(webData) ? .webOnly : .nothing
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let offer = Self.offer(sender.draggingPasteboard)
        if offer == .webOnly { onRefused() }
        return dragging(sender, offer: offer)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragging(sender, offer: Self.offer(sender.draggingPasteboard))
    }
    private func dragging(_ sender: NSDraggingInfo, offer: Offer) -> NSDragOperation {
        if let editor = routeToEditor(sender) {
            onTargeted(false); onOverMessage(false)
            return editor.draggingUpdated(sender)
        }
        onOverMessage(offer == .files && overMessageBox(sender))
        onTargeted(offer == .files || offer == .text)
        return offer == .files || offer == .text ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        editor?.draggingExited(sender)
        editor = nil
        onTargeted(false); onOverMessage(false)
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        editor = nil
        onTargeted(false); onOverMessage(false)
    }
    private func overMessageBox(_ sender: NSDraggingInfo) -> Bool {
        window?.contentView.map { MessageBoxView.holds(windowPoint: sender.draggingLocation, in: $0) } ?? false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        editor?.prepareForDragOperation(sender) ?? true
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        editor?.concludeDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let editor { return editor.performDragOperation(sender) }
        let pasteboard = sender.draggingPasteboard
        switch Self.offer(pasteboard) {
        case .files:
            let objects = pasteboard.readObjects(forClasses: Self.classes, options: Self.options) ?? []
            let take = overMessageBox(sender) ? onMessageDrop ?? onDrop : onDrop
            return take(.files(objects.compactMap { $0 as? URL }, objects.compactMap { $0 as? NSFilePromiseReceiver }))
        case .text:
            return onDrop(.text(html: pasteboard.string(forType: .html), plain: pasteboard.string(forType: .string)))
        case .webOnly, .nothing:
            return false
        }
    }
}
