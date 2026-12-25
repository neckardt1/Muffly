import Foundation
import Observation
import Network

private final class AudioNetwork {
    let monitor = NWPathMonitor()
    deinit { monitor.cancel() }
}

@MainActor @Observable
final class BookShelf {
    let api: AccountAPI
    private let root: URL
    private(set) var books: [Book] = []
    private(set) var logs: [String: ListeningLog] = [:]
    var message: String?
    private let network = AudioNetwork()
    private(set) var wifi = false
    private(set) var cellular: Bool
    var canSave: Bool { automatic && (wifi || cellular) }
    var priority: (slug: String, index: Int)?

    func allowCellular(_ enabled: Bool) {
        cellular = enabled
        UserDefaults.standard.set(enabled, forKey: "Listening.cellular." + api.id)
        if enabled { Task { await saveReadyAudio() } }
    }

    private var syncing = Set<String>()
    private var refreshing = false
    private var transfers: [URL: Task<URL, Error>] = [:]
    private(set) var offlineStatus = ""
    private(set) var automatic: Bool
    private(set) var savedCounts: [String: Int] = [:]
    private var bytes: [String: Int64] = [:]

    func storage(_ slug: String? = nil) -> String {
        let size = slug.map { bytes[$0, default: 0] } ?? bytes.values.reduce(0, +)
        return size == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private func measure() {
        bytes.removeAll()
        for book in books where book.valid {
            var count = 0
            for i in 0..<book.count {
                if let size = try? file(book, i).resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes[book.slug, default: 0] += Int64(size)
                    count += 1
                }
            }
            savedCounts[book.slug] = count
        }
    }

    private var verified = false
    private var saving = false

    init(api: AccountAPI) {
        self.api = api
        cellular = UserDefaults.standard.bool(forKey: "Listening.cellular." + api.id)
        automatic = UserDefaults.standard.object(forKey: "Listening.auto." + api.id) as? Bool ?? true
        root = URL.applicationSupportDirectory.appending(path: "Listening/" + api.id)
        books = (try? JSONDecoder().decode([Book].self, from: Data(contentsOf: root.appending(path: "library.json")))) ?? []
        network.monitor.pathUpdateHandler = { [weak self] path in
            let local = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor [weak self] in self?.wifi = local }
        }
        network.monitor.start(queue: DispatchQueue(label: "Muffly.AudioNetwork"))
        measure()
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
            guard api.active else { return }
            books = next
            measure()
            verified = true
            try JSONEncoder().encode(books).write(to: root.appending(path: "library.json"), options: .atomic)
            message = nil
            for book in next where logs[book.slug]?.pending.isEmpty == false { await sync(book) }
        } catch { message = "Couldn’t refresh. Saved audio is still available." }
    }

    func autoSave(_ enabled: Bool) {
        automatic = enabled
        UserDefaults.standard.set(enabled, forKey: "Listening.auto." + api.id)
        if enabled { Task { await saveReadyAudio() } }
    }

    func saveReadyAudio() async {
        guard verified, !saving, api.active else { return }
        saving = true
        defer { saving = false }
        let editions = books.filter { $0.edition != nil }
        let total = editions.reduce(0) { $0 + $1.count }
        var done = 0
        var missing: [(Book, Int)] = []
        for book in editions {
            var local = 0
            for i in 0..<book.count {
                if cached(book, i) { local += 1 } else { missing.append((book, i)) }
            }
            savedCounts[book.slug] = local
            done += local
        }
        offlineStatus = "\(done) / \(total) files offline"
        var failed = Set<String>()
        var batchStart = Date()
        missing.sort { $0.1 < $1.1 }
        while !missing.isEmpty {
            guard canSave, api.active, !Task.isCancelled else { return }
            // Recheck access and prioritize fresh material even during a large initial fill.
            if Date().timeIntervalSince(batchStart) > 60 {
                await refresh()
                batchStart = Date()
                if books.contains(where: { current in
                    !editions.contains(where: { $0.slug == current.slug && $0.count == current.count }) && current.edition != nil
                }) { return }
            }
            let next = priority.flatMap { focus in
                missing.firstIndex { $0.0.slug == focus.slug && ($0.1 == focus.index || $0.1 == focus.index + 1) }
            }
            let (book, index) = missing.remove(at: next ?? 0)
            guard !failed.contains(book.slug) else { continue }
            do {
                _ = try await download(book, index, automaticFetch: true)
                done += 1
                offlineStatus = "\(done) / \(total) files offline"
            } catch CocoaError.fileWriteOutOfSpace {
                offlineStatus += " · Storage full"
                return
            } catch { failed.insert(book.slug) }
        }
        if !failed.isEmpty { offlineStatus += " · Interrupted, will retry" }
    }

    func download(_ book: Book, _ index: Int, automaticFetch: Bool = false) async throws -> URL {
        let output = file(book, index)
        if let pending = transfers[output] {
            do { return try await pending.value }
            catch {
                // A Wi-Fi transfer may fail as the listener switches to cellular.
                if automaticFetch { throw error }
            }
        }
        let pending = Task {
            defer { transfers[output] = nil }
            return try await fetch(book, index, automaticFetch)
        }
        transfers[output] = pending
        return try await pending.value
    }

    private func fetch(_ book: Book, _ index: Int, _ automaticFetch: Bool) async throws -> URL {
        guard api.active, books.contains(where: { $0.slug == book.slug }) else { throw CancellationError() }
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
            guard !automaticFetch || canSave else { throw CancellationError() }
            let bytes = try await api.request("storage/v1/object/authenticated/audiobooks/" + path,
                                              allowsCellular: !automaticFetch || cellular)
            guard api.active, !Task.isCancelled, books.contains(where: { $0.slug == book.slug }) else { throw CancellationError() }
            guard !bytes.isEmpty else { throw URLError(.zeroByteResource) }
            try handle.write(contentsOf: bytes)
        }
        if !cached(book, index) {
            let size = try handle.offset()
            try fm.moveItem(at: temporary, to: output)
            bytes[book.slug, default: 0] += Int64(size)
            savedCounts[book.slug, default: 0] += 1
        }
        return output
    }

    func removeDownloads(_ book: Book) {
        if book.edition != nil {
            autoSave(false)
            for (file, task) in transfers where file.deletingLastPathComponent().path == folder(book).path { task.cancel() }
            savedCounts[book.slug] = 0
            offlineStatus = "Auto-save paused"
        }
        defer { measure() }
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
