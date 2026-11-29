import AppKit
import Foundation
@testable import SpravaApp
import SpravaKit
import SwiftUI
import Testing

/// A file that goes with a message (plan section 8 row 17): dropped on the box the message is written in, or pasted
/// while the person writes in it. It goes to the binder's intake like any other, and the message names it. Invented
/// content only; every test uses a clipboard of its own, never the person's.
@MainActor @Suite(.serialized) struct FileWithMessageTests {
    typealias Runtime = IntakeDropModelTests.Runtime
    static let binder = IntakeDropModelTests.binder
    static let picture = Data("invented image bytes".utf8)

    @MainActor final class Told { var paths: [[String]] = [], binders: [URL] = [] }

    func board(_ fill: (NSPasteboard) -> Void) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("sprava-test-" + UUID().uuidString)); board.clearContents(); fill(board); return board
    }
    func settle(_ model: IntakeDropModel) async throws {
        for _ in 0..<400 where model.busy { try await Task.sleep(for: .milliseconds(5)) }
    }
    func find<V: NSView>(_ type: V.Type, in view: NSView) -> V? {
        (view as? V) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    @Test func thePageIsToldWhereAFileIsOnlyWhenItIsForTheMessage() async throws {
        let root = try IntakeDropModelTests.scratch(), runtime = Runtime(), told = Told()
        defer { try? FileManager.default.removeItem(at: root) }
        let letter = root.appendingPathComponent("Invented letter.pdf"), scan = root.appendingPathComponent("scan.png")
        try Data("Invented letter".utf8).write(to: letter); try Self.picture.write(to: scan)
        let model = IntakeDropModel(send: runtime.send)
        model.mentioned = { told.binders.append($0); told.paths.append($1) }

        await model.add([letter, scan], into: Self.binder)
        #expect(told.paths.isEmpty && runtime.received.count == 2)
        // Only what was added is named: a file that is gone is reported as before and is in no message.
        await model.add([letter, root.appendingPathComponent("gone.pdf"), scan], into: Self.binder, mention: true)
        #expect(told.paths == [["intake/Invented letter.pdf", "intake/scan.png"]] && told.binders == [Self.binder])
        #expect(model.report?.contains("Not added: gone.pdf") == true)
        await model.add([root.appendingPathComponent("gone.pdf")], into: Self.binder, mention: true)
        #expect(told.paths.count == 1)

        // What only the clipboard held is named by the file it became.
        #expect(model.paste(.data(Self.picture, ext: "png", noun: "image"), into: Self.binder, mention: true, now: ClipboardPasteTests.noon))
        try await settle(model)
        #expect(told.paths.last == ["intake/Pasted image 2026-11-28 10.32.11.png"])
        #expect(model.paste(.files([letter]), into: Self.binder, mention: true))
        try await settle(model)
        #expect(told.paths.last == ["intake/Invented letter.pdf"] && told.paths.count == 3)
    }

    @Test func theMessageNamesEachFileOnALineOfItsOwn() async {
        let folder = URL(fileURLWithPath: "/invented/acme"), other = URL(fileURLWithPath: "/invented/harbor")
        let chat = BinderChat(commands: nil, binderID: { $0.lastPathComponent }, readHistory: { _ in ([], nil) })
        await chat.show(folder)
        chat.mention(["intake/Pasted image 2026-11-28 10.32.11.png"], in: folder)
        #expect(chat.draft == "\"intake/Pasted image 2026-11-28 10.32.11.png\"\n")
        chat.draft = "What does this say?"
        chat.mention(["intake/a.pdf", "intake/b.pdf"], in: folder)
        #expect(chat.draft == "What does this say?\n\"intake/a.pdf\"\n\"intake/b.pdf\"\n")
        chat.mention(["intake/c.pdf"], in: folder)
        #expect(chat.draft == "What does this say?\n\"intake/a.pdf\"\n\"intake/b.pdf\"\n\"intake/c.pdf\"\n")
        // Nothing to name changes nothing, and a name that would break the line is left out.
        chat.mention([], in: folder); chat.mention(["", "intake/two\nlines.pdf"], in: folder)
        #expect(chat.draft.hasSuffix("\"intake/c.pdf\"\n") && !chat.draft.contains("lines"))
        // A file added on another binder's page is in that binder's message, whichever is shown when it arrives.
        chat.mention(["intake/d.pdf"], in: other)
        #expect(!chat.draft.contains("d.pdf"))
        await chat.show(other)
        #expect(chat.draft == "\"intake/d.pdf\"\n")
    }

    /// The page as SwiftUI builds it: a field that is no message box above the box a message is written in.
    func page(_ model: IntakeDropModel, _ told: Told) async throws -> (window: NSWindow, host: NSView, overlay: DropTargetView) {
        let page = IntakeDropSurface(folder: Self.binder, enabled: true, model: model, mentioned: { told.binders.append($0); told.paths.append($1) }) {
            VStack(spacing: 20) {
                TextField("Title", text: .constant("")).frame(height: 30)
                TextEditor(text: .constant("")).frame(height: 120).background(MessageBox())
                Spacer()
            }.padding(20)
        }.frame(width: 600, height: 400)
        let host = NSHostingView(rootView: page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        return (window, host, try #require(find(DropTargetView.self, in: host)))
    }

    @Test func aPasteWhileWritingAMessageIsNamedInItAndOneIntoAnotherFieldIsNot() async throws {
        let turn = await FocusedWindows.take()
        defer { turn.release() }
        let runtime = Runtime(), model = IntakeDropModel(send: runtime.send), told = Told()
        let (window, host, overlay) = try await page(model, told)
        let shot = board { $0.setData(Self.picture, forType: .png) }
        overlay.clipboard = { shot }
        let paste = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)!

        // Another field is being edited: the screenshot goes to the binder and is in no message.
        let field = try #require(find(NSTextField.self, in: host))
        #expect(window.makeFirstResponder(field))
        #expect(window.performKeyEquivalent(with: paste))
        try await settle(model)
        #expect(runtime.received.count == 1 && told.paths.isEmpty)

        // The message is being written: the same press adds the file and names it.
        func texts(_ view: NSView) -> [NSTextView] { ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(texts) }
        let box = try #require(texts(host).first { !$0.isFieldEditor })
        // The line that reports the first paste moved the page: laid out again, as it is before any press arrives.
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        let boxIsABox = MessageBoxView.holds(box, in: host)
        // A view that is no longer on the page is in no box.
        let gone = NSTextView(frame: box.frame), goneIsABox = MessageBoxView.holds(gone, in: host)
        #expect(!goneIsABox)
        #expect(boxIsABox)
        #expect(window.makeFirstResponder(box))
        #expect(window.performKeyEquivalent(with: paste))
        try await settle(model)
        #expect(runtime.received.count == 2 && told.paths.count == 1 && told.binders == [Self.binder])
        #expect(told.paths.first?.first?.hasPrefix("intake/Pasted image ") == true && told.paths.first?.first?.hasSuffix(".png") == true)

        // The other field again, on the page as it is now, with the line that reports the paste above it.
        #expect(window.makeFirstResponder(try #require(find(NSTextField.self, in: host))))
        #expect((window.firstResponder as? NSTextView)?.isFieldEditor == true)
        #expect(window.performKeyEquivalent(with: paste))
        try await settle(model)
        #expect(runtime.received.count == 3 && told.paths.count == 1)

        // Nothing is being edited: for the binder alone.
        #expect(window.makeFirstResponder(nil))
        #expect(window.performKeyEquivalent(with: paste))
        try await settle(model)
        #expect(runtime.received.count == 4 && told.paths.count == 1)
    }

    @Test func aFileDroppedOnTheMessageBoxIsNamedInTheMessageAndOneDroppedElsewhereIsNot() async throws {
        let turn = await FocusedWindows.take()
        defer { turn.release() }
        let root = try IntakeDropModelTests.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let letter = root.appendingPathComponent("Invented letter.pdf")
        try Data("Invented letter".utf8).write(to: letter)
        let runtime = Runtime(), model = IntakeDropModel(send: runtime.send), told = Told()
        // The window is held to the end: a view finds the page through it.
        let (window, host, overlay) = try await page(model, told)
        defer { window.orderOut(nil) }
        let marker = try #require(find(MessageBoxView.self, in: host))
        let inside = marker.convert(marker.bounds, to: nil)
        #expect(inside.width > 100 && inside.height > 50)
        let files = board { $0.writeObjects([letter as NSURL]) }
        // The page gives the view its own callbacks again whenever it is drawn, so this one is set before each use.
        var over: [Bool] = []
        func watch() { overlay.onOverMessage = { over.append($0) } }
        watch()

        // Over the page but not the box: the label and the drop are the binder's.
        let elsewhere = Drag(files, at: NSPoint(x: inside.midX, y: inside.minY - 60))
        #expect(!MessageBoxView.holds(windowPoint: elsewhere.at, in: host))
        #expect(overlay.draggingUpdated(elsewhere) == .copy && over.last == false)
        #expect(overlay.performDragOperation(elsewhere))
        try await settle(model)
        #expect(runtime.received.map(\.name) == ["Invented letter.pdf"] && told.paths.isEmpty)

        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        let moved = marker.convert(marker.bounds, to: nil)
        let onBox = Drag(files, at: NSPoint(x: moved.midX, y: moved.midY))
        watch()
        #expect(overlay.draggingUpdated(onBox) == .copy && over.last == true)
        #expect(overlay.performDragOperation(onBox))
        watch()
        overlay.draggingEnded(onBox)
        try await settle(model)
        #expect(runtime.received.count == 2 && told.paths == [["intake/Invented letter.pdf"]] && over.last == false)

        // Dragged words over the box are no file: nothing says the message takes them as one.
        let words = Drag(board { $0.setString("Invented words", forType: .string) }, at: onBox.at)
        watch()
        over.append(true)
        _ = overlay.draggingUpdated(words)
        #expect(over.last == false)
        overlay.draggingExited(words)
    }
}

/// A drag as AppKit describes one to the view under it: a clipboard of its own and a place in the window.
private final class Drag: NSObject, @MainActor NSDraggingInfo {
    let board: NSPasteboard, at: NSPoint
    init(_ board: NSPasteboard, at: NSPoint) { self.board = board; self.at = at }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { at }
    var draggedImageLocation: NSPoint { at }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { board }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
