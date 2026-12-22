import AppKit
import SwiftUI

/// The native text views belong to a single chat. Changes, Undo buttons and the
/// composer sit between or outside the messages and are never part of a copy.
@MainActor
final class ChatSelection {
    private let views = NSHashTable<ChatTextView>.weakObjects()
    private var anchor: (view: ChatTextView, index: Int)?

    func register(_ view: ChatTextView) { views.add(view) }
    func unregister(_ view: ChatTextView) {
        if anchor?.view === view { clear() }
        views.remove(view)
    }

    func clear(except kept: ChatTextView? = nil) {
        anchor = nil
        for view in views.allObjects where view !== kept && view.selectedRange().length > 0 {
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    func begin(_ view: ChatTextView, at index: Int) {
        clear()
        anchor = (view, index)
        view.setSelectedRange(NSRange(location: index, length: 0))
    }

    func finish() { anchor = nil }

    /// A window's y axis points up. Clamp the endpoints to the visible text
    /// in each bubble, so an upward drag and a downward drag copy in reading order.
    func extend(to point: NSPoint) {
        guard let anchor, let window = anchor.view.window else { return }
        let origin = anchor.view.convert(anchor.view.bounds, to: nil)
        for view in views.allObjects where view.window === window {
            let rect = view.convert(view.bounds, to: nil)
            let start = view === anchor.view ? min(anchor.index, view.length) : (rect.midY > origin.midY ? view.length : 0)
            let end = point.y > rect.maxY ? 0 : point.y < rect.minY ? view.length : view.index(at: point)
            let range = NSRange(location: min(start, end), length: abs(end - start))
            if range != view.selectedRange() { view.setSelectedRange(range) }
        }
    }

    func selectedText(in window: NSWindow) -> NSAttributedString {
        let selected = views.allObjects.filter { $0.window === window && $0.selectedRange().length > 0 }
            .sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        let result = NSMutableAttributedString()
        for view in selected {
            if result.length > 0 { result.append(ChatText.plain("\n\n")) }
            result.append(view.selectedText)
        }
        return result
    }
}

final class ChatTextView: NSTextView, NSTextViewDelegate {
    weak var group: ChatSelection?
    var activate: ((URL) -> Void)?
    private var dragging = false
    private var source: String?
    private var folder: URL?
    private var formatted = false
    var length: Int { textStorage?.length ?? 0 }
    var selectedText: NSAttributedString { attributedString().attributedSubstring(from: selectedRange()) }

    func display(_ text: String, folder: URL?, formatted: Bool) {
        guard text != source || folder != self.folder || formatted != self.formatted else { return }
        if selectedRange().length > 0 || dragging { group?.clear() }
        source = text
        self.folder = folder
        self.formatted = formatted
        textStorage?.setAttributedString(formatted ? ChatText.reply(text, folder: folder) : ChatText.plain(text))
    }

    func index(at point: NSPoint) -> Int {
        min(length, characterIndexForInsertion(at: convert(point, from: nil)))
    }

    override func mouseDown(with event: NSEvent) {
        group?.clear(except: self)
        let index = index(at: event.locationInWindow)
        // Keep AppKit's word/paragraph selection, modified clicks and link handling.
        guard let group, event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .control, .command, .option]).isEmpty,
              index == length || textStorage?.attribute(.link, at: index, effectiveRange: nil) == nil else {
            super.mouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        group.begin(self, at: index)
        dragging = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { super.mouseDragged(with: event); return }
        autoscroll(with: event)
        group?.extend(to: event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { super.mouseUp(with: event); return }
        group?.extend(to: event.locationInWindow)
        group?.finish()
        dragging = false
    }

    override func keyDown(with event: NSEvent) {
        if !event.modifierFlags.contains(.command) { group?.clear(except: self) }
        super.keyDown(with: event)
    }

    override func selectAll(_ sender: Any?) {
        group?.clear(except: self)
        super.selectAll(sender)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = link as? URL { activate?(url) }
        return true
    }

    private var selection: NSAttributedString {
        if let window, let group { return group.selectedText(in: window) }
        return selectedText
    }

    override func copy(_ sender: Any?) { ChatText.copy(selection) }
    @objc private func copyMarkdown(_ sender: Any?) { ChatText.copy(selection, asMarkdown: true) }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        if selectedRange().length > 0 {
            let item = NSMenuItem(title: "Copy as Markdown", action: #selector(copyMarkdown(_:)), keyEquivalent: "")
            item.target = self
            menu?.insertItem(item, at: 0)
        }
        return menu
    }
}

struct SelectableMessage: NSViewRepresentable {
    let text: String
    var folder: URL?
    var formatted = false
    var group: ChatSelection?
    @Environment(\.openURL) private var openURL

    func makeNSView(context: Context) -> ChatTextView {
        let view = ChatTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainer?.widthTracksTextView = false
        view.delegate = view
        return view
    }

    func updateNSView(_ view: ChatTextView, context: Context) {
        if view.group !== group {
            view.group?.unregister(view)
            view.group = group
            group?.register(view)
        }
        view.activate = { [openURL] url in openURL(url) }
        view.display(text, folder: folder, formatted: formatted)
    }

    static func dismantleNSView(_ view: ChatTextView, coordinator: ()) { view.group?.unregister(view) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChatTextView, context: Context) -> CGSize? {
        guard let container = nsView.textContainer, let manager = nsView.layoutManager else { return nil }
        let width = max(1, min(820, proposal.width ?? 820))
        container.containerSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        return CGSize(width: min(width, max(1, ceil(used.maxX))), height: max(1, ceil(used.height)))
    }
}
