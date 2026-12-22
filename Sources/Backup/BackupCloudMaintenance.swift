import Darwin
import Foundation
import SpravaKit

extension Backup {
    private static func children(_ directory: URL) -> [URL] {
        guard SafeFile.isTrustedFolder(directory) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [],
                                                             options: .skipsHiddenFiles)) ?? []
    }

    /// A partially used pack can contain years of archived documents. Check flags only, stopping
    /// at the first placeholder. Restic still verifies the repository and decides what is unused.
    static func hasCloudOnlyPack(in repository: URL,
                                 isCloudOnly: (URL, UInt32) -> Bool = { _, flags in flags & UInt32(SF_DATALESS) != 0 }) -> Bool {
        guard SafeFile.isTrustedFolder(repository) else { return false }
        for shard in children(repository.appendingPathComponent("data")) {
            let prefix = shard.lastPathComponent
            guard prefix.wholeMatch(of: /[0-9a-f]{2}/) != nil else { continue }
            for file in children(shard) {
                let name = file.lastPathComponent
                var info = stat()
                guard name.hasPrefix(prefix), name.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                      lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid()
                else { continue }
                if isCloudOnly(file, info.st_flags) { return true }
            }
        }
        return false
    }

    /// Restic checks the real repository with a fresh cache. Its normal cache gives us a hint about
    /// which packs hold directory trees. Use names only, never cache bytes in place of a repository read.
    /// A missing or incomplete cache just leaves more work to restic.
    static func prepareMaintenance(in repository: URL, cache: URL,
                                   isCloudOnly: (URL, UInt32) -> Bool = { file, flags in
                                       flags & UInt32(SF_DATALESS) != 0 && FileManager.default.isUbiquitousItem(at: file)
                                   },
                                   download: (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }) throws -> Bool {
        var requests = 0
        var remaining = 32 * 1024 * 1024
        func request(_ file: URL) throws {
            var info = stat()
            guard file.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                  lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_size > 0, info.st_size <= 32 * 1024 * 1024, isCloudOnly(file, info.st_flags)
            else { return }
            guard info.st_size <= remaining else { remaining = 0; return }
            try download(file)
            requests += 1
            remaining -= Int(info.st_size)
        }
        // Bound each batch. Files already delivered will be skipped on the next pass.
        for name in ["index", "snapshots"] {
            for file in children(repository.appendingPathComponent(name)) {
                try request(file)
                if requests >= 256 || remaining == 0 { return true }
            }
        }
        let data = repository.appendingPathComponent("data")
        guard SafeFile.isTrustedFolder(data) else { return requests > 0 }
        for repo in children(cache) where repo.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil && SafeFile.isTrustedFolder(repo) {
            for shard in children(repo.appendingPathComponent("data")) {
                let prefix = shard.lastPathComponent
                guard prefix.wholeMatch(of: /[0-9a-f]{2}/) != nil else { continue }
                let target = data.appendingPathComponent(prefix)
                guard SafeFile.isTrustedFolder(target) else { continue }
                for file in children(shard) where file.lastPathComponent.hasPrefix(prefix) {
                    try request(target.appendingPathComponent(file.lastPathComponent))
                    if requests >= 256 || remaining == 0 { return true }
                }
            }
        }
        return requests > 0
    }
}
