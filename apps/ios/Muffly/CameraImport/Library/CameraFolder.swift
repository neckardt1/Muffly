import Foundation
import Observation

/// One user-selected camera folder. Access to ordinary imports is never persisted.
@MainActor @Observable
final class CameraFolder {
    enum Availability: Equatable, Sendable {
        case unchecked, available, missing, denied, unavailable(String)

        static func failure(_ error: Error) -> Self {
            let detail = error as NSError
            switch (detail.domain, detail.code) {
            case (NSCocoaErrorDomain, NSFileNoSuchFileError),
                 (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
                 (NSPOSIXErrorDomain, Int(ENOENT)),
                 (NSPOSIXErrorDomain, Int(ENODEV)):
                return .missing
            case (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                 (NSPOSIXErrorDomain, Int(EACCES)),
                 (NSPOSIXErrorDomain, Int(EPERM)):
                return .denied
            default:
                return .unavailable(detail.localizedDescription)
            }
        }
    }

    private struct Bookmark: Codable, Sendable {
        let name: String
        let data: Data
    }

    private let key: String
    private let defaults: UserDefaults
    private var saved: Bookmark?
    private var consumed = false
    private var generation = 0
    private(set) var saveFailed = false
    private(set) var availability: Availability = .unchecked
    private(set) var checkingSince: Date?
    private(set) var failureDetail: String?
    private(set) var lastChecked: Date?
    private(set) var checkCount = 0
    var name: String? { saved?.name }

    init(defaults: UserDefaults = .standard, owner: UUID? = nil) {
        key = "cameraImport.folderBookmark." + (owner?.uuidString.lowercased() ?? "local")
        self.defaults = defaults
        if let data = defaults.data(forKey: key) {
            saved = try? PropertyListDecoder().decode(Bookmark.self, from: data)
        }
    }

    func remember(_ url: URL) async {
        guard url.pathComponents.contains(where: { $0.caseInsensitiveCompare("DCIM") == .orderedSame }) else { return }
        // A cancelled selection should leave the previous card and its import state intact.
        generation += 1
        checkingSince = nil
        let version = generation
        let bookmark = await Self.makeBookmark(url)
        guard generation == version, !Task.isCancelled else { return }
        // A different selection supersedes the old card, even if the new grant is temporary.
        rearm()
        store(bookmark)
        saveFailed = saved == nil
        consumed = true
    }

    func forget() {
        rearm()
        store(nil)
        saveFailed = false
    }

    func rearm() {
        generation += 1
        consumed = false
        checkingSince = nil
        lastChecked = nil
        checkCount = 0
        availability = .unchecked
        failureDetail = nil
    }

    // An explicit rerun already owns this connection. The next disconnect
    // re-arms normal discovery without replacing the saved bookmark.
    func useForRerun() {
        consumed = true
    }

    /// Probe the folder itself, never its contents. A missing drive is normal between shoots.
    func nextConnection() async -> URL? {
        guard let saved, checkingSince == nil, !Task.isCancelled else { return nil }
        let version = generation
        checkingSince = Date()
        defer {
            if generation == version { checkingSince = nil }
        }
        do {
            let result = try await Self.resolve(saved)
            guard generation == version, !Task.isCancelled else { return nil }
            failureDetail = nil
            recordCheck(.available)
            if let refreshed = result.refreshed { store(refreshed) }
            guard !consumed else { return nil }
            consumed = true
            return result.url
        } catch {
            guard generation == version, !Task.isCancelled else { return nil }
            let detail = error as NSError
            failureDetail = detail.localizedDescription + " (" + detail.domain + " " + String(detail.code) + ")"
            recordCheck(.failure(error))
            consumed = false
            return nil
        }
    }

    private func recordCheck(_ result: Availability) {
        availability = result
        lastChecked = Date()
        checkCount += 1
    }

    private func store(_ bookmark: Bookmark?) {
        guard let bookmark, let data = try? PropertyListEncoder().encode(bookmark) else {
            defaults.removeObject(forKey: key)
            saved = nil
            return
        }
        defaults.set(data, forKey: key)
        saved = bookmark
    }

    // Resolving a removable volume may block. Keep filesystem work off the main actor.
    private nonisolated static func makeBookmark(_ url: URL) async -> Bookmark? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return bookmark(for: url)
    }

    private nonisolated static func bookmark(for url: URL) -> Bookmark? {
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil,
                                               relativeTo: nil) else { return nil }
        return Bookmark(name: url.lastPathComponent, data: data)
    }

    private nonisolated static func resolve(_ saved: Bookmark) async throws -> (url: URL, refreshed: Bookmark?) {
        var stale = false
        let url = try URL(resolvingBookmarkData: saved.data,
                          options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
        guard info.isDirectory == true else { throw CocoaError(.fileReadUnknown) }
        guard info.isReadable != false else { throw CocoaError(.fileReadNoPermission) }
        return (url, stale ? bookmark(for: url) : nil)
    }
}
