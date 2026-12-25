import Foundation
import SQLite3

/// Preserve frame order even if a reconnect returns the catalog in a different order.
struct PhotoJob: Codable, Sendable {
    var id = UUID()
    let shots: [Shot]
    var started = false
    var saved = false

    var formats: [String] { shots.map { $0.original.fileExtension } }
    var ids: [String] { shots.flatMap(\.ids) }
    func prefix(owner: UUID) -> String { "\(owner)/\(id)/".lowercased() }
}

/// Each sign-in owns a separate database. A manifest is durable before its first network request.
actor ImportHistory {
    private let database: OpaquePointer
    nonisolated let owner: UUID
    nonisolated let directory: URL

    init(root: URL, owner: UUID) throws {
        self.owner = owner
        var folder = root.appendingPathComponent(owner.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try folder.setResourceValues(options)
        directory = folder
        var handle: OpaquePointer?
        let schema = """
            CREATE TABLE IF NOT EXISTS seen (id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS pending (id TEXT PRIMARY KEY, manifest BLOB NOT NULL);
            """
        guard sqlite3_open(folder.appendingPathComponent("imports.sqlite").path, &handle) == SQLITE_OK,
              let handle, sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw HistoryError()
        }
        database = handle
    }

    deinit { sqlite3_close(database) }

    func processed() throws -> Set<String> {
        var ids = Set<String>()
        try query("SELECT id FROM seen") { row in
            ids.insert(String(cString: sqlite3_column_text(row, 0)))
        }
        return ids
    }

    func pending() throws -> [PhotoJob] {
        var jobs = [PhotoJob]()
        try query("SELECT manifest FROM pending ORDER BY rowid") { row in
            guard let bytes = sqlite3_column_blob(row, 0) else { throw HistoryError() }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
            jobs.append(try JSONDecoder().decode(PhotoJob.self, from: data))
        }
        return jobs
    }

    func enqueue(_ jobs: [PhotoJob]) throws {
        guard !jobs.isEmpty else { return }
        try query("BEGIN")
        do {
            for job in jobs { try store(job) }
            try query("COMMIT")
        } catch {
            try? query("ROLLBACK")
            throw error
        }
    }

    func store(_ job: PhotoJob) throws {
        let data = try JSONEncoder().encode(job)
        try query("""
            INSERT INTO pending VALUES (?, ?)
            ON CONFLICT(id) DO UPDATE SET manifest=excluded.manifest
            """, [job.id.uuidString.lowercased()], data)
    }

    func remove(_ job: PhotoJob) throws {
        try query("DELETE FROM pending WHERE id=?", [job.id.uuidString.lowercased()])
    }

    func record(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let values = Array(repeating: "(?)", count: ids.count).joined(separator: ",")
        try query("INSERT OR IGNORE INTO seen (id) VALUES " + values, ids)
    }

    private func query(_ sql: String, _ params: [String] = [], _ data: Data? = nil,
                       row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw HistoryError() }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in params.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, copy) == SQLITE_OK else {
                throw HistoryError()
            }
        }
        if let data {
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob(statement, Int32(params.count + 1), $0.baseAddress, Int32($0.count), copy)
            }
            guard result == SQLITE_OK else { throw HistoryError() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(statement)
            case SQLITE_DONE: return
            default: throw HistoryError()
            }
        }
    }

    struct HistoryError: LocalizedError {
        var errorDescription: String? {
            "Muffly couldn’t update its queue or history. Check available storage before retrying."
        }
    }
}
