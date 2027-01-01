import Darwin
import Foundation

/// The same bytes may be held by more than one batch. Reconnect repairs
/// occurrences, never history keys, review choices or Photos receipts.
struct RetainedRAW: Sendable {
    let owner: UUID
    let parent: UUID
    let slot: Int
    let file: CameraFile
    let sha256: String

    func location(in directory: URL) -> URL {
        directory.appendingPathComponent("\(parent.uuidString.lowercased())-\(slot).\(file.fileExtension)")
    }
}

/// Hash at most once per unchanged local file in this ImportHistory. Inode
/// catches replacement, ctime catches an in-place rewrite with restored mtime.
/// Neither camera metadata nor a persisted cache grants a match on restart.
struct RAWVerification {
    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let bytes: Int64
        let seconds, nanos: Int

        init?(_ url: URL) {
            var data = stat()
            guard lstat(url.path, &data) == 0, data.st_mode & S_IFMT == S_IFREG else { return nil }
            device = data.st_dev
            inode = data.st_ino
            bytes = data.st_size
            seconds = data.st_ctimespec.tv_sec
            nanos = data.st_ctimespec.tv_nsec
        }
    }

    private var checked = [URL: (Stamp, String)]()

    mutating func matches(_ url: URL, _ file: CameraFile, _ digest: String) -> Bool {
        guard let stamp = Stamp(url), stamp.bytes > 0,
              file.byteCount <= 0 || file.byteCount == stamp.bytes else { return false }
        if let (known, hash) = checked[url], stamp == known { return hash == digest }
        guard let read = try? RAWFingerprint.read(url, file: file), stamp == Stamp(url) else { return false }
        checked[url] = (stamp, read.sha256)
        return read.sha256 == digest
    }

    // Only used on a damaged/missing slot. Each repair is append-only.
    // A crash before the atomic move leaves no published candidate. A crash
    // after it needs no second pointer or journal update to find the bytes.
    mutating func verified(_ original: URL, _ file: CameraFile, _ digest: String) -> URL? {
        if matches(original, file, digest) { return original }
        let copies = original.appendingPathExtension("repairs")
        guard Self.safeDirectory(copies),
              let names = try? FileManager.default.contentsOfDirectory(atPath: copies.path) else { return nil }
        for name in names.sorted() {
            let url = copies.appendingPathComponent(name)
            guard url.pathExtension == file.fileExtension,
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { continue }
            if matches(url, file, digest) { return url }
        }
        return nil
    }

    static func safeDirectory(_ url: URL) -> Bool {
        var data = stat()
        return lstat(url.path, &data) == 0 && data.st_mode & S_IFMT == S_IFDIR
    }
}
