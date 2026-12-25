import Foundation
import Observation

@MainActor @Observable
final class BookShelf {
    let api: AccountAPI
    private let root: URL
    private(set) var books: [Book] = []
    private(set) var logs: [String: ListeningLog] = [:]
    var message: String?
    private var syncing = Set<String>()
    private var refreshing = false

    init(api: AccountAPI) {
        self.api = api
        root = URL.applicationSupportDirectory.appending(path: "Listening/" + api.id)
        books = (try? JSONDecoder().decode([Book].self, from: Data(contentsOf: root.appending(path: "library.json")))) ?? []
        for book in books where book.valid {
            logs[book.slug] = try? JSONDecoder().decode(ListeningLog.self, from: Data(contentsOf: logFile(book)))
        }
    }

    private func logFile(_ book: Book) -> URL { root.appending(path: book.slug + ".json") }
    private func folder(_ book: Book) -> URL { root.appending(path: book.slug) }
    func file(_ book: Book, _ index: Int) -> URL {
        folder(book).appending(path: String(index) + (book.mime == "audio/mp4" && book.edition == nil ? ".m4a" : ".mp3"))
    }
    func cached(_ book: Book, _ index: Int) -> Bool { FileManager.default.fileExists(atPath: file(book, index).path) }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try? await api.rpc("claim_site_invitations")
            let library = try await api.rpc("audiobook_library", ["p_user": api.id])
            var next = try JSONDecoder().decode([Book].self, from: library).filter(\.valid)
            for old in books where !next.contains(where: { $0.slug == old.slug }) {
                try? FileManager.default.removeItem(at: folder(old))
                try? FileManager.default.removeItem(at: logFile(old))
                logs[old.slug] = nil
            }
            books.removeAll { old in !next.contains { $0.slug == old.slug } }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(books).write(to: root.appending(path: "library.json"), options: .atomic)
            let metadata = try await api.rpc("audiobook_editions", ["p_user": api.id])
            let editions = try JSONDecoder().decode([String: Book.Edition].self, from: metadata)
            for i in next.indices { next[i].edition = editions[next[i].slug] }
            books = next
            try JSONEncoder().encode(books).write(to: root.appending(path: "library.json"), options: .atomic)
            message = nil
            for book in next where logs[book.slug]?.pending.isEmpty == false { await sync(book) }
        } catch { message = "Couldn’t refresh. Saved audio is still available." }
    }

    func download(_ book: Book, _ index: Int) async throws -> URL {
        let output = file(book, index)
        if cached(book, index) { return output }
        let paths = try book.paths(index)
        let fm = FileManager.default
        var directory = folder(book)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        // Uploaded files are split into 5 MiB objects. Never hold the full book in RAM.
        let temporary = directory.appending(path: UUID().uuidString)
        try Data().write(to: temporary)
        defer { try? fm.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        for path in paths {
            let bytes = try await api.request("storage/v1/object/authenticated/audiobooks/" + path)
            guard !bytes.isEmpty else { throw URLError(.zeroByteResource) }
            try handle.write(contentsOf: bytes)
        }
        if !cached(book, index) { try fm.moveItem(at: temporary, to: output) }
        return output
    }

    func removeDownloads(_ book: Book) {
        do { try FileManager.default.removeItem(at: folder(book)) }
        catch { message = "Couldn’t remove saved audio." }
    }

    func record(_ book: Book, seconds: Double, played: Bool) {
        logs[book.slug, default: ListeningLog()].record(api.owner, seconds: seconds, played: played)
        persist(book)
        Task { await sync(book) }
    }

    private func persist(_ book: Book) {
        do { try JSONEncoder().encode(logs[book.slug]).write(to: logFile(book), options: .atomic) }
        catch { message = "Couldn’t save your position on this iPhone." }
    }

    func sync(_ book: Book) async {
        guard syncing.insert(book.slug).inserted else { return }
        defer { syncing.remove(book.slug) }
        let batch = logs[book.slug]?.pending ?? []
        let entries: [[String: Any]] = batch.map { ["at_ms": $0.at_ms, "seconds": $0.seconds] }
        do {
            let history = try await api.rpc("audiobook_sync", ["p_user": api.id, "p_slug": book.slug, "p_entries": entries])
            let times = batch.filter { $0.played == true }.map(\.at_ms)
            if !times.isEmpty {
                try await api.rpc("audiobook_heard", ["p_user": api.id, "p_slug": book.slug, "p_times": times])
            }
            guard books.contains(where: { $0.slug == book.slug }) else { return }
            let saved = try JSONDecoder().decode([ListeningLog.Moment].self, from: history)
            logs[book.slug, default: ListeningLog()].acknowledge(batch, with: saved)
            persist(book)
        } catch { message = "Listening log offline. Changes will retry." }
    }
}
