import CryptoKit
import Foundation

/// The source key locates the camera file. Only the whole RAW identifies its
/// contents. No digest, path or filename is sent as part of a batch.
struct RAWFingerprint: Codable, Sendable {
    let id: String
    let sha256: String

    // A camera can reuse a path, timestamp and byte count. Preserve both
    // generations in the archive and bind an explicit rerun to the right one.
    static func sourceID(_ id: String) -> String {
        guard id.hasPrefix("sha256:"), let divider = id.firstIndex(of: "|") else { return id }
        return String(id[id.index(after: divider)...])
    }

    static func read(_ url: URL, file: CameraFile) throws -> (bytes: Int64, sha256: String) {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw USBError.incomplete(file.name) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var bytes: Int64 = 0
        while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
            bytes += Int64(block.count)
        }
        guard bytes > 0, file.byteCount <= 0 || file.byteCount == bytes else { throw USBError.incomplete(file.name) }
        return (bytes, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

struct RAWIndex: Sendable {
    var sizes = Set<Int64>()
    var byID = [String: String]()
    var sources = Set<String>()
    var waiting = Set<String>()
    var resume = [String: Set<String>]()
    var digests = Set<String>()
    var retained = [String: [RetainedRAW]]()
}

extension CameraSource {
    /// Image Capture has no persistent content digest. Only possible matches
    /// need a comparison pass. Never promote a probe to an imported original.
    func rawDigest(_ file: CameraFile) async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = try await download(file, to: dir)
        guard copy.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path
        else { throw USBError.incomplete(file.name) }
        return try await Self.digest(copy, file: file)
    }

    private nonisolated static func digest(_ url: URL, file: CameraFile) async throws -> String {
        try RAWFingerprint.read(url, file: file).sha256
    }
}
