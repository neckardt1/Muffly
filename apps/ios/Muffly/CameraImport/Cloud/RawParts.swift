import CryptoKit
import Foundation

/// Rebuild from the existing staged original on relaunch. Only missing parts
/// need a temporary file for the background URLSession.
struct RawParts: Sendable {
    static let singleLimit = 50 * 1024 * 1024
    static let chunk = 32 * 1024 * 1024
    static let maximum = 4 * chunk
    // One file per attempt. A prior process may still own a background
    // transfer for the same index while the new process checks the server.
    static let scratch = FileManager.default.temporaryDirectory.appending(path: "MufflyRawParts", directoryHint: .isDirectory)

    static func temporaryFile() throws -> URL {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch.appending(path: UUID().uuidString)
    }

    static func discardUnused(_ files: [String], active: Set<String>, in directory: URL = scratch) {
        for name in files where !active.contains(name) { discard(name, in: directory) }
    }

    static func discard(_ name: String?, in directory: URL = scratch) {
        guard let name, UUID(uuidString: name)?.uuidString == name else { return }
        try? FileManager.default.removeItem(at: directory.appending(path: name))
    }

    let size: Int
    let digest: String
    let hashes: [String]

    private static func hex(_ hash: SHA256.Digest) -> String {
        hash.map { String(format: "%02x", $0) }.joined()
    }

    static func inspect(_ url: URL, size: Int) async throws -> Self {
        guard size > singleLimit, size <= maximum else { throw PhotoServiceError.invalidRAW }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var full = SHA256()
        var hashes = [String]()
        for offset in stride(from: 0, to: size, by: chunk) {
            try Task.checkCancellation()
            let count = min(chunk, size - offset)
            guard let part = try file.read(upToCount: count), part.count == count else {
                throw PhotoServiceError.invalidRAW
            }
            hashes.append(hex(SHA256.hash(data: part)))
            full.update(data: part)
        }
        guard try file.seekToEnd() == UInt64(size) else { throw PhotoServiceError.invalidRAW }
        return Self(size: size, digest: hex(full.finalize()), hashes: hashes)
    }

    func stage(_ index: Int, from url: URL, to temporary: URL) async throws {
        try Task.checkCancellation()
        guard hashes.indices.contains(index) else { throw PhotoServiceError.invalidResponse }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let offset = index * Self.chunk
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: min(Self.chunk, size - offset)),
              Self.hex(SHA256.hash(data: data)) == hashes[index] else { throw PhotoServiceError.invalidRAW }
        // Each file is unique and unpublished until the write returns.
        // Avoid a second untracked temporary file on process termination.
        try data.write(to: temporary, options: .completeFileProtectionUntilFirstUserAuthentication)
    }
}
