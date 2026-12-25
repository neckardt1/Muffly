import Foundation
import SQLite3

/// Only identifiers are retained. Commit one burst at a time, including its rejected frames.
actor ImportHistory {
    private let database: OpaquePointer

    init(url: URL? = nil) throws {
        var handle: OpaquePointer?
        let opened = sqlite3_open(url?.path ?? ":memory:", &handle)
        guard opened == SQLITE_OK, let handle,
              sqlite3_exec(handle, "CREATE TABLE IF NOT EXISTS seen (id TEXT PRIMARY KEY)", nil, nil, nil) == SQLITE_OK
        else {
            sqlite3_close(handle)
            throw HistoryError()
        }
        database = handle
    }

    deinit { sqlite3_close(database) }

    func processed() throws -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT id FROM seen", -1, &statement, nil) == SQLITE_OK else {
            throw HistoryError()
        }
        defer { sqlite3_finalize(statement) }
        var ids = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: ids.insert(String(cString: sqlite3_column_text(statement, 0)))
            case SQLITE_DONE: return ids
            default: throw HistoryError()
            }
        }
    }

    func record(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let values = Array(repeating: "(?)", count: ids.count).joined(separator: ",")
        var statement: OpaquePointer?
        let insert = "INSERT OR IGNORE INTO seen (id) VALUES " + values
        guard sqlite3_prepare_v2(database, insert, -1, &statement, nil) == SQLITE_OK else { throw HistoryError() }
        defer { sqlite3_finalize(statement) }
        for (index, id) in ids.enumerated() {
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self) // SQLITE_TRANSIENT
            guard sqlite3_bind_text(statement, Int32(index + 1), id, -1, copy) == SQLITE_OK else {
                throw HistoryError()
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw HistoryError() }
    }

    struct HistoryError: LocalizedError {
        var errorDescription: String? {
            "Muffly couldn’t access its import history. Check available storage before retrying to avoid duplicates."
        }
    }
}
