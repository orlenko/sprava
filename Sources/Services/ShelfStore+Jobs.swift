import Foundation
import Shelf

extension ShelfStore {
    /// The Shelf as a job reads it: a shelf.json, or a registry the Shelf shows, that exists but cannot be read
    /// throws, so a job fails instead of reporting an empty Shelf as all done (the app's display path keeps `rows`).
    public func rowsForJobs() throws -> [ShelfRow] {
        let (picked, registry) = try JobActivity.during(.shelfSettings) {
            (try readFolders(), try registryForShelf())
        }
        return JobActivity.during(.shelfRead) { Shelf.rows(registry: registry, picked: picked) }
    }
}
