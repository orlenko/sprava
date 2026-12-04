import Foundation

/// The remote door's pages (docs/remote.md sections 2 and 4): static files shipped inside the app, in this target's
/// resources. They carry no binder's content; everything a page shows it asks for, as a device that is let in.
public enum RemotePages {
    static let files: [(name: String, type: String)] = [
        ("index.html", "text/html; charset=utf-8"), ("app.css", "text/css; charset=utf-8"), ("app.js", "text/javascript; charset=utf-8"),
    ]

    /// The pages by path, as `RemoteDoor` serves them. A file that is missing is left out, and asked for, is not found.
    public static func load() -> [String: RemoteDoor.Page] {
        guard let folder = Bundle.module.url(forResource: "Pages", withExtension: nil) else { return [:] }
        var pages: [String: RemoteDoor.Page] = [:]
        for file in files {
            guard let body = try? Data(contentsOf: folder.appendingPathComponent(file.name)) else { continue }
            pages["/" + file.name] = RemoteDoor.Page(type: file.type, body: body)
        }
        return pages
    }
}
