import Foundation
import ImageIO

/// A Files picker gives scoped access when the camera mounts as a drive.
@MainActor
final class FolderSource: CameraSource {
    private let directory: URL
    private let reprocess: Set<String>
    private let onActivity: @MainActor @Sendable (SourceActivity) -> Void
    private var accessing = false
    private var originals: [String: URL] = [:]

    init(directory: URL, reprocess: Set<String> = [],
         onActivity: @escaping @MainActor @Sendable (SourceActivity) -> Void = { _ in }) {
        self.directory = directory
        self.reprocess = Set(reprocess.map(RAWFingerprint.sourceID))
        self.onActivity = onActivity
    }

    func connect(skippingMetadataFor known: Set<String>) async throws -> CameraCatalog {
        try Task.checkCancellation()
        onActivity(.scanning(files: 0, filename: nil))
        accessing = directory.startAccessingSecurityScopedResource()
        let entries = try await Self.enumerate(directory, known: known, reprocess: reprocess, onActivity: onActivity)
        try Task.checkCancellation()
        onActivity(.scanning(files: entries.count, filename: nil))
        originals = Dictionary(entries.map { ($0.0.id, $0.1) }, uniquingKeysWith: { first, _ in first })
        return CameraCatalog(name: directory.lastPathComponent, files: entries.map(\.0))
    }

    func rawDigest(_ file: CameraFile) async throws -> String {
        guard let source = originals[file.id] else { throw CocoaError(.fileNoSuchFile) }
        return try await Self.digestOfFile(source, file: file)
    }

    private nonisolated static func digestOfFile(_ source: URL, file: CameraFile) async throws -> String {
        var coordinationError: NSError?
        var result: Result<String, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, error: &coordinationError) { url in
            result = Result { try RAWFingerprint.read(url, file: file).sha256 }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    func download(_ file: CameraFile, to directory: URL) async throws -> URL {
        guard let source = originals[file.id] else { throw CocoaError(.fileNoSuchFile) }
        let copy = directory.appendingPathComponent(source.lastPathComponent)
        try await Self.copy(source, to: copy)
        return copy
    }

    func disconnect() {
        if accessing { directory.stopAccessingSecurityScopedResource() }
        accessing = false
        originals = [:]
    }

    private nonisolated static func copy(_ source: URL, to destination: URL) async throws {
        try Task.checkCancellation()
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, error: &coordinationError) { url in
            do { try FileManager.default.copyItem(at: url, to: destination) }
            catch { copyError = error }
        }
        if let error = copyError ?? coordinationError { throw error }
    }

    private nonisolated static func enumerate(
        _ root: URL, known: Set<String>, reprocess: Set<String>, onActivity: @MainActor @Sendable (SourceActivity) -> Void
    ) async throws -> [(CameraFile, URL)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var failure: Error?
        guard let items = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in failure = error; return false }
        ) else { throw CocoaError(.fileReadNoPermission) }
        var result = [(CameraFile, URL)]()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        var nextUpdate = ContinuousClock.now
        while let url = items.nextObject() as? URL {
            try Task.checkCancellation()
            guard CameraFile.supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let info = try url.resourceValues(forKeys: keys)
            guard info.isRegularFile == true, info.isSymbolicLink != true else { continue }
            let size = Int64(info.fileSize ?? 0)
            let filename = url.lastPathComponent
            // Notify before reading EXIF, including on the first file of a slow card.
            if ContinuousClock.now >= nextUpdate {
                await onActivity(.scanning(files: result.count + 1, filename: filename))
                try Task.checkCancellation()
                nextUpdate = .now + .milliseconds(200)
            }
            let folder = url.deletingLastPathComponent().path
            let stamp = info.contentModificationDate
            let parts = url.pathComponents
            let defaultStart = root.pathComponents.count - 1
            let dcim = parts.lastIndex { $0.caseInsensitiveCompare("DCIM") == .orderedSame }
            let start = dcim ?? defaultStart
            // Preserve any previously recorded identity from a different selected
            // ancestor (DCIM, 100MSDCF, or card root). New selections use DCIM.
            let offsets = dcim.map { Array(min(defaultStart, max(0, $0 - 1))..<(parts.count - 1)) } ?? [defaultStart]
            let candidates = offsets.map { offset in
                "folder|\(parts.dropFirst(offset).joined(separator: "/"))|\(size)|\(stamp?.timeIntervalSince1970 ?? 0)"
            }
            let relative = parts.dropFirst(start).joined(separator: "/")
            let id = candidates.first(where: reprocess.contains) ?? candidates.first(where: known.contains) ??
                "folder|\(relative)|\(size)|\(stamp?.timeIntervalSince1970 ?? 0)"
            // A copy time shared by an entire folder would falsely collapse it into one burst.
            let capture = autoreleasepool { () -> Date? in
                // Keep known filenames for pairing, without reopening each RAW over USB.
                guard !known.contains(id) || reprocess.contains(id) else { return nil }
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
                      let date = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
                return format.date(from: date)
            }
            result.append((CameraFile(id: id, name: filename, folder: folder, byteCount: size, capturedAt: capture), url))
        }
        if let failure { throw failure }
        return result
    }
}
