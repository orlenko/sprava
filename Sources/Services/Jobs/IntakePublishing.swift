import Capture
import Foundation
import SpravaKit

/// How an importer leaves files in a binder's `intake/`: on the same serial queue as intake drops and binder removal,
/// after checking again that the binder is the one the import was for, and never over a file that says something else.
enum IntakePublishing {
    struct Refused: Error {}

    static func publish(_ files: [(String, Data)], folder: URL, writer: DispatchQueue,
                        ready: @escaping @Sendable () -> Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async {
                do {
                    guard ready(), let root = try StateDirectory.open(folder),
                          let intake = try root.directory("intake", create: true) else { throw Refused() }
                    if let free = IntakeDrop.freeSpace(folder), free < IntakeDrop.reserve + Int64(files.reduce(0) { $0 + $1.1.count }) {
                        throw Refused()
                    }
                    for (name, data) in files { try intake.createImmutable(data, to: name) }
                    continuation.resume()
                } catch { continuation.resume(throwing: Refused()) }
            }
        }
    }
}
