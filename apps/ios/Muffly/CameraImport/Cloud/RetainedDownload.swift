#if DEBUG
import CryptoKit
import Darwin
import Foundation

/// One explicitly requested occurrence. No remote path is used to name a file.
/// The single and multipart limits are the same ones used to upload originals.
struct RetainedDownload: Equatable, Sendable {
    let owner: UUID
    let path: String
    let bytes: Int
    let hashes: [String]

    init(_ frame: RetainedSnapshot.Frame, owner: UUID) throws {
        let id = frame.identity
        guard frame.source == .stored, let child = id.edit,
              CameraFile.rawExtensions.contains(frame.format),
              (1...Int64(RawParts.maximum)).contains(id.bytes)
        else { throw CameraSelection.Failure.recover }
        self.owner = owner
        bytes = Int(id.bytes)
        path = "\(owner.uuidString.lowercased())/\(child.uuidString.lowercased())/raw/0.\(frame.format)"
        hashes = frame.parts ?? [id.sha256]
        let multi = bytes > RawParts.singleLimit
        guard frame.raw == path, multi == (frame.parts != nil),
              hashes.count == (multi ? (bytes + RawParts.chunk - 1) / RawParts.chunk : 1),
              hashes.allSatisfy({ $0.wholeMatch(of: #/[a-f0-9]{64}/#) != nil })
        else { throw CameraSelection.Failure.stale }
    }

    func length(_ index: Int) -> Int {
        hashes.count == 1 ? bytes : min(RawParts.chunk, bytes - index * RawParts.chunk)
    }

    func object(_ index: Int) -> String {
        hashes.count == 1 ? path : path + ".part\(index)"
    }

    private func matches(_ data: Data, _ index: Int) -> Bool {
        data.count == length(index) &&
            SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hashes[index]
    }

    // Resume only at a verified object boundary. A torn write or damaged
    // prefix stays untouched. Never truncate or overwrite a candidate.
    private func resume(_ url: URL) throws -> (FileHandle, Int)? {
        let fd = Darwin.open(url.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              (0...Int64(bytes)).contains(info.st_size) else { return nil }
        var remaining = Int(info.st_size), index = 0
        while remaining > 0 {
            try Task.checkCancellation()
            guard hashes.indices.contains(index) else { return nil }
            guard remaining >= length(index) else { return nil }
            try RetainedReply.allowTransfer(length(index))
            guard let part = try handle.read(upToCount: length(index)),
                  matches(part, index) else { return nil }
            remaining -= length(index)
            index += 1
        }
        return (handle, index)
    }

    func stage(in folder: URL, free: Int64?,
               fetch: @MainActor @Sendable (Int) async throws -> Data) async throws -> URL {
        let files = FileManager.default
        guard RAWVerification.safeDirectory(folder.deletingLastPathComponent()) else {
            throw CameraSelection.Failure.recover
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        guard RAWVerification.safeDirectory(folder) else { throw CameraSelection.Failure.recover }
        var best: (url: URL, handle: FileHandle, index: Int)?
        for name in try files.contentsOfDirectory(atPath: folder.path) where UUID(uuidString: name) != nil {
            let url = folder.appendingPathComponent(name)
            if let (file, index) = try resume(url), index > (best?.index ?? -1) {
                best = (url, file, index)
            }
        }
        let start = best?.index ?? 0
        let needed = hashes.indices.dropFirst(start).reduce(Int64(0)) { $0 + Int64(length($1)) }
        guard needed == 0 || needed <= (free ?? 0) else { throw ImportFailure.storage(needed, free ?? 0) }
        let url = best?.url ?? folder.appendingPathComponent(UUID().uuidString)
        let file: FileHandle
        if let handle = best?.handle {
            file = handle
        } else {
            try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            file = try FileHandle(forWritingTo: url)
        }
        defer { try? file.close() }
        for index in start..<hashes.count {
            let part = try await fetch(index)
            try Task.checkCancellation()
            guard matches(part, index) else { throw CameraSelection.Failure.recover }
            try Task.checkCancellation()
            try file.write(contentsOf: part)
            try file.synchronize()
        }
        // ImportHistory also verifies the full original against its registered
        // digest and length before it can publish this append-only repair.
        return url
    }
}
#endif
