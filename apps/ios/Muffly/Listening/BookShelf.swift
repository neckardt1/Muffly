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
    private var rates: ListeningRates
    func speed(_ book: Book) -> Int { rates.speed(book.slug) }
    func choose(_ speed: Int, for book: Book) {
        rates.choices[book.slug] = speed
        UserDefaults.standard.set(rates.choices, forKey: "Listening.rates." + api.id)
    }
    private let root: URL
    private(set) var books: [Book] = []
    private(set) var logs: [String: ListeningLog] = [:]
    var message: String?
    private let network = AudioNetwork()
    private(set) var wifi = false
    private(set) var online = true
    private(set) var cellular: Bool
    var canSave: Bool { automatic && (wifi || cellular) }
    var priority: (slug: String, index: Int)?

    func allowCellular(_ enabled: Bool) {
        cellular = enabled
        UserDefaults.standard.set(enabled, forKey: "Listening.cellular." + api.id)
        if enabled { startBulk() }
    }

    private var syncing = Set<String>()
    private(set) var refreshing = false
    private var lastRefresh = Date.distantPast
    private var transfers: [URL: Task<URL, Error>] = [:]
    private(set) var offlineStatus = ""
    private(set) var automatic: Bool
    private(set) var excluded: Set<String>
    private(set) var savedCounts: [String: Int] = [:]
    private var bytes: [String: Int64] = [:]

    func progress(_ book: Book, speed: Int, current: Double? = nil) -> String {
        (logs[book.slug] ?? ListeningLog()).progress(book, owner: api.owner, speed: speed, current: current).text
    }

    var recent: [Book] {
        books.compactMap { book -> (Book, Int64)? in
            guard let stamp = logs[book.slug]?.progress(book, owner: api.owner, speed: 100).recent else { return nil }
            return (book, stamp)
        }.sorted { $0.1 > $1.1 }.prefix(3).map { $0.0 }
    }

    func duration(_ seconds: Double, for book: Book) {
        logs[book.slug, default: ListeningLog()].fileDuration = seconds
        persist(book)
    }

    func offlineAhead(_ book: Book, position: Double) -> Double {
        if book.edition == nil {
            return cached(book, 0) ? max(0,(logs[book.slug]?.fileDuration ?? 0)-position) : 0
        }
        return book.offlineAhead(at: position) { sizes[book.slug]?[$0] != nil }
    }

    func includeInAutoSave(_ book: Book, _ include: Bool) {
        if include { excluded.remove(book.slug) } else { excluded.insert(book.slug) }
        UserDefaults.standard.set(Array(excluded), forKey: "Listening.excluded." + api.id)
        stopBulk()
        if include { startBulk() }
    }

    func storage(_ slug: String? = nil) -> String {
        let size = slug.map { bytes[$0, default: 0] } ?? bytes.values.reduce(0, +)
        return size == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    // Application Support files are immutable. Reconcile the index once per launch off the UI thread.
    private var sizes = [String: [Int: Int64]]()
    private func indexFiles() async {
        let files = books.filter(\.valid).map { book in
            (book.slug, (0..<book.count).map { file(book, $0) })
        }
        let snapshot = await Task.detached(priority: .utility) {
            files.map { slug, urls in
                var found: [Int: Int64] = [:]
                for (i, url) in urls.enumerated() {
                    if let n = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize { found[i] = Int64(n) }
                }
                return (slug, found)
            }
        }.value
        for (slug, found) in snapshot where books.contains(where: { $0.slug == slug }) {
            sizes[slug, default: [:]].merge(found) { current, _ in current }
            updateSize(slug)
        }
    }

    private func updateSize(_ slug: String) {
        let local = sizes[slug] ?? [:]
        savedCounts[slug] = local.count
        bytes[slug] = local.values.reduce(0,+)
    }

    private var indexing: Task<Void, Never>?
    private var bulk: Task<Void, Never>?
    private var lastLibrary: Data?
    private var lastEditions: Data?

    private var verified = false

    init(api: AccountAPI) {
        self.api = api
        rates = ListeningRates(choices: UserDefaults.standard.dictionary(forKey: "Listening.rates." + api.id) as? [String:Int] ?? [:],
                               fallback: UserDefaults.standard.integer(forKey: "Listening.speed." + api.id))
        cellular = UserDefaults.standard.bool(forKey: "Listening.cellular." + api.id)
        excluded = Set(UserDefaults.standard.stringArray(forKey: "Listening.excluded." + api.id) ?? [])
        automatic = UserDefaults.standard.object(forKey: "Listening.auto." + api.id) as? Bool ?? true
        root = URL.applicationSupportDirectory.appending(path: "Listening/" + api.id)
        books = (try? JSONDecoder().decode([Book].self, from: Data(contentsOf: root.appending(path: "library.json")))) ?? []
        network.monitor.pathUpdateHandler = { [weak self] path in
            let local = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            let connected = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.wifi = local
                self?.online = connected
            }
        }
        network.monitor.start(queue: DispatchQueue(label: "Muffly.AudioNetwork"))
        indexing = Task { await indexFiles() }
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

    func refresh(periodic: Bool = false) async {
        // Both displays can be active. Keep pull-to-refresh and explicit opens immediate.
        guard !refreshing, !periodic || Date.now.timeIntervalSince(lastRefresh) >= 25 else { return }
        lastRefresh = .now
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try? await api.rpc("claim_site_invitations")
            await indexing?.value
            let library = try await api.rpc("audiobook_library", ["p_user": api.id])
            if library == lastLibrary {
                let metadata = try await api.rpc("audiobook_editions", ["p_user": api.id])
                if metadata == lastEditions {
                    message = nil
                    await retryPending()
                    return
                }
                try apply(books, library: library, metadata: metadata)
                await retryPending()
                return
            }
            let next = try JSONDecoder().decode([Book].self, from: library).filter(\.valid)
            for old in books where !next.contains(where: { $0.slug == old.slug }) {
                try? FileManager.default.removeItem(at: folder(old))
                try? FileManager.default.removeItem(at: logFile(old))
                logs[old.slug] = nil
                sizes[old.slug] = nil
                updateSize(old.slug)
            }
            let previousCount = books.count
            books.removeAll { old in !next.contains { $0.slug == old.slug } }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if books.count < previousCount {
                lastLibrary = nil
                try JSONEncoder().encode(books).write(to: root.appending(path: "library.json"), options: .atomic)
            }
            let metadata = try await api.rpc("audiobook_editions", ["p_user": api.id])
            try apply(next, library: library, metadata: metadata)
            await retryPending()
        } catch { message = "Couldn’t refresh. Saved audio is still available." }
    }

    private func apply(_ list: [Book], library: Data, metadata: Data) throws {
        guard api.active else { return }
        let editions = try JSONDecoder().decode([String: Book.Edition].self, from: metadata)
        var next = list
        for i in next.indices { next[i].edition = editions[next[i].slug] }
        try JSONEncoder().encode(next).write(to: root.appending(path: "library.json"), options: .atomic)
        books = next
        bulk?.cancel()
        verified = true
        message = nil
        lastLibrary = library
        lastEditions = metadata
    }

    func autoSave(_ enabled: Bool) {
        automatic = enabled
        UserDefaults.standard.set(enabled, forKey: "Listening.auto." + api.id)
        if enabled { startBulk() }
    }

    private func retryPending() async {
        for book in books where logs[book.slug]?.pending.isEmpty == false ||
            Date().timeIntervalSince(syncedAt[book.slug] ?? .distantPast) > 120 {
            await sync(book)
        }
    }

    func startBulk() {
        guard verified, api.active, bulk?.isCancelled != false else { return }
        let previous = bulk
        bulk = Task {
            // Finish cancelling the old manifest before starting its replacement.
            await previous?.value
            guard !Task.isCancelled else { return }
            await saveReadyAudio()
            if !Task.isCancelled { bulk = nil }
        }
    }

    func stopBulk() { bulk?.cancel() }

    private func saveReadyAudio() async {
        let editions = books.filter { $0.edition != nil && !excluded.contains($0.slug) }
        let total = editions.reduce(0) { $0 + $1.count }
        var missing = editions.flatMap { book in
            (0..<book.count).filter { sizes[book.slug]?[$0] == nil }.map { (book, $0) }
        }.sorted { $0.1 > $1.1 }
        func report() {
            let done = editions.reduce(0) { $0 + (savedCounts[$1.slug] ?? 0) }
            offlineStatus = "\(done) / \(total) files offline"
        }
        report()
        while !missing.isEmpty && canSave && api.active && !Task.isCancelled {
            if let focus = priority, let n = missing.firstIndex(where: {
                $0.0.slug == focus.slug && $0.1 == focus.index + 1
            }) { missing.swapAt(n, missing.count - 1) }
            let pair = Array(missing.suffix(2))
            missing.removeLast(pair.count)
            do {
                try await fetchPair(pair, bulk: true)
                report()
            } catch CocoaError.fileWriteOutOfSpace {
                offlineStatus += " · Storage full"
                return
            } catch {
                offlineStatus += " · Interrupted, will retry"
                return
            }
        }
    }

    func save(_ book: Book, files: Range<Int>) async throws {
        for i in stride(from: files.lowerBound, to: files.upperBound, by: 2) {
            try Task.checkCancellation()
            let pair = (i..<min(i+2, files.upperBound)).filter { sizes[book.slug]?[$0] == nil }
            try await fetchPair(pair.map { (book, $0) }, bulk: false)
        }
    }

    private func fetchPair(_ pair: [(Book, Int)], bulk: Bool) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (book, i) in pair {
                group.addTask { _ = try await self.download(book, i, automaticFetch: bulk) }
            }
            try await group.waitForAll()
        }
    }

    // Reserve a fourth slot for playback. Limit bulk traffic even for multipart books.
    private var activeRequests = 0
    private func chunk(_ path: String, bulk: Bool, urgent: Bool) async throws -> Data {
        while activeRequests >= (bulk ? 2 : urgent ? 4 : 3) {
            try await Task.sleep(for: .milliseconds(30))
        }
        try Task.checkCancellation()
        guard api.active, !bulk || canSave else { throw CancellationError() }
        activeRequests += 1
        defer { activeRequests -= 1 }
        let data = try await api.request("storage/v1/object/authenticated/audiobooks/" + path,
                                         allowsCellular: !bulk || cellular)
        guard !data.isEmpty else { throw URLError(.zeroByteResource) }
        return data
    }

    func download(_ book: Book, _ index: Int, automaticFetch: Bool = false, urgent: Bool = false) async throws -> URL {
        try Task.checkCancellation()
        let output = file(book, index)
        if let pending = transfers[output] {
            do { return try await pending.value }
            catch {
                // A Wi-Fi transfer may fail as the listener switches to cellular.
                try Task.checkCancellation()
                if automaticFetch { throw error }
                if let retry = transfers[output] { return try await retry.value }
            }
        }
        let pending = Task {
            defer { transfers[output] = nil }
            return try await fetch(book, index, automaticFetch, urgent)
        }
        transfers[output] = pending
        return try await withTaskCancellationHandler {
            try await pending.value
        } onCancel: {
            pending.cancel()
        }
    }

    private func fetch(_ book: Book, _ index: Int, _ automaticFetch: Bool, _ urgent: Bool) async throws -> URL {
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
        for i in stride(from: 0, to: paths.count, by: 2) {
            async let first = chunk(paths[i], bulk: automaticFetch, urgent: urgent)
            let second = i + 1 < paths.count ? try await chunk(paths[i+1], bulk: automaticFetch, urgent: urgent) : nil
            let data = try await first
            guard api.active, !Task.isCancelled, books.contains(where: { $0.slug == book.slug }) else { throw CancellationError() }
            try handle.write(contentsOf: data)
            if let second { try handle.write(contentsOf: second) }
        }
        if !cached(book, index) {
            let size = try handle.offset()
            try fm.moveItem(at: temporary, to: output)
            sizes[book.slug, default: [:]][index] = Int64(size)
            updateSize(book.slug)
        }
        return output
    }

    func removeDownloads(_ book: Book) {
        if book.edition != nil {
            stopBulk()
            includeInAutoSave(book, false)
            for (file, task) in transfers where file.deletingLastPathComponent().path == folder(book).path { task.cancel() }
            savedCounts[book.slug] = 0
            offlineStatus = "Auto-save off for this book"
        }
        sizes[book.slug] = nil
        updateSize(book.slug)
        do { try FileManager.default.removeItem(at: folder(book)) }
        catch { message = "Couldn’t remove saved audio." }
    }

    func record(_ book: Book, seconds: Double, played: Bool) {
        logs[book.slug, default: ListeningLog()].record(api.owner, seconds: seconds, played: played)
        persist(book)
        if !played { Task { await sync(book) } }
    }

    private func persist(_ book: Book) {
        do { try JSONEncoder().encode(logs[book.slug]).write(to: logFile(book), options: .atomic) }
        catch { message = "Couldn’t save your position on this iPhone." }
    }

    private var syncedAt = [String: Date]()
    private var resync = Set<String>()
    func sync(_ book: Book, fresh: Bool = false) async {
        // An explicit resume waits for an in-flight sync rather than taking its
        // stale cache as a successful refresh. The caller has its own deadline.
        if fresh {
            while syncing.contains(book.slug) && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
            }
            if Task.isCancelled { return }
        }
        guard syncing.insert(book.slug).inserted else { resync.insert(book.slug); return }
        defer {
            syncing.remove(book.slug)
            if resync.remove(book.slug) != nil && logs[book.slug]?.pending.isEmpty == false {
                Task { await sync(book) }
            }
        }
        let batch = logs[book.slug]?.pending ?? []
        if !fresh, batch.isEmpty, let last = syncedAt[book.slug], Date().timeIntervalSince(last) < 20 { return }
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
            syncedAt[book.slug] = Date()
            persist(book)
        } catch { if !Task.isCancelled { message = "Listening log offline. Changes will retry." } }
    }
}
