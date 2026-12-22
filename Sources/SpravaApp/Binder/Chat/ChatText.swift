import AppKit
import SwiftUI

/// One text storage for the message. Selection and pasteboard ranges are both in UTF-16.
@MainActor
enum ChatText {
    private static let markup = NSAttributedString.Key("SpravaInlineMarkup")
    private static let prefix = NSAttributedString.Key("SpravaBlockPrefix")
    private static let bullet = NSAttributedString.Key("SpravaBullet")
    static let markdown = NSPasteboard.PasteboardType("net.daringfireball.markdown")

    static func plain(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
    }

    static func reply(_ text: String, folder: URL?) -> NSAttributedString {
        guard text.utf8.count <= ReplyMarkdown.longestRendered else { return plain(text) }
        let output = NSMutableAttributedString()
        var previousItem = false
        for block in ReplyMarkdown.blocks(text) {
            let line = NSMutableAttributedString()
            let style = NSMutableParagraphStyle()
            var item = false
            switch block {
            case .heading(let level, let words):
                append(words, to: line, folder: folder, heading: level)
                if line.length > 0 {
                    var first = NSRange()
                    _ = line.attributes(at: 0, effectiveRange: &first)
                    line.addAttribute(prefix, value: String(repeating: "#", count: level) + " ", range: first)
                }
                style.paragraphSpacingBefore = 4
            case .item(let marker, let depth, let words):
                item = true
                style.firstLineHeadIndent = CGFloat(depth) * 16
                style.headIndent = style.firstLineHeadIndent + 30
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                style.paragraphSpacing = 4
                line.append(NSAttributedString(string: marker + "\t", attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor, bullet: String(repeating: "  ", count: depth)
                ]))
                append(words, to: line, folder: folder)
            case .paragraph(let words):
                append(words, to: line, folder: folder)
            case .code(let code):
                line.append(NSAttributedString(string: code, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
                    .foregroundColor: NSColor.labelColor, .backgroundColor: NSColor.quaternaryLabelColor, markup: "```\n"
                ]))
            case .rule:
                line.append(plain("---"))
            }
            guard line.length > 0 else { continue }
            if output.length > 0 {
                output.append(plain("\n"))
                if !item || !previousItem {
                    output.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 6)]))
                }
            }
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            output.append(line)
            previousItem = item
        }
        return output.length == 0 ? plain(text) : output
    }

    private static func append(_ text: String, to result: NSMutableAttributedString, folder: URL?, heading: Int? = nil) {
        let inline = ReplyMarkdown.inline(text, folder: folder)
        for run in inline.runs {
            let intent = run.inlinePresentationIntent ?? []
            let code = intent.contains(.code)
            let bold = intent.contains(.stronglyEmphasized)
            let italic = intent.contains(.emphasized)
            let size: CGFloat = heading == 1 ? 18 : heading == 2 ? 16 : 14
            let weight: NSFont.Weight = bold || heading != nil ? .semibold : .regular
            let font = code ? NSFont.monospacedSystemFont(ofSize: 12.5, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font,
                .foregroundColor: NSColor.labelColor
            ]
            let marks = code ? "`" : (bold ? "**" : "") + (italic ? "*" : "")
            if !marks.isEmpty { attributes[markup] = marks }
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(inline[run.range].characters), attributes: attributes))
        }
    }

    /// Keep Markdown delimiters balanced even when the selection starts inside emphasized text.
    static func markdownText(_ selection: NSAttributedString) -> String {
        var result = ""
        let string = selection.string as NSString
        selection.enumerateAttributes(in: NSRange(location: 0, length: selection.length)) { attributes, range, _ in
            var words = string.substring(with: range)
            if let indent = attributes[bullet] as? String {
                words = indent + words.replacingOccurrences(of: "•", with: "-").replacingOccurrences(of: "\t", with: " ")
            }
            if let marks = attributes[markup] as? String {
                words = marks + words + String(marks.reversed())
            }
            if let link = attributes[.link] as? URL, link.scheme != ReplyMarkdown.fileScheme, link.absoluteString != words {
                words = "[\(words)](\(link.absoluteString))"
            }
            result += (attributes[prefix] as? String ?? "") + words
        }
        return result
    }

    /// Finder links can carry an absolute path. Only their visible words belong on the clipboard.
    static func copy(_ selection: NSAttributedString, source: String? = nil, asMarkdown: Bool = false,
                     to board: NSPasteboard = .general) {
        guard selection.length > 0 else { return }
        let rich = NSMutableAttributedString(attributedString: selection)
        let all = NSRange(location: 0, length: rich.length)
        selection.enumerateAttribute(.link, in: all) { value, range, _ in
            if (value as? URL)?.scheme == ReplyMarkdown.fileScheme { rich.removeAttribute(.link, range: range) }
        }
        let md = source ?? markdownText(rich)
        let item = NSPasteboardItem()
        item.setString(asMarkdown ? md : (source ?? rich.string), forType: .string)
        item.setString(md, forType: markdown)
        if !asMarkdown, let data = rich.rtf(from: all, documentAttributes: [:]) { item.setData(data, forType: .rtf) }
        board.clearContents()
        board.writeObjects([item])
    }
}
