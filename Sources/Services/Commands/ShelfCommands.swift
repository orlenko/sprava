import BinderFormat
import BinderStore
import Foundation
import Shelf
import SpravaKit

/// The Shelf's commands: the app picks a folder or takes one off the Shelf, and the runtime writes `shelf.json`
/// (architecture 2.3). Sprava's own state only, never a binder.
extension Commands {
    static let shelfCommands: [String: Handler] = [
        "shelf_add": { c, _, r, _, _ in try c.shelfAdd(r) },
        "shelf_remove": { c, _, r, _, _ in try c.shelfRemove(r) },
        "shelf_rename": { c, _, r, _, _ in try c.shelfRename(r) },
        "general_binder": { c, _, r, now, today in try c.builtInBinder(.general, r, now: now, today: today) },
        "improvements_binder": { c, _, r, now, today in try c.builtInBinder(.improvements, r, now: now, today: today) },
        "export_suggestions": { c, _, r, _, today in try c.exportSuggestions(r, today: today) },
        "close_built_suggestions": { c, _, _, now, _ in try c.closeBuiltSuggestions(now: now) },
    ]

    func shelfAdd(_ r: JSONObject) throws -> JSONObject {
        let f = try folder(r)
        let teka = Teka.read(f)
        guard teka.state != .notATeka else { throw Failure(message: "\(f.lastPathComponent) has no catalog.json, so it is not a binder") }
        try ShelfStore(supportDirectory: support).add(f)
        return JSONObject([(key: "name", value: .string(teka.name)), (key: "state", value: .string(teka.state.label))])
    }

    func shelfRename(_ r: JSONObject) throws -> JSONObject {
        let f = try folder(r)
        guard let name = r["display_name"]?.stringValue else { throw Failure(message: "Enter a binder name.") }
        do {
            try ShelfStore(supportDirectory: support).setDisplayName(name, for: f)
        } catch ShelfStore.LabelError.offShelf {
            throw Failure(message: "This binder is no longer on the Shelf.")
        }
        return JSONObject()
    }

    func shelfRemove(_ r: JSONObject) throws -> JSONObject {
        try ShelfStore(supportDirectory: support).remove(try folder(r))
        return JSONObject()
    }
}
