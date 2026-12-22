import AppKit
@testable import SpravaApp
import SwiftUI
import Testing

@MainActor @Suite
struct ChatTextTests {
    @Test func selectingPartOfTwoParagraphsCopiesOnlyThatRangeWithFormatting() throws {
        let text = ChatText.reply("Before **draft 🐚**\n\n*Next* paragraph after.", folder: nil)
        let range = (text.string as NSString).range(of: "draft 🐚\n\nNext paragraph")
        let selection = text.attributedSubstring(from: range)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        ChatText.copy(selection, to: board)
        #expect(board.string(forType: .string) == selection.string)
        let markdown = "**draft 🐚**\n\n*Next* paragraph"
        #expect(board.string(forType: ChatText.markdown) == markdown)
        let data = try #require(board.data(forType: .rtf))
        let rich = try #require(NSAttributedString(rtf: data, documentAttributes: nil))
        #expect(rich.string == selection.string)
        let regular = try #require(rich.attribute(.font, at: rich.length - 1, effectiveRange: nil) as? NSFont)
        let first = try #require(rich.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(first != regular)
        ChatText.copy(selection, asMarkdown: true, to: board)
        #expect(board.string(forType: .string) == markdown)
        #expect(board.data(forType: .rtf) == nil)
    }

    @Test func stylesSurviveAndPrivateFinderURLsStayOnTheMac() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("note.md"))
        let text = ChatText.reply("# Plan\n\n- Check `note.md`\n- See [example.org](https://example.org/page)\n\n```\n*literal*\n```", folder: root)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        ChatText.copy(text, to: board)
        let markdown = try #require(board.string(forType: ChatText.markdown))
        #expect(markdown.contains("# Plan") && markdown.contains("- Check `note.md`"))
        #expect(markdown.contains("[example.org](https://example.org/page)"))
        #expect(markdown.contains("```\n*literal*\n```"))
        let data = try #require(board.data(forType: .rtf))
        #expect(!String(decoding: data, as: UTF8.self).contains(root.lastPathComponent))
        #expect(!markdown.contains(root.lastPathComponent))
        let rich = try #require(NSAttributedString(rtf: data, documentAttributes: nil))
        let link = (rich.string as NSString).range(of: "example.org")
        #expect(rich.attribute(.link, at: link.location, effectiveRange: nil) != nil)
    }

    @Test func nativeDragAcrossParagraphsAndMessagesInEitherDirection() throws {
        let group = ChatSelection()
        let host = NSHostingView(rootView: VStack {
            SelectableMessage(text: "Start here", group: group)
            ReplyText(text: "A **draft**.\n\nNext line.\n\nMore.", folder: nil, group: group)
        }.frame(width: 380, height: 360))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [ChatTextView] {
            if let text = view as? ChatTextView { return [text] }
            return view.subviews.flatMap(views)
        }
        let texts = views(host)
        let top = try #require(texts.first { $0.string == "Start here" })
        let bottom = try #require(texts.first { $0.string.hasPrefix("A draft") })
        #expect(!bottom.isEditable && bottom.isSelectable)
        func position(_ view: ChatTextView, _ index: Int) throws -> NSPoint {
            let layout = try #require(view.layoutManager), container = try #require(view.textContainer)
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: index), length: 1), in: container)
            #expect(view.bounds.contains(NSPoint(x: rect.midX, y: rect.midY)))
            return view.convert(NSPoint(x: rect.minX + 0.1, y: rect.midY), to: nil)
        }
        func drag(_ view: ChatTextView, _ from: NSPoint, _ to: NSPoint) throws -> String {
            func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try event(.leftMouseDown, from))
            view.mouseDragged(with: try event(.leftMouseDragged, to))
            view.mouseUp(with: try event(.leftMouseUp, to))
            return group.selectedText(in: window).string
        }
        let start = try position(top, 6), end = try position(bottom, 14)
        #expect(try drag(bottom, position(bottom, 2), end) == "draft.\n\nNext")
        let expected = "here\n\nA draft.\n\nNext"
        #expect(try drag(top, start, end) == expected)
        #expect(try drag(bottom, end, start) == expected)
        bottom.display("A **draft**.\n\nNext line.\n\nMore.", folder: nil, formatted: true)
        #expect(group.selectedText(in: window).string == expected)
    }
}
