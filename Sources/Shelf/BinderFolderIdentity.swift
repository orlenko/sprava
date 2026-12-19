import Darwin
import Foundation

/// st_dev identifies a mount and may change at the next boot. The volume UUID survives a remount.
/// The other fields retain the on-disk names from the original built-in folder registrations.
package struct BinderFolderIdentity: Codable, Sendable {
    package let path: String
    let device: Int32
    let inode: UInt64
    let born: Int64
    let nanos: Int64
    package let volume: String?

    package init(_ folder: URL) throws {
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadUnknown)
        }
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        path = resolved.path
        device = info.st_dev
        inode = info.st_ino
        born = Int64(info.st_birthtimespec.tv_sec)
        nanos = Int64(info.st_birthtimespec.tv_nsec)
        volume = try? resolved.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    package func matches(_ other: Self) -> Bool {
        guard inode == other.inode, born == other.born, nanos == other.nanos else { return false }
        if let volume { return volume == other.volume }
        // Old registrations lack a UUID. Only bridge a mount change at the original physical path,
        // with a usable birth timestamp and a volume we can identify on the next write.
        return device == other.device || (path == other.path && born > 0 && other.volume != nil)
    }
}
