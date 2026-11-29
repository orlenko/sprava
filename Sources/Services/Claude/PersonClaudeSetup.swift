import Brains
import Foundation

/// What the person keeps for their own Claude Code sessions (plan section 8 row 10, decisions.md D57), read from
/// `~/.claude` when a binder's turn starts: the folders of skills, agents and commands, which the launch links into
/// the session, and their standing instructions, which join the session's own. Nothing else of that folder is read:
/// not the sign-in, the settings, the saved sessions or the history.
enum PersonClaudeSetup {
    /// More than any instructions file a person writes; a larger one is left out whole rather than cut mid-sentence.
    static let maximumInstructionBytes = 256 * 1024

    static func folder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".claude", isDirectory: true)
    }

    /// The folders an open session loads; nil when the person keeps none.
    static func launch(in claude: URL = folder()) -> ClaudeReadLaunch.Setup? { ClaudeReadLaunch.Setup.found(in: claude) }

    /// The text of `CLAUDE.md`; nil when there is none, or it is empty, too long or not text. A line that takes in
    /// another file (`@path`) stays as written: the session can read that file itself.
    static func instructions(in claude: URL = folder()) -> String? {
        let file = claude.appendingPathComponent("CLAUDE.md")
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])).flatMap({ $0.isRegularFile == true ? $0.fileSize : nil }),
              size > 0, size <= maximumInstructionBytes, let data = try? Data(contentsOf: file), data.count <= maximumInstructionBytes,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
