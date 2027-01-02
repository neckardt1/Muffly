import Foundation
import SQLite3

struct RankedFrame: Codable, Sendable {
    let parent: UUID
    let rank: Int
    let choice: PhotoChoice
    var verdict: EditVerdict?
    var autoSaveTenths: Int?
    var rankScore: Int { verdict?.rankScore ?? (choice.score ?? 0) * 10 }
}

struct SavedBurstWinner: Sendable {
    let id: UUID
    let preview: URL
    let rankScore: Int
}

struct BurstDecision: Sendable {
    let winner: UUID?
    let rankScore: Int
}

/// The identity is the job, never a view revision or a relaunch. A confirmed
/// local result can be retried over the network without repeating PhotoKit.
struct ReviewRequest: Codable, Sendable {
    enum State: String, Codable { case remote, queued, writing, saved, dismissed }
    let id: UUID
    let batch: UUID?
    let choice: ReviewChoice
    var state: State
    var synced = false
    var verified: Bool?
    var selectionBatch: UUID?
    var manualHold: Bool { selectionBatch != nil && state == .writing && verified == true }
    var confirmed: Bool { state == .saved || state == .dismissed }
    // An offline dismissal retains the edit in case a web Keep is in flight.
    var receipt: String { state == .saved || (state == .dismissed && synced) ? state.rawValue : "pending" }
}

struct PhotoSuggestion: Identifiable, Sendable {
    let frame: RankedFrame
    let shot: Shot
    let preview: URL
    let edit: URL?
    let onPhone: Bool
    let batch: UUID?
    var directed = false
    var originalCopy = false
    var pending: ReviewRequest?
    var highlighted = false
    var savedWinner: SavedBurstWinner? = nil
    var id: UUID { frame.choice.job }
    var inspectorURL: URL { edit ?? preview }

    func precedes(_ other: Self) -> Bool {
        if highlighted != other.highlighted { return highlighted }
        if frame.rankScore != other.frame.rankScore { return frame.rankScore > other.frame.rankScore }
        let date = shot.date ?? .distantPast
        let otherDate = other.shot.date ?? .distantPast
        if date != otherDate { return date > otherDate }
        return id.uuidString < other.id.uuidString
    }

    // A higher score may have arrived while Photos was saving this edit.
    func nextAfterDecision(in remaining: [Self]) -> Self? {
        remaining.first { precedes($0) } ?? remaining.last
    }

    static func neighbor(_ id: UUID, _ step: Int, in items: [Self]) -> Self? {
        guard let index = items.firstIndex(where: { $0.id == id }), items.indices.contains(index + step) else { return nil }
        return items[index + step]
    }
}

struct PhotoJobIssue: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case processing, photos, foreground, interrupted }
    let kind: Kind
    let message: String
    var needsAccess: Bool { kind == .photos || kind == .foreground }

    // Existing manifests and the worker both report these as processing errors.
    var damagedParts: Bool {
        message.hasPrefix("RAW parts differ.") || message.hasPrefix("RAW verification failed.")
    }

    var canRetryTogether: Bool {
        kind == .processing && !damagedParts && !message.hasPrefix("Missing local save receipt.") &&
            message != PhotoServiceError.invalidRAW.localizedDescription
    }

    static let interruptedSave = Self(kind: .interrupted, message:
        "A save was interrupted. Check Photos first. Retry only if the photo is missing.")
}

struct PhotoIssue: Identifiable, Sendable {
    let id: UUID
    let name: String
    let shots: Int
    let issue: PhotoJobIssue
    let retryGroup: UUID
    let canRetryTogether: Bool
}

/// One set of jobs per account, spanning overlapping card copies and all their retries.
struct ImportWorkload: Sendable {
    var id: UUID?
    var frames = 0
    var previews = 0
    var bursts = 0
    var ranked = 0
    var edits = 0
    var outstanding = Set<UUID>()
    var edited: Int { edits - outstanding.count }
    var received = 0
    var automatic = 0
}

struct ImportReceipt: Sendable {
    let batch: UUID
    var focusNote: String?
    let source: String
    let date: Date
    let planned: Int
    let copied: Int
    let saved: Int
    let suggestions: Int
    let issues: Int
    let pending: Int
}

struct PreviousRAW: Identifiable, Sendable {
    let id: String
    let name: String
    let date: Date?
    var usesFiles: Bool { RAWFingerprint.sourceID(id).hasPrefix("folder|") }

    // Older installs retained these opaque source identities without batch membership.
    init?(_ id: String) {
        let source = RAWFingerprint.sourceID(id)
        let fields = source.components(separatedBy: "|")
        guard (source.hasPrefix("usb|") && fields.count >= 6) || (source.hasPrefix("folder|") && fields.count >= 4)
        else { return nil }
        let name = (fields[fields.count - 3] as NSString).lastPathComponent
        guard CameraFile.rawExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        self.id = id
        self.name = name
        let seconds = Double(fields.last ?? "") ?? 0
        date = seconds.isFinite && seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }
}

struct PastImport: Identifiable, Sendable {
    struct Output: Identifiable, Sendable {
        let id: String
        let name: String
        let captured: Date?
        let saved: Date
    }
    let id: UUID
    let source: String
    let started: Date
    let phone: Bool
    let count: Int
    let saved: Int
    var focusNote: String?
    var rawIDs = Set<String>()
    var outputs = [Output]()
}

struct ImportArchive: Sendable {
    var batches: [PastImport] = []
    var raws: [PreviousRAW] = []
}

/// Preserve frame order even if a reconnect returns the catalog in a different order.
struct PhotoJob: Codable, Sendable {
    var id = UUID()
    let shots: [Shot]
    var started = false
    var saved = false
    var savedAt: Date?
    var verified: Bool?
    var selection: RankedFrame? = nil
    // A partially copied batch survives a crash, but cannot be submitted.
    var copying: Bool?
    var batch: UUID?
    var part: PhotoBatchPart?
    var issue: PhotoJobIssue?
    // Only pending authorizes a send. Dispatching requires reconciliation
    // through status after interruption. Older manifests decode this as nil.
    enum RetryIntent: String, Codable, Sendable { case pending, dispatching }
    var retryIntent: RetryIntent?
    var retryGroup: UUID { batch ?? selection?.parent ?? id }
    var canRetryTogether: Bool {
        issue?.canRetryTogether == true && copying != true && !saved && verified != true
    }
    // New ranked children elect one automatic keeper after the burst's
    // finished-edit judgments are available. Old manifests remain independent.
    var directed: Bool?
    var originalCopy: Bool?
    // Old pending and review manifests contain JPEGs.
    var resultFormat: PhotoResultFormat?
    var resultEdition: Int?
    var singleAutoPerBurst: Bool?
    var candidate: EditVerdict?
    var shortlisted: Bool { selection != nil && selection?.choice.auto == nil }
    // Local delivery may mean cached for review. Only saved is a Photos receipt.
    var delivered: Bool { saved || selection?.verdict?.decision == .review }

    var formats: [String] { shots.map { $0.original.fileExtension } }
    var ids: [String] { shots.flatMap(\.ids) }
    func prefix(owner: UUID) -> String { "\(owner)/\(id)/".lowercased() }

    fileprivate var priority: Int {
        if started || saved { return 0 }
        return selection?.choice.auto == true ? 1 : 2
    }
}

/// Each sign-in owns a separate database. A manifest is durable before its first network request.
actor ImportHistory {
    private let database: OpaquePointer
    private var diagnosticSender: PhotoDiagnostic.Sender?
    private var flushing = false
    private var verification = RAWVerification()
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
            CREATE TABLE IF NOT EXISTS photo_diagnostics (
                id TEXT PRIMARY KEY, job TEXT, stage TEXT, attempt INTEGER, occurred REAL,
                delivery TEXT NOT NULL DEFAULT 'pending', event BLOB);
            CREATE INDEX IF NOT EXISTS diagnostic_attempt ON photo_diagnostics(job,stage,attempt);
            CREATE TABLE IF NOT EXISTS seen (id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS raw_content (id TEXT PRIMARY KEY, bytes INTEGER NOT NULL, sha256 TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS camera_frames (
                parent TEXT NOT NULL, slot INTEGER NOT NULL, batch TEXT NOT NULL, source TEXT NOT NULL,
                format TEXT NOT NULL, bytes INTEGER NOT NULL, curation TEXT NOT NULL,
                edit TEXT, edition INTEGER, exported REAL, PRIMARY KEY(parent,slot)
            );
            CREATE INDEX IF NOT EXISTS frame_batch ON camera_frames(batch);
            CREATE TABLE IF NOT EXISTS camera_selections (
                batch TEXT PRIMARY KEY, owner TEXT NOT NULL, plan BLOB
            );
            CREATE TABLE IF NOT EXISTS pending (id TEXT PRIMARY KEY, manifest BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS suggestions (id TEXT PRIMARY KEY, captured REAL NOT NULL, manifest BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS review_choices (id TEXT PRIMARY KEY, request BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS review_alerts (id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS burst_decisions (parent TEXT PRIMARY KEY, winner TEXT NOT NULL, rank_score INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS current_import (
                id TEXT PRIMARY KEY, frames INTEGER NOT NULL, previews INTEGER DEFAULT 0,
                done INTEGER DEFAULT 0, received INTEGER DEFAULT 0, automatic INTEGER DEFAULT 0
            );
            -- Only outstanding manifests have a reliable identity on upgrade.
            INSERT OR IGNORE INTO current_import(id, frames, done, received, automatic)
                SELECT id, CASE WHEN json_extract(m,'$.selection') IS NULL THEN json_array_length(m,'$.shots') ELSE 0 END,
                       delivered, delivered, coalesce(json_extract(m,'$.saved'),0)
                FROM (SELECT id, CAST(manifest AS TEXT) m, (json_extract(CAST(manifest AS TEXT),'$.saved') OR
                       json_extract(CAST(manifest AS TEXT),'$.selection.verdict') IS NOT NULL OR
                       json_extract(CAST(manifest AS TEXT),'$.candidate') IS NOT NULL) delivered FROM pending);
            CREATE TABLE IF NOT EXISTS import_batches (id TEXT PRIMARY KEY, started REAL NOT NULL, source TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS import_notes (batch TEXT PRIMARY KEY, note TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS import_files (batch TEXT, id TEXT, name TEXT NOT NULL, captured REAL,
                saved REAL, PRIMARY KEY(batch,id));
            CREATE TABLE IF NOT EXISTS phone_inbox (
                id TEXT PRIMARY KEY, created REAL NOT NULL, expected INTEGER NOT NULL,
                queued INTEGER DEFAULT 0, muted INTEGER DEFAULT 0, notified INTEGER DEFAULT 0, shared INTEGER DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS import_facts (job TEXT NOT NULL, kind TEXT NOT NULL, batch TEXT NOT NULL,
                count INTEGER NOT NULL, PRIMARY KEY(job, kind));
            """
        guard sqlite3_open(folder.appendingPathComponent("imports.sqlite").path, &handle) == SQLITE_OK,
              let handle, sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw HistoryError()
        }
        database = handle
    }

    deinit { sqlite3_close(database) }

    // Best effort: queue health and Photos receipts must never depend on diagnostics.
    @discardableResult
    func diagnose(_ job: UUID, _ batch: UUID?, _ stage: PhotoDiagnostic.Stage, _ code: PhotoDiagnostic.Code,
                  local: Bool = false, bytes: Int64? = nil, http: Int? = nil, attempt: Int? = nil,
                  occurred: Date = Date()) -> Int? {
        do {
            var number = attempt ?? 1
            if attempt == nil {
                try query("SELECT coalesce(max(attempt),0)+1 FROM photo_diagnostics WHERE job=? AND stage=?",
                          [job.uuidString, stage.rawValue]) { number = Int(sqlite3_column_int($0, 0)) }
            }
            let event = PhotoDiagnostic(id: UUID(), job: job, batch: batch, local: local, stage: stage, code: code,
                                        occurred: occurred, attempt: number,
                                        bytes: bytes.flatMap { (0...1_099_511_627_776).contains($0) ? $0 : nil },
                                        http: http.flatMap { (100...599).contains($0) ? $0 : nil })
            try transaction {
                try query("INSERT INTO photo_diagnostics(id,job,stage,attempt,occurred,event) VALUES(?,?,?,?,?,?)",
                          [event.id.uuidString, job.uuidString, stage.rawValue, String(number),
                           String(event.occurred.timeIntervalSince1970)], try JSONEncoder().encode(event))
                try pruneDiagnostics()
            }
            scheduleDiagnostics()
            return number
        } catch { return nil }
    }

    private func pruneDiagnostics() throws {
        try query("""
            DELETE FROM photo_diagnostics WHERE occurred < ? OR rowid <=
              (SELECT rowid FROM photo_diagnostics ORDER BY rowid DESC LIMIT 1 OFFSET 1024)
            """, [String(Date().timeIntervalSince1970 - 7 * 86400)])
    }

    func diagnostics(pendingOnly: Bool = false) throws -> [PhotoDiagnostic] {
        try pruneDiagnostics()
        let clause = pendingOnly ? "AND delivery='pending' ORDER BY rowid LIMIT 32" : "ORDER BY rowid"
        while true {
            var events = [PhotoDiagnostic]()
            var broken = [String]()
            try query("SELECT id,event FROM photo_diagnostics WHERE event IS NOT NULL " + clause) { row in
                let id = String(cString: sqlite3_column_text(row, 0))
                guard let bytes = sqlite3_column_blob(row, 1) else { broken.append(id); return }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1)))
                guard let event = try? JSONDecoder().decode(PhotoDiagnostic.self, from: data),
                      event.id.uuidString == id else { broken.append(id); return }
                events.append(event)
            }
            for id in broken {
                try query("UPDATE photo_diagnostics SET delivery='rejected', event=NULL WHERE id=?", [id])
            }
            if !events.isEmpty || broken.isEmpty || !pendingOnly { return events }
        }
    }

    func flushDiagnostics(using send: PhotoDiagnostic.Sender) async throws {
        // At most one retained queue per pass, even if new imports keep arriving.
        for _ in 0..<32 {
            let page = try diagnostics(pendingOnly: true)
            if page.isEmpty { return }
            let outcomes = try await send(page)
            guard outcomes.count == page.count else { throw PhotoServiceError.invalidResponse }
            try transaction {
                for (event, outcome) in zip(page, outcomes) {
                    try query("UPDATE photo_diagnostics SET delivery=? WHERE id=?", [outcome.rawValue, event.id.uuidString])
                }
            }
        }
    }

    func enableDiagnostics(_ sender: @escaping PhotoDiagnostic.Sender) {
        diagnosticSender = sender
        scheduleDiagnostics()
    }

    private func scheduleDiagnostics() {
        guard let sender = diagnosticSender, !flushing else { return }
        flushing = true
        Task {
            defer { flushing = false }
            for seconds in [1, 5, 30] {
                do {
                    try await Task.sleep(for: .seconds(seconds))
                    try await PhotoTrace.$current.withValue(nil) { try await flushDiagnostics(using: sender) }
                    if try diagnostics(pendingOnly: true).isEmpty { return }
                } catch is CancellationError { return }
                catch { continue } // Next event or foreground resume also drains the persisted outbox.
            }
        }
    }

    func rawIndex(known: Set<String>) throws -> RAWIndex {
        var index = RAWIndex()
        // Each detected connection verifies matched bytes again, including
        // mount cycles within the same app process.
        verification = RAWVerification()
        index.retained = try retainedSlots(known: known)
        let journaled = Set(index.retained.values.joined().map(\.file.id))
        var proven = try processed()
        var missing = [CameraFile]()
        for job in try pending() {
            for (i, shot) in job.shots.enumerated() where shot.original.isRAW {
                let file = shot.original
                if job.copying == true {
                    if staged(job, i) == nil { missing.append(file) }
                    else { proven.insert(file.historyID) }
                } else if journaled.contains(file.historyID) || staged(job, i) != nil {
                    // This manifest has already left the copy queue. Reconnect
                    // restores its bound slot without creating a second job.
                    proven.insert(file.historyID)
                }
            }
        }
        try query("SELECT id,bytes,sha256 FROM raw_content") { row in
            let id = String(cString: sqlite3_column_text(row, 0))
            let digest = String(cString: sqlite3_column_text(row, 2))
            index.byID[id] = digest
            index.sources.insert(RAWFingerprint.sourceID(id))
            if known.contains(id), proven.contains(id) {
                index.digests.insert(digest)
                index.sizes.insert(sqlite3_column_int64(row, 1))
            }
        }
        // A verified scratch read can precede a crash or failed move. Match
        // those bytes to the original slot, even under a different source ID.
        for file in missing {
            guard let digest = index.byID[file.historyID] ?? file.fingerprint?.sha256 else { continue }
            index.waiting.insert(file.historyID)
            index.sources.insert(file.id)
            index.sizes.insert(max(0, file.byteCount))
            index.resume[digest, default: []].insert(file.historyID)
        }
        return index
    }

    private func retainedSlots(known: Set<String>) throws -> [String: [RetainedRAW]] {
        var slots = [String: [RetainedRAW]]()
        try query("""
            SELECT f.parent,f.slot,f.source,f.format,r.bytes,r.sha256,f.bytes
            FROM camera_frames f JOIN raw_content r ON f.source=r.id
            """) { row in
            let id = String(cString: sqlite3_column_text(row, 2))
            guard known.contains(id) else { return }
            let type = String(cString: sqlite3_column_text(row, 3))
            let size = sqlite3_column_int64(row, 4)
            let planned = sqlite3_column_int64(row, 6)
            let slot = Int(sqlite3_column_int64(row, 1))
            let hash = String(cString: sqlite3_column_text(row, 5))
            guard let parent = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))),
                  slot >= 0, CameraFile.rawExtensions.contains(type), PreviousRAW(id) != nil,
                  size > 0, planned <= 0 || planned == size, hash.count == 64 else { throw HistoryError() }
            let file = CameraFile(id: id, name: "source." + type, folder: "", byteCount: size, capturedAt: nil)
            slots[hash, default: []].append(RetainedRAW(owner: owner, parent: parent, slot: slot,
                                                        file: file, sha256: hash))
        }
        return slots
    }

    func needsRepair(_ slot: RetainedRAW) throws -> Bool {
        try Task.checkCancellation()
        guard slot.owner == owner else { throw HistoryError() }
        return verification.verified(slot.location(in: directory), slot.file, slot.sha256) == nil
    }

    /// Publish a new verified copy under this account. Never overwrite or move
    /// an existing slot, even when corrupt. Never move a camera source.
    func restore(_ slot: RetainedRAW, from copy: URL, in scratch: URL) throws -> Bool {
        guard try needsRepair(slot) else { return false }
        guard copy.isFileURL, RAWVerification.safeDirectory(scratch),
              copy.deletingLastPathComponent().standardizedFileURL.path == scratch.standardizedFileURL.path,
              try RAWFingerprint.read(copy, file: slot.file).sha256 == slot.sha256 else {
            throw USBError.incomplete(slot.file.name)
        }
        var bound = false
        try query("""
            SELECT 1 FROM camera_frames f JOIN raw_content r ON f.source=r.id
            WHERE f.parent=? AND f.slot=? AND f.source=? AND f.format=? AND r.bytes=? AND r.sha256=?
            """, [slot.parent.uuidString, String(slot.slot), slot.file.id, slot.file.fileExtension,
                  String(slot.file.byteCount), slot.sha256]) { _ in bound = true }
        guard bound else { throw HistoryError() }
        let folder = slot.location(in: directory).appendingPathExtension("repairs")
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        guard RAWVerification.safeDirectory(folder) else { throw HistoryError() }
        let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(slot.file.fileExtension)
        try Task.checkCancellation()
        try files.moveItem(at: copy, to: url)
        guard verification.matches(url, slot.file, slot.sha256) else { throw HistoryError() }
        return true
    }

    private func indexRAW(_ copy: URL, file: CameraFile) throws {
        let result = try RAWFingerprint.read(copy, file: file)
        guard file.fingerprint == nil || file.fingerprint?.sha256 == result.sha256 else {
            throw USBError.incomplete(file.name)
        }
        // An old pending rerun can predate fingerprints. Never bind its
        // previously seen metadata to bytes from a later card.
        var legacy = false
        try query("SELECT 1 FROM seen WHERE id=? AND NOT EXISTS (SELECT 1 FROM raw_content WHERE id=seen.id)",
                  [file.historyID]) { _ in legacy = true }
        if legacy { return }
        // This is a reservation until rawIndex sees a valid slot or a receipt.
        try query("""
            INSERT INTO raw_content VALUES (?,?,?)
            ON CONFLICT(id) DO UPDATE SET bytes=excluded.bytes WHERE sha256=excluded.sha256
            """, [file.historyID, String(result.bytes), result.sha256])
        guard sqlite3_changes(database) == 1 else { throw USBError.incomplete(file.name) }
    }

    func processed() throws -> Set<String> {
        var ids = Set<String>()
        try query("SELECT id FROM seen") { row in
            ids.insert(String(cString: sqlite3_column_text(row, 0)))
        }
        return ids
    }

    func pending() throws -> [PhotoJob] {
        try jobs("SELECT manifest FROM pending ORDER BY rowid").sorted { $0.priority < $1.priority }
    }

    private func completedIDs() throws -> Set<String> {
        let active = try pending()
        return try processed().subtracting(active.flatMap(\.ids))
            .subtracting(active.flatMap { $0.shots.map(\.original.id) })
    }

    func validateReprocess(_ ids: Set<String>) throws {
        guard !ids.isEmpty, try ids.isSubset(of: completedIDs()) else {
            throw ImportFailure.worker("Choose previously processed RAWs from this account. Finish pending copies or edits first.")
        }
    }

    func archive() throws -> ImportArchive {
        let ids = try completedIDs()
        var archive = ImportArchive()
        archive.raws = ids.compactMap(PreviousRAW.init).sorted {
            if $0.date == $1.date { return $0.id < $1.id }
            return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
        }
        try query("""
            SELECT b.id, b.source, b.started, p.id IS NOT NULL,
                   sum(CASE WHEN f.kind='planned' THEN f.count ELSE 0 END),
                   sum(CASE f.kind WHEN 'saved' THEN f.count WHEN 'verified' THEN -f.count ELSE 0 END), n.note
            FROM import_batches b JOIN import_facts f ON f.batch=b.id
            LEFT JOIN phone_inbox p ON p.id=b.id
            LEFT JOIN import_notes n ON n.batch=b.id GROUP BY b.id ORDER BY b.started DESC
            """) { row in
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else { return }
            archive.batches.append(PastImport(id: id, source: String(cString: sqlite3_column_text(row, 1)),
                started: Date(timeIntervalSince1970: sqlite3_column_double(row, 2)), phone: sqlite3_column_int(row, 3) != 0,
                count: Int(sqlite3_column_int64(row, 4)), saved: Int(sqlite3_column_int64(row, 5)),
                focusNote: sqlite3_column_text(row, 6).map { String(cString: $0) }))
        }
        let index = Dictionary(uniqueKeysWithValues: archive.batches.enumerated().map { ($0.element.id.uuidString, $0.offset) })
        try query("SELECT batch,id,name,captured,saved FROM import_files ORDER BY saved DESC") { row in
            guard let i = index[String(cString: sqlite3_column_text(row, 0))] else { return }
            let id = String(cString: sqlite3_column_text(row, 1))
            if ids.contains(id), PreviousRAW(id) != nil { archive.batches[i].rawIDs.insert(id) }
            if sqlite3_column_type(row, 4) != SQLITE_NULL {
                archive.batches[i].outputs.append(PastImport.Output(id: id, name: String(cString: sqlite3_column_text(row, 2)),
                    captured: sqlite3_column_type(row, 3) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(row, 3)),
                    saved: Date(timeIntervalSince1970: sqlite3_column_double(row, 4))))
            }
        }
        return archive
    }

    // A recycled name, size and timestamp can still contain a new photo.
    // Fetch its capture date for grouping if we can compare its contents.
    func skippableMetadata() throws -> Set<String> {
        var cached = try catalogState().known
        try query("SELECT id FROM raw_content") { row in
            cached.remove(String(cString: sqlite3_column_text(row, 0)))
        }
        return cached
    }

    // Take one snapshot after catalog discovery. A pending job may have
    // become seen (or split into edit jobs) while the camera was connecting.
    func catalogState() throws -> (known: Set<String>, interrupted: [PhotoJob]) {
        let jobs = try pending()
        return (try processed().union(jobs.flatMap(\.ids)), jobs.filter { $0.copying == true })
    }

    func needsCard(_ id: UUID) throws {
        guard var job = try pending().first(where: { $0.id == id }), !job.delivered else { return }
        job.copying = true
        try store(job)
    }

    func suggestions() throws -> [PhotoSuggestion] {
        let items = try jobs("""
            SELECT manifest FROM suggestions LEFT JOIN review_choices USING(id)
            WHERE request IS NULL OR json_extract(CAST(request AS TEXT),'$.state')<>'dismissed'
            """).compactMap { job -> PhotoSuggestion? in
            if try requiresSelection(job.batch), try reviewRequest(job.id)?.selectionBatch != job.batch { return nil }
            guard let frame = job.selection, let shot = job.shots.first else { throw HistoryError() }
            let edit = frame.verdict == nil ? nil : editURL(job)
            return PhotoSuggestion(frame: frame, shot: shot, preview: previewURL(job.id), edit: edit,
                                   onPhone: edit != nil || staged(job, 0) != nil, batch: job.batch, directed: job.directed == true,
                                   originalCopy: job.originalCopy == true, pending: try reviewRequest(job.id), savedWinner: try savedWinner(for: job))
        }
        return items.sorted { $0.precedes($1) }
    }

    // Ranked children still refer to the parent's original slot. The SQLite
    // transaction hands off ownership without copying or renaming a RAW.
    private func original(_ job: PhotoJob, _ index: Int) -> URL {
        if let batch = job.batch, job.shots[index].original.isPhoneStill {
            return phoneDirectory(batch).appendingPathComponent(job.shots[index].original.name)
        }
        let id = (job.selection?.parent ?? job.id).uuidString.lowercased()
        let slot = job.selection?.choice.pick ?? index
        let ext = job.shots[index].original.fileExtension
        return directory.appendingPathComponent("\(id)-\(slot).\(ext)")
    }

    func hasLocalRAW(_ job: PhotoJob) throws -> Bool {
        for i in job.shots.indices where job.shots[i].original.isRAW {
            if staged(job, i) != nil { return true }
            do {
                _ = try original(job, i).resourceValues(forKeys: [.isRegularFileKey])
                return true
            } catch CocoaError.fileReadNoSuchFile { continue }
        }
        return false
    }

    func staged(_ job: PhotoJob, _ index: Int) -> URL? {
        let url = original(job, index)
        let file = job.shots[index].original
        if file.isRAW, PreviousRAW(file.historyID) != nil {
            var digest: String?
            do {
                try query("SELECT sha256 FROM raw_content WHERE id=?", [file.historyID]) {
                    digest = String(cString: sqlite3_column_text($0, 0))
                }
            } catch { return nil }
            if let digest {
                guard file.fingerprint == nil || file.fingerprint?.sha256 == digest else { return nil }
                return verification.verified(url, file, digest)
            }
        }
        return validCopy(url, of: file) ? url : nil
    }

    private func validCopy(_ url: URL, of file: CameraFile) -> Bool {
        guard file.isRAW || file.isPhoneStill,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > 0 else { return false }
        return file.byteCount <= 0 || file.byteCount == Int64(size)
    }

    /// Only publish a complete, app-owned download. Never move a camera item.
    func stage(_ copy: URL, from scratch: URL, job: PhotoJob, index: Int) throws -> URL {
        let file = job.shots[index].original
        guard copy.isFileURL,
              copy.deletingLastPathComponent().standardizedFileURL.path == scratch.standardizedFileURL.path,
              validCopy(copy, of: file) else { throw USBError.incomplete(file.name) }
        let url = original(job, index)
        guard staged(job, index) == nil else { throw USBError.incomplete(file.name) }
        if PreviousRAW(file.id) != nil { try indexRAW(copy, file: file) }
        // A racing reader or temporarily inaccessible file is never permission
        // to replace an existing original. moveItem fails if the slot is taken.
        try FileManager.default.moveItem(at: copy, to: url)
        guard let verified = staged(job, index) else { throw USBError.incomplete(file.name) }
        return verified
    }

    // Camera custody outlives the queue,
    // remote cleanup, automatic picks, skips and review decisions. Never
    // synthesize missing slots from a pre-upgrade parent's remaining children.
    private func trackCamera(_ job: PhotoJob) throws {
        let parent = job.selection?.parent ?? job.id
        let batch = job.batch ?? parent
        for (i, shot) in job.shots.enumerated() where shot.original.isRAW {
            let file = shot.original
            let slot = job.selection?.choice.pick ?? i
            try query("""
                INSERT INTO camera_frames(parent,slot,batch,source,format,bytes,curation,edit)
                VALUES (?,?,?,?,?,?,?,nullif(?,''))
                ON CONFLICT(parent,slot) DO UPDATE SET edit=coalesce(edit,excluded.edit)
                WHERE batch=excluded.batch AND source=excluded.source AND format=excluded.format
                  AND bytes=excluded.bytes AND (edit IS NULL OR excluded.edit IS NULL OR edit=excluded.edit)
                """, [parent.uuidString, String(slot), batch.uuidString, file.historyID, file.fileExtension,
                      String(file.byteCount), job.selection == nil ? "pending" : "selected",
                      job.selection == nil ? "" : job.id.uuidString])
            guard sqlite3_changes(database) == 1 else { throw HistoryError() }
        }
    }

    // Record which result the phone actually received, separately from the
    // successful Photos callback. A manual check or sample preview proves no write.
    private func received(_ job: PhotoJob, index: Int, saved: Date? = nil) throws {
        guard job.shots.indices.contains(index) else { throw HistoryError() }
        guard job.shots[index].original.isRAW else { return }
        try trackCamera(job)
        try query("""
            UPDATE camera_frames SET curation='selected',edit=?,edition=nullif(?,''),
                exported=coalesce(exported,nullif(?,''))
            WHERE parent=? AND slot=? AND (edit IS NULL OR edit=?)
                AND (exported IS NULL OR edition IS CAST(nullif(?,'') AS INTEGER))
            """, [job.id.uuidString, job.resultEdition.map(String.init) ?? "",
                  saved.map { String($0.timeIntervalSince1970) } ?? "",
                  (job.selection?.parent ?? job.id).uuidString, String(job.selection?.choice.pick ?? index),
                  job.id.uuidString, job.resultEdition.map(String.init) ?? ""])
        guard sqlite3_changes(database) == 1 else { throw HistoryError() }
    }

    func checkpointExport(_ job: PhotoJob, index: Int) throws {
        guard job.saved, job.verified != true, let saved = job.savedAt else { throw HistoryError() }
        try transaction {
            guard let writing = try jobs("SELECT manifest FROM pending WHERE id=?", [job.id.uuidString.lowercased()]).first,
                  writing.issue?.kind == .interrupted, writing.batch == job.batch, writing.ids == job.ids,
                  writing.resultEdition == job.resultEdition, !writing.delivered else { throw HistoryError() }
            try received(job, index: index, saved: saved)
            try store(job)
        }
    }

    func cameraInventory(_ batch: UUID) throws -> CameraInventory {
        try loadCameraInventory(batch, verifyContents: true)
    }

    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    // Untrusted locations only. Estimate the page cost before reading any
    // original. The inspector must check SHA-256 before use and at dispatch.
    // Never use these paths for custody, selection or recovery.
    func evidenceCandidates(_ batch: UUID) throws -> CameraInventory {
        try loadCameraInventory(batch, verifyContents: false)
    }
    #endif

    private func loadCameraInventory(_ batch: UUID, verifyContents: Bool) throws -> CameraInventory {
        var expected = 0
        try query("SELECT sum(count) FROM import_facts WHERE batch=? AND kind='planned'", [batch.uuidString]) {
            expected = Int(sqlite3_column_int($0, 0))
        }
        var frames = [CameraInventory.Frame]()
        try query("""
            SELECT f.parent,f.slot,f.source,f.format,coalesce(r.bytes,f.bytes),f.curation,f.edit,f.edition,f.exported,r.sha256
            FROM camera_frames f LEFT JOIN raw_content r ON r.id=f.source
            JOIN import_files i ON i.batch=f.batch AND i.id=f.source
            WHERE f.batch=? ORDER BY f.parent,f.slot
            """, [batch.uuidString]) { row in
            func value(_ n: Int32) -> String? { sqlite3_column_text(row, n).map { String(cString: $0) } }
            guard let parent = value(0).flatMap(UUID.init(uuidString:)), let source = value(2),
                  let type = value(3), CameraFile.rawExtensions.contains(type),
                  let curation = value(5).flatMap(CameraInventory.Frame.Curation.init(rawValue:))
            else { throw HistoryError() }
            let slot = Int(sqlite3_column_int(row, 1))
            let url = directory.appendingPathComponent("\(parent.uuidString.lowercased())-\(slot).\(type)")
            let file = CameraFile(id: source, name: "source." + type, folder: "",
                                  byteCount: sqlite3_column_int64(row, 4), capturedAt: nil)
            let local: URL?
            if verifyContents, let hash = value(9) { local = verification.verified(url, file, hash) }
            else { local = validCopy(url, of: file) ? url : nil }
            frames.append(.init(parent: parent, slot: slot, source: source, bytes: file.byteCount,
                                sha256: value(9),
                                local: local, curation: curation,
                                edit: value(6).flatMap(UUID.init(uuidString:)), edition: value(7).flatMap(Int.init),
                                exported: sqlite3_column_type(row, 8) == SQLITE_NULL ? nil :
                                    Date(timeIntervalSince1970: sqlite3_column_double(row, 8))))
        }
        return CameraInventory(owner: owner, batch: batch, expected: expected, frames: frames)
    }

    private func releasePhoneInputs(_ job: PhotoJob, except kept: Set<Int> = []) {
        guard let batch = job.batch, job.shots.allSatisfy({ $0.original.isPhoneStill }) else { return }
        let folder = phoneDirectory(batch)
        for (index, shot) in job.shots.enumerated() {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(shot.original.name + ".preview"))
            if !kept.contains(index) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(shot.original.name))
            }
        }
    }

    private func jobs(_ sql: String, _ params: [String] = []) throws -> [PhotoJob] {
        var jobs = [PhotoJob]()
        try query(sql, params) { row in
            guard let bytes = sqlite3_column_blob(row, 0) else { throw HistoryError() }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
            jobs.append(try JSONDecoder().decode(PhotoJob.self, from: data))
        }
        return jobs
    }

    // Membership in current_import is the workload boundary. Rechecking the
    // same card adds no jobs. A reader joins any unfinished copies or receipts.
    private func beginIfIdle() throws {
        try query("DELETE FROM current_import WHERE NOT EXISTS (SELECT 1 FROM pending)")
    }

    private func include(_ job: PhotoJob) throws {
        try query("INSERT OR IGNORE INTO current_import(id,frames) VALUES (?,?)",
                  [job.id.uuidString.lowercased(), String(job.selection == nil ? job.shots.count : 0)])
    }

    func workload(edited: Set<UUID> = []) throws -> ImportWorkload {
        if !edited.isEmpty {
            try transaction {
                for id in edited { try markEdited(id) }
            }
        }
        var result = ImportWorkload()
        try query("SELECT id,frames,previews,done,received,automatic FROM current_import ORDER BY rowid") { row in
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else { throw HistoryError() }
            if result.id == nil { result.id = id }
            let frames = Int(sqlite3_column_int(row, 1))
            let done = Int(sqlite3_column_int(row, 3))
            if frames > 0 {
                result.frames += frames
                result.bursts += 1
                result.ranked += done
                result.previews += Int(sqlite3_column_int(row, 2))
            } else {
                result.edits += 1
                if done == 0 { result.outstanding.insert(id) }
            }
            result.received += Int(sqlite3_column_int(row, 4))
            result.automatic += Int(sqlite3_column_int(row, 5))
        }
        return result
    }

    func markPreviews(_ job: PhotoJob, sent: Int) throws {
        try query("UPDATE current_import SET previews=max(previews,min(frames,CAST(? AS INTEGER))) WHERE id=?",
                  [String(sent), job.id.uuidString.lowercased()])
    }

    func markEdited(_ id: UUID) throws {
        try query("UPDATE current_import SET done=1 WHERE id=? AND frames=0 AND done=0", [id.uuidString.lowercased()])
    }

    func markReceived(_ id: UUID) throws {
        try query("UPDATE current_import SET received=1 WHERE id=? AND received=0", [id.uuidString.lowercased()])
    }

    func enqueue(_ jobs: [PhotoJob], source: String? = nil, copied: Bool = false, phone: UUID? = nil,
                 reviewBatch: UUID? = nil) throws {
        guard !jobs.isEmpty else { return }
        try transaction {
            if let reviewBatch {
                let group = jobs.filter { $0.batch == reviewBatch }
                guard source != nil, phone == nil, !group.isEmpty, group.allSatisfy({
                    $0.copying == true && $0.part?.autoSaveTenths == 0 && $0.selection == nil &&
                    $0.shots.allSatisfy { $0.original.isRAW }
                }) else { throw HistoryError() }
                try query("INSERT INTO camera_selections VALUES (?,?,NULL)", [reviewBatch.uuidString, owner.uuidString])
            }
            if let phone {
                try query("UPDATE phone_inbox SET queued=1 WHERE id=? AND queued=0 AND muted=0", [phone.uuidString])
                guard sqlite3_changes(database) == 1 else { throw InboxError.incomplete }
            }
            try beginIfIdle()
            for job in jobs {
                try include(job)
                try store(job)
                if !copied { try trackCamera(job) }
                if let source, let batch = job.batch, job.selection == nil {
                    try query("INSERT OR IGNORE INTO import_batches VALUES (?, ?, ?)",
                              [batch.uuidString, String(Date().timeIntervalSince1970), source])
                    if let note = job.part?.focusNote {
                        try query("INSERT OR IGNORE INTO import_notes VALUES (?, ?)", [batch.uuidString, note])
                    }
                    try fact(job, kind: "planned", count: job.shots.count)
                    for shot in job.shots {
                        try query("INSERT OR IGNORE INTO import_files(batch,id,name,captured) VALUES (?,?,?,nullif(?,''))",
                                  [batch.uuidString, shot.original.historyID, shot.original.name,
                                   shot.date.map { String($0.timeIntervalSince1970) } ?? ""])
                    }
                }
                if copied && job.selection == nil { try fact(job, kind: "copied", count: job.shots.count) }
            }
        }
    }

    private func fact(_ job: PhotoJob, kind: String, count: Int) throws {
        guard let batch = job.batch else { return }
        try query("INSERT OR IGNORE INTO import_facts VALUES (?, ?, ?, ?)",
                  [job.id.uuidString, kind, batch.uuidString, String(count)])
    }

    /// Reopen only jobs still waiting for Photos access. Taking the snapshot
    /// and changing it in the same transaction prevents an older foreground
    /// wake from re-enqueuing a completed or already retried delivery.
    func retryPhotoSaves() throws -> Int {
        var changed = 0
        try transaction {
            for var job in try pending() where !job.delivered && job.issue?.needsAccess == true {
                job.issue = nil
                try store(job)
                changed += 1
            }
        }
        return changed
    }

    // A person checked Photos after an interrupted automatic save. Keep the
    // original job in the normal receipt queue, with no second PhotoKit write.
    func verifyAutomaticSave(_ id: UUID) throws {
        guard var job = try pending().first(where: { $0.id == id }),
              job.issue?.kind == .interrupted, job.started, !job.delivered else { throw HistoryError() }
        job.saved = true
        job.verified = true
        job.issue = nil
        try store(job)
    }

    // Recheck the displayed snapshot in this owner's database. Repeated taps
    // cannot claim a job that was reopened, skipped or moved to a save check.
    func queueRetries(group: UUID, ids: Set<UUID>, occurred: Date = Date()) throws -> Set<UUID> {
        var queued = [PhotoJob]()
        try transaction {
            for var job in try pending() where ids.contains(job.id) && job.retryGroup == group && job.canRetryTogether {
                job.issue = nil
                job.retryIntent = .pending
                try store(job)
                queued.append(job)
            }
        }
        for job in queued {
            let local = !job.started && job.selection == nil
            let attempt = diagnose(job.id, job.batch, .retry, .tap, local: local, occurred: occurred)
            diagnose(job.id, job.batch, .retry, .processing, local: local, attempt: attempt, occurred: occurred)
        }
        return Set(queued.map(\.id))
    }

    // Called at the transport boundary, after network, auth and diagnostics.
    func transitionRetry(_ id: UUID, to next: PhotoJob.RetryIntent) throws {
        try transaction {
            guard var job = try jobs("SELECT manifest FROM pending WHERE id=?", [id.uuidString.lowercased()]).first,
                  job.retryIntent == (next == .dispatching ? .pending : .dispatching),
                  job.issue == nil else { throw HistoryError() }
            if next == .dispatching { try Task.checkCancellation() }
            job.retryIntent = next
            try store(job)
        }
    }

    func issues() throws -> [PhotoIssue] {
        try pending().compactMap { job in
            guard let issue = job.issue else { return nil }
            return PhotoIssue(id: job.id, name: job.shots.first?.original.name ?? "Photo",
                              shots: job.shots.count, issue: issue, retryGroup: job.retryGroup,
                              canRetryTogether: job.canRetryTogether)
        }
    }

    func lastReceipt() throws -> ImportReceipt? {
        var batch: UUID?
        var date = Date()
        var source = ""
        var note: String?
        try query("SELECT b.id, started, source, note FROM import_batches b LEFT JOIN import_notes ON batch=b.id ORDER BY b.rowid DESC LIMIT 1") { row in
            batch = UUID(uuidString: String(cString: sqlite3_column_text(row, 0)))
            date = Date(timeIntervalSince1970: sqlite3_column_double(row, 1))
            source = String(cString: sqlite3_column_text(row, 2))
            note = sqlite3_column_text(row, 3).map { String(cString: $0) }
        }
        guard let batch else { return nil }
        var facts: [String: Int] = [:]
        try query("SELECT kind, SUM(count) FROM import_facts WHERE batch=? GROUP BY kind", [batch.uuidString]) { row in
            facts[String(cString: sqlite3_column_text(row, 0))] = Int(sqlite3_column_int64(row, 1))
        }
        let pending = try pending().filter { $0.batch == batch }
        var copied = facts["copied", default: 0]
        var completedCopies = Set<String>()
        try query("SELECT job FROM import_facts WHERE batch=? AND kind='copied'", [batch.uuidString]) { row in
            completedCopies.insert(String(cString: sqlite3_column_text(row, 0)))
        }
        for job in pending where job.copying == true && job.selection == nil &&
            !completedCopies.contains(job.id.uuidString) {
            copied += job.shots.indices.count(where: { staged(job, $0) != nil })
        }
        var locked = false
        try query("SELECT 1 FROM camera_selections WHERE batch=? AND plan IS NOT NULL", [batch.uuidString]) { _ in locked = true }
        let suggestions = locked ? [] : try jobs("SELECT manifest FROM suggestions").filter { $0.batch == batch }
        return ImportReceipt(batch: batch, focusNote: note, source: source, date: date, planned: facts["planned", default: 0],
                             copied: copied,
                             saved: facts["saved", default: 0] + pending.count(where: \.saved),
                             suggestions: suggestions.count, issues: pending.count(where: { $0.issue != nil }),
                             pending: pending.count(where: { $0.issue == nil }))
    }

    nonisolated func phoneDirectory(_ batch: UUID) -> URL {
        directory.appendingPathComponent("Inbox/" + batch.uuidString.lowercased(), isDirectory: true)
    }

    func beginInbox(_ batch: PhoneBatch, shared: Bool = false) throws {
        guard batch.owner == owner, (1...10_000).contains(batch.expected) else { throw InboxError.incomplete }
        try query("INSERT OR IGNORE INTO phone_inbox(id,created,expected,shared) VALUES (?,?,?,?)",
                  [batch.id.uuidString, String(batch.created), String(batch.expected), shared ? "1" : "0"])
    }

    func hasInbox(_ id: UUID) throws -> Bool {
        var found = false
        try query("SELECT 1 FROM phone_inbox WHERE id=? AND (queued=1 OR muted=1)", [id.uuidString]) { _ in found = true }
        return found
    }

    // No job reaches the uploader until every supplied still and its preview are
    // local. The batch flag and all transport parts commit in one transaction.
    func commitInbox(_ batch: PhoneBatch, images: [CameraFile]) throws {
        guard batch.owner == owner, batch.complete else { throw InboxError.incomplete }
        if try hasInbox(batch.id) { return }
        let jobs = try batch.jobs(for: images)
        for job in jobs {
            for i in job.shots.indices {
                guard let url = staged(job, i),
                      FileManager.default.fileExists(atPath: url.appendingPathExtension("preview").path)
                else { throw InboxError.incomplete }
            }
        }
        try enqueue(jobs, source: "Muffly Inbox", copied: true, phone: batch.id)
    }

    private func recordSave(_ job: PhotoJob, verified: Bool) throws {
        try fact(job, kind: "saved", count: 1)
        if verified { try fact(job, kind: "verified", count: 1) }
        else if job.originalCopy == true { try fact(job, kind: "unchanged", count: 1) }
        if !verified, let batch = job.batch, let shot = job.shots.first {
            try query("UPDATE import_files SET saved=coalesce(saved,?) WHERE batch=? AND id=?",
                      [String((job.savedAt ?? Date()).timeIntervalSince1970), batch.uuidString, shot.original.historyID])
        }
    }

    func inboxReceipts() throws -> [InboxReceipt] {
        var batches = [(UUID, Date, Int, Bool, Bool, Bool)]()
        try query("SELECT id,created,expected,queued,notified,shared FROM phone_inbox WHERE muted=0 ORDER BY created DESC") { row in
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else { throw HistoryError() }
            batches.append((id, Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                            Int(sqlite3_column_int64(row, 2)), sqlite3_column_int(row, 3) == 1,
                            sqlite3_column_int(row, 4) == 1, sqlite3_column_int(row, 5) == 1))
        }
        if batches.isEmpty { return [] }
        let outstanding = try pending()
        let review = try jobs("SELECT manifest FROM suggestions")
        let sync = try pendingReviews()
        return try batches.map { id, started, count, queued, notified, shared in
            var facts = [String: Int]()
            try query("SELECT kind,SUM(count) FROM import_facts WHERE batch=? GROUP BY kind", [id.uuidString]) { row in
                facts[String(cString: sqlite3_column_text(row, 0))] = Int(sqlite3_column_int64(row, 1))
            }
            let jobs = outstanding.filter { $0.batch == id }
            let requests = sync.filter { $0.batch == id }
            let verified = facts["verified", default: 0]
            return InboxReceipt(id: id, date: started, expected: count, copied: queued ? facts["copied", default: 0] : 0,
                stored: queued || shared || FileManager.default.fileExists(atPath: phoneDirectory(id).appendingPathComponent("manifest.json").path),
                pending: jobs.count, issues: jobs.count { $0.issue != nil }, skipped: facts["skipped", default: 0],
                suggestions: review.count { $0.batch == id }, syncing: requests.count,
                saved: facts["saved", default: 0] - verified, unchanged: facts["unchanged", default: 0],
                verified: verified, unresolvedKeeps: requests.count { $0.choice == .keep && !$0.confirmed },
                notified: notified)
        }
    }

    func keepOriginals(_ id: UUID) throws {
        // Only hide this local reminder. A queued batch keeps its files and decisions.
        try query("UPDATE phone_inbox SET muted=1 WHERE id=?", [id.uuidString])
        try query("SELECT 1 FROM phone_inbox WHERE id=? AND queued=0", [id.uuidString]) { _ in
            try? FileManager.default.removeItem(at: phoneDirectory(id))
        }
    }

    func takeInboxAlert(_ id: UUID) throws -> Bool {
        try query("UPDATE phone_inbox SET notified=1 WHERE id=? AND muted=0 AND queued=1 AND notified=0", [id.uuidString])
        return sqlite3_changes(database) == 1
    }

    func retryInboxAlert(_ id: UUID) throws {
        try query("UPDATE phone_inbox SET notified=0 WHERE id=?", [id.uuidString])
    }

    func workingBytes() -> Int64 {
        guard let items = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        return items.compactMap { item -> Int64? in
            guard let url = item as? URL, !url.lastPathComponent.hasPrefix("imports.sqlite"),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { return nil }
            return Int64(values.fileSize ?? 0)
        }.reduce(0, +)
    }

    // Cache a validated server result before awaiting permission to save to Photos.
    // The pending job retains ownership until it is acknowledged or skipped.
    // Never infer an edition for a pre-upgrade unversioned cache. Leave it
    // intact and fetch the requested version, including edition zero.
    nonisolated func deliveryURL(_ id: UUID, format: PhotoResultFormat = .jpeg, edition: Int = 0) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + "-delivery-\(edition)." + format.rawValue)
    }

    /// Replace a burst atomically. Only legacy rankings can create unedited options.
    func rank(_ job: PhotoJob, choices: [PhotoChoice], shortlist: Bool = false,
              singleAutoPerBurst: Bool = false, directed: Bool = false) throws -> [PhotoJob] {
        guard job.selection == nil, !job.saved, !choices.isEmpty,
              Set(choices.map(\.pick)).count == choices.count,
              Set(choices.map(\.job)).count == choices.count,
              choices.allSatisfy({ job.shots.indices.contains($0.pick) && $0.job != job.id &&
                  (shortlist ? ($0.score == nil && $0.auto == nil) : ($0.auto != nil && (1...10).contains($0.score ?? 0))) })
        else { throw PhotoServiceError.invalidResponse }

        let parent = directory.appendingPathComponent(job.id.uuidString.lowercased())
        let captured = String((job.shots.first?.date ?? Date()).timeIntervalSince1970)
        var keepers = [PhotoJob]()
        var copies = [URL]()
        do {
            try transaction {
                try trackCamera(job)
                try query("UPDATE camera_frames SET curation='omitted' WHERE parent=?", [job.id.uuidString])
                for (index, choice) in choices.enumerated() {
                    try query("UPDATE camera_frames SET curation='selected', edit=? WHERE parent=? AND slot=?",
                              [choice.job.uuidString, job.id.uuidString, String(choice.pick)])
                    let id = choice.job.uuidString.lowercased()
                    try query("SELECT id FROM pending WHERE id=? UNION ALL SELECT id FROM suggestions WHERE id=?",
                              [id, id]) { _ in throw PhotoServiceError.invalidResponse }
                    let frame = RankedFrame(parent: job.id, rank: index + 1, choice: choice,
                                            autoSaveTenths: directed ? job.part?.autoSaveTenths : nil)
                    var child = PhotoJob(id: choice.job, shots: [job.shots[choice.pick]], selection: frame, batch: job.batch)
                    if directed { child.directed = true }
                    else if shortlist && singleAutoPerBurst { child.singleAutoPerBurst = true }
                    if shortlist || choice.auto == true {
                        try include(child)
                        try store(child)
                        keepers.append(child)
                    } else {
                        let preview = previewURL(choice.job)
                        let source = parent.appendingPathComponent("\(choice.pick).jpg")
                        try Data(contentsOf: source).write(to: preview, options: .atomic)
                        copies.append(preview)
                        try query("INSERT INTO suggestions VALUES (?, ?, ?)", [id, captured], JSONEncoder().encode(child))
                    }
                }
                try record(job.ids)
                try deletePending(job)
                guard sqlite3_changes(database) == 1 else { throw HistoryError() }
            }
            releasePhoneInputs(job, except: Set(choices.map(\.pick)))
            return keepers
        } catch {
            for url in copies { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    // All shortlisted children are inserted atomically by rank(). The
    // journal is the arbiter: one durable decision survives interruptions,
    // retries and the winner's pending row being removed on acknowledgement.
    private func burstMembers(_ parent: UUID, suggestions: Bool = false) throws -> [PhotoJob] {
        let table = suggestions ? "suggestions" : "pending"
        return try jobs("SELECT manifest FROM " + table +
                        " WHERE lower(json_extract(CAST(manifest AS TEXT), '$.selection.parent'))=?",
                        [parent.uuidString.lowercased()])
    }

    private func existingBurstDecision(_ parent: UUID) throws -> BurstDecision? {
        var result: BurstDecision?
        try query("SELECT winner,rank_score FROM burst_decisions WHERE parent=?", [parent.uuidString.lowercased()]) { row in
            let winner = UUID(uuidString: String(cString: sqlite3_column_text(row, 0)))
            result = BurstDecision(winner: winner, rankScore: Int(sqlite3_column_int(row, 1)))
        }
        return result
    }

    /// Nil means other children can still yield a better automatic keeper.
    /// A decision whose winner is nil means none was worthy of autosave.
    func burstDecision(for job: PhotoJob) throws -> BurstDecision? {
        guard job.singleAutoPerBurst == true, let parent = job.selection?.parent,
              job.candidate?.decision == .save else { throw HistoryError() }
        if let existing = try existingBurstDecision(parent) { return existing }
        let members = try burstMembers(parent)
        guard members.contains(where: { $0.id == job.id }),
              members.allSatisfy({ $0.candidate != nil || $0.delivered || $0.issue != nil || $0.copying == true })
        else { return nil }
        let ranked = members.filter {
            $0.singleAutoPerBurst == true && $0.candidate?.decision == .save &&
                $0.issue == nil && $0.copying != true
        }.sorted { lhs, rhs in
            let a = lhs.candidate?.rankScore ?? 0, b = rhs.candidate?.rankScore ?? 0
            if a != b { return a > b }
            let x = lhs.selection?.rank ?? 0, y = rhs.selection?.rank ?? 0
            if x != y { return x < y }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let winner = ranked.first
        let decision = BurstDecision(winner: winner?.id, rankScore: winner?.candidate?.rankScore ?? 0)
        try query("INSERT INTO burst_decisions VALUES (?,?,?)",
                  [parent.uuidString.lowercased(), decision.winner?.uuidString.lowercased() ?? "", String(decision.rankScore)])
        return decision
    }

    private func winnerPreview(_ parent: UUID) -> URL {
        directory.appendingPathComponent(parent.uuidString.lowercased() + "-winner.jpg")
    }

    // Called only after PhotoKit's actual save and after the durable save
    // receipt. An unavailable/failed thumbnail must not repeat the Photos write.
    func cacheSavedWinner(_ job: PhotoJob, preview: Data) throws {
        guard job.saved, job.singleAutoPerBurst == true, let parent = job.selection?.parent,
              try existingBurstDecision(parent)?.winner == job.id else { return }
        try preview.write(to: winnerPreview(parent), options: .atomic)
    }

    func missingWinnerPreview(for job: PhotoJob) throws -> Bool {
        guard job.saved, job.singleAutoPerBurst == true, let parent = job.selection?.parent,
              try existingBurstDecision(parent)?.winner == job.id else { return false }
        return !FileManager.default.fileExists(atPath: winnerPreview(parent).path)
    }

    private func savedWinner(for job: PhotoJob) throws -> SavedBurstWinner? {
        guard job.singleAutoPerBurst == true, let parent = job.selection?.parent,
              let decision = try existingBurstDecision(parent), let winner = decision.winner, winner != job.id
        else { return nil }
        let preview = winnerPreview(parent)
        guard FileManager.default.fileExists(atPath: preview.path) else { return nil }
        return SavedBurstWinner(id: winner, preview: preview, rankScore: decision.rankScore)
    }

    private func pruneBurstReference(_ job: PhotoJob) throws {
        guard job.singleAutoPerBurst == true, let parent = job.selection?.parent,
              try burstMembers(parent).isEmpty, try burstMembers(parent, suggestions: true).isEmpty
        else { return }
        try query("DELETE FROM burst_decisions WHERE parent=?", [parent.uuidString.lowercased()])
        try? FileManager.default.removeItem(at: winnerPreview(parent))
    }

    /// Publish the validated edit, its review image and the pending delivery receipt together.
    func offer(_ job: PhotoJob, image: URL, preview: Data) throws {
        guard job.shortlisted, job.selection?.verdict?.decision == .review else { throw HistoryError() }
        let id = job.id.uuidString.lowercased()
        guard try jobs("SELECT manifest FROM pending WHERE id=?", [id]).first?.delivered == false,
              try jobs("SELECT manifest FROM suggestions WHERE id=?", [id]).isEmpty else { throw HistoryError() }
        let captured = String((job.shots[0].date ?? Date()).timeIntervalSince1970)
        let edit = editURL(job)
        let thumbnail = previewURL(job.id)
        do {
            try Data(contentsOf: image, options: .mappedIfSafe).write(to: edit, options: .atomic)
            try preview.write(to: thumbnail, options: .atomic)
            try transaction {
                try received(job, index: 0)
                try store(job)
                try query("INSERT INTO suggestions SELECT id, ?, manifest FROM pending WHERE id=?", [captured, id])
                if var request = try reviewRequest(job.id), request.batch == job.batch, request.state == .remote {
                    request.state = .queued
                    request.synced = false
                    try storeReview(request)
                } else if job.directed != true {
                    // Dot chooses whether to interrupt for a directed batch.
                    try query("INSERT INTO review_alerts VALUES (?)", [id])
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: edit)
            try? FileManager.default.removeItem(at: thumbnail)
            throw error
        }
    }

    func reviewRequest(_ id: UUID) throws -> ReviewRequest? {
        try requests("WHERE id=?", [id.uuidString.lowercased()]).first
    }

    func pendingReviews() throws -> [ReviewRequest] {
        try requests("WHERE json_extract(CAST(request AS TEXT),'$.synced')=0 ORDER BY rowid").filter { !$0.manualHold }
    }

    private func requests(_ clause: String, _ params: [String] = []) throws -> [ReviewRequest] {
        var result = [ReviewRequest]()
        try query("SELECT request FROM review_choices " + clause, params) { row in
            guard let bytes = sqlite3_column_blob(row, 0) else { throw HistoryError() }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
            result.append(try JSONDecoder().decode(ReviewRequest.self, from: data))
        }
        return result
    }

    private func storeReview(_ request: ReviewRequest) throws {
        try query("INSERT OR REPLACE INTO review_choices VALUES (?,?)",
                  [request.id.uuidString.lowercased()], JSONEncoder().encode(request))
    }

    /// Commit before asking Photos for permission or writing an asset.
    /// A custom screen can choose before the importing phone has the edit.
    @discardableResult
    func request(_ id: UUID, choice: ReviewChoice, batch: UUID? = nil) throws -> ReviewRequest {
        if let existing = try reviewRequest(id) {
            guard existing.choice == choice, batch == nil || existing.batch == batch else {
                throw PhotoServiceError.invalidResponse
            }
            return existing
        }
        let key = [id.uuidString.lowercased()]
        let local = try jobs("SELECT manifest FROM suggestions WHERE id=?", key).first
        if let local {
            guard local.selection?.verdict?.decision == .review,
                  batch == nil || (local.directed == true && local.batch == batch) else {
                throw PhotoServiceError.invalidResponse
            }
        } else if batch == nil { throw PhotoServiceError.invalidResponse }
        let request = ReviewRequest(id: id, batch: local?.directed == true ? local?.batch : batch,
                                    choice: choice, state: local == nil ? .remote : .queued)
        try transaction {
            guard try !requiresSelection(local?.batch ?? batch), try !protectedEdit(id),
                  try reviewRequest(id) == nil else { throw CameraSelection.Failure.protected }
            try storeReview(request)
            try query("DELETE FROM review_alerts WHERE id=?", key)
        }
        return request
    }

    func markWriting(_ id: UUID, writing: Bool, snapshot: URL? = nil) throws {
        try transaction {
            guard var request = try reviewRequest(id), request.state == (writing ? .queued : .writing),
                  request.choice == .keep else { throw HistoryError() }
            if writing { try authorizeWriting(request, snapshot: snapshot) }
            request.verified = nil
            request.state = writing ? .writing : .queued
            try storeReview(request)
        }
    }

    func acknowledge(_ request: ReviewRequest) throws {
        guard var current = try reviewRequest(request.id), current.state == request.state,
              current.choice == request.choice else { return } // Edit arrived during the RPC.
        current.synced = true
        let item = try jobs("SELECT manifest FROM suggestions WHERE id=?", [current.id.uuidString.lowercased()]).first
        try transaction {
            try storeReview(current)
            if current.state == .dismissed {
                if let item { try trackCamera(item) }
                try query("DELETE FROM suggestions WHERE id=?", [current.id.uuidString.lowercased()])
            }
        }
        if current.state == .dismissed {
            try? FileManager.default.removeItem(at: previewURL(current.id))
            if let item {
                releasePhoneInputs(item)
                try? FileManager.default.removeItem(at: editURL(item))
            }
        }
    }

    /// Apply a snapshot after a network wait. A Keep beats a pending
    /// dismissal in either direction, never a confirmed dismissal.
    @discardableResult
    func receiveRemoteChoice(_ id: UUID, choice: ReviewChoice) throws -> Bool {
        if try protectedEdit(id) { return false }
        guard let current = try reviewRequest(id) else {
            try request(id, choice: choice)
            return true
        }
        guard choice == .keep, current.choice == .dismiss, let batch = current.batch,
              current.state == .remote || (!current.synced && (current.state == .queued || current.state == .dismissed))
        else { return false }
        try storeReview(ReviewRequest(id: id, batch: batch, choice: .keep,
                                      state: current.state == .remote ? .remote : .queued))
        return true
    }

    func decide(_ id: UUID, keep: Bool, verified: Bool = false, exported: Bool = false) throws {
        let key = [id.uuidString.lowercased()]
        var dismissed: PhotoJob?
        var retainThumbnail = false
        try transaction {
            guard let job = try jobs("SELECT manifest FROM suggestions WHERE id=?", key).first else { return }
            let pending = try reviewRequest(id)
            if try requiresSelection(job.batch) {
                guard keep, exported != verified, pending?.state == .writing, let batch = job.batch,
                      pending?.selectionBatch == batch,
                      let selected = try selection(batch)?.entries.first(where: { $0.edit == id }),
                      selected.choice == .save, selected.edition == job.resultEdition else {
                    throw CameraSelection.Failure.protected
                }
                retainThumbnail = exported
                if verified, var request = pending {
                    // Add-only Photos cannot verify the interrupted write.
                    // Hold the edit and never synthesize a terminal receipt.
                    request.verified = true
                    try storeReview(request)
                    return
                }
            }
            if verified && (!keep || pending?.state != .writing) { throw HistoryError() }
            if exported {
                guard keep, job.delivered, !verified, pending?.state == .writing else { throw HistoryError() }
                try received(job, index: 0, saved: Date())
            } else {
                try trackCamera(job)
            }
            if var request = pending {
                guard request.choice == (keep ? .keep : .dismiss) else { throw HistoryError() }
                request.state = keep ? .saved : .dismissed
                if verified { request.verified = true }
                request.synced = job.directed != true
                try storeReview(request)
                // Retain the edit until the server accepts the dismissal.
                // A pending Keep from another screen must still be recoverable.
                if !keep && !request.synced { return }
            }
            if keep && !job.delivered {
                try beginIfIdle()
                try include(job)
                try query("INSERT OR IGNORE INTO pending SELECT id, manifest FROM suggestions WHERE id=?", key)
            } else {
                if keep { try recordSave(job, verified: verified) }
                dismissed = job
            }
            try query("DELETE FROM suggestions WHERE id=?", key)
            try query("DELETE FROM review_alerts WHERE id=?", key)
        }
        if dismissed == nil && (!keep || verified) { return }
        if let dismissed {
            releasePhoneInputs(dismissed)
            try? pruneBurstReference(dismissed)
        }
        if !retainThumbnail { try? FileManager.default.removeItem(at: previewURL(id)) }
        if let dismissed { try? FileManager.default.removeItem(at: editURL(dismissed)) }
    }

    /// All bursts and their edits share a batch. A second card cannot hold
    /// the first card's alert hostage. Older manifests form one unnamed batch.
    func takeReviewAlert() throws -> Bool {
        var ready = false
        try transaction {
            let alerts = try jobs("SELECT manifest FROM suggestions JOIN review_alerts USING(id)")
            guard !alerts.isEmpty else { return }
            let busy = Set(try pending().filter { $0.issue == nil && $0.copying != true }.map(\.batch))
            for job in alerts where !busy.contains(job.batch) {
                try query("DELETE FROM review_alerts WHERE id=?", [job.id.uuidString.lowercased()])
                if FileManager.default.fileExists(atPath: editURL(job).path) { ready = true }
            }
        }
        return ready
    }

    private func editURL(_ job: PhotoJob) -> URL {
        let ext = job.originalCopy == true ? job.shots[0].original.fileExtension : (job.resultFormat ?? .jpeg).rawValue
        return directory.appendingPathComponent(job.id.uuidString.lowercased() + "-edited." + ext)
    }

    private func previewURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".jpg")
    }

    func store(_ job: PhotoJob) throws {
        let data = try JSONEncoder().encode(job)
        try query("""
            INSERT INTO pending VALUES (?, ?)
            ON CONFLICT(id) DO UPDATE SET manifest=excluded.manifest
            """, [job.id.uuidString.lowercased()], data)
    }

    func remove(_ job: PhotoJob, discarded: Bool = false, rememberCopied: Bool = false) throws {
        try transaction {
            try trackCamera(job)
            if rememberCopied {
                // Skip may race an interrupted card copy. A never-published
                // slot must still be eligible on the next connection.
                for (index, shot) in job.shots.enumerated() where !shot.original.isRAW || staged(job, index) != nil {
                    try record(shot.ids)
                }
            }
            if discarded {
                if let selection = job.selection {
                    try query("UPDATE camera_frames SET curation='skipped' WHERE parent=? AND slot=? AND edit=?",
                              [selection.parent.uuidString, String(selection.choice.pick), job.id.uuidString])
                } else {
                    try query("UPDATE camera_frames SET curation='skipped' WHERE parent=? AND curation='pending'",
                              [job.id.uuidString])
                }
                try fact(job, kind: "skipped", count: job.shots.count)
                try query("DELETE FROM current_import WHERE id=?", [job.id.uuidString.lowercased()])
            }
            if job.saved {
                try recordSave(job, verified: job.verified == true)
                if job.verified != true {
                    try query("UPDATE current_import SET automatic=1 WHERE id=?", [job.id.uuidString.lowercased()])
                }
            }
            try deletePending(job)
            // A stale parent must never release slots already handed to children.
            guard sqlite3_changes(database) == 1 else { throw HistoryError() }
            if job.selection == nil && !job.saved {
                try query("UPDATE camera_frames SET curation='omitted' WHERE parent=? AND curation='pending'",
                          [job.id.uuidString])
            }
        }
        releasePhoneInputs(job)
        if let edition = job.resultEdition, let format = job.resultFormat {
            try? FileManager.default.removeItem(at: deliveryURL(job.id, format: format, edition: edition))
        }
        try? pruneBurstReference(job)
    }

    private func deletePending(_ job: PhotoJob) throws {
        try query("UPDATE current_import SET done=1,previews=frames WHERE id=?", [job.id.uuidString.lowercased()])
        try query("DELETE FROM pending WHERE id=?", [job.id.uuidString.lowercased()])
    }

    func record(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let values = Array(repeating: "(?)", count: ids.count).joined(separator: ",")
        try query("INSERT OR IGNORE INTO seen (id) VALUES " + values, ids)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try query("BEGIN IMMEDIATE")
        do {
            try body()
            try query("COMMIT")
        } catch {
            try? query("ROLLBACK")
            throw error
        }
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


#if DEBUG
// Only the intercepted custody trial uses this outbox. Opening a normal
// account does not install a table or mutate any historical import.
extension ImportHistory {
    private func observation(_ batch: UUID) throws -> RetainedObservation? {
        try query("CREATE TABLE IF NOT EXISTS retained_observations(batch TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        var result: RetainedObservation?
        try query("SELECT payload FROM retained_observations WHERE batch=?", [batch.uuidString]) { row in
            guard let bytes = sqlite3_column_blob(row, 0) else { throw HistoryError() }
            result = try JSONDecoder().decode(RetainedObservation.self,
                from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0))))
        }
        return result
    }

    func remember(_ snapshot: RetainedSnapshot) throws {
        guard snapshot.owner == owner else { throw HistoryError() }
        let next = RetainedObservation(snapshot)
        try transaction {
            // Never pin a contradictory reply over a surviving local callback.
            // A bad reply must leave the last good observation usable.
            let records = try retainedWrites(snapshot.batch)
            for (frame, record) in records {
                guard frame > 0, frame <= snapshot.frames.count, record.lock == snapshot.lock
                else { throw CameraSelection.Failure.conflict }
                let row = snapshot.frames[frame-1]
                guard record.identity == row.identity, row.decision == .save,
                      record.attempt == row.attempt || record.phase == .requesting,
                      row.write != .saved || (record.phase == .saved && record.receipt == row.receipt),
                      row.write != .failed || [.requesting,.failed].contains(record.phase)
                else { throw CameraSelection.Failure.conflict }
            }
            if let previous = try observation(snapshot.batch) {
                guard next.follows(previous) else { throw CameraSelection.Failure.conflict }
                if previous == next { return }
            }
            try query("INSERT OR REPLACE INTO retained_observations VALUES (?,?)",
                      [snapshot.batch.uuidString], try JSONEncoder().encode(next))
        }
    }

    // Reinstall recovery is separate from pending. No reconstructed row
    // may cause a legacy upload, write, skip or acknowledgement on launch.
    func recovered(_ plan: RetainedRecovery, only frame: Int? = nil) throws -> Set<Int> {
        guard plan.owner == owner, try !requiresSelection(plan.batch),
              try !pending().contains(where: { $0.batch == plan.batch }) else { throw HistoryError() }
        let key = plan.batch.uuidString
        try query("SELECT 1 FROM import_batches WHERE id=? UNION ALL SELECT 1 FROM camera_frames WHERE batch=?",
                  [key,key]) { _ in throw HistoryError() }
        guard try observation(plan.batch)?.originals == plan else { throw CameraSelection.Failure.conflict }
        var verified = Set<Int>()
        for slot in plan.slots where frame == nil || frame == slot.frame {
            try Task.checkCancellation()
            if verification.verified(slot.path(directory,batch:plan.batch), slot.file, slot.sha256) != nil {
                verified.insert(slot.frame)
            }
        }
        return verified
    }

    func publishRecovered(_ plan: RetainedRecovery, frame: Int, from file: URL, in scratch: URL) throws {
        guard owner == plan.owner, frame > 0, frame <= plan.slots.count else { throw HistoryError() }
        let slot = plan.slots[frame-1]
        guard slot.frame == frame, CameraFile.rawExtensions.contains(slot.format) else { throw HistoryError() }
        // The caller has reserved the entire manifest. This path is deterministic
        // across restarts. A crash after move needs no second pointer commit.
        let base = slot.path(directory, batch:plan.batch)
        guard RAWVerification.safeDirectory(directory), RAWVerification.safeDirectory(scratch), file.isFileURL,
              file.deletingLastPathComponent().standardizedFileURL.path == scratch.standardizedFileURL.path,
              try RAWFingerprint.read(file, file:slot.file).sha256 == slot.sha256
        else { throw CameraSelection.Failure.recover }
        if verification.verified(base, slot.file, slot.sha256) != nil { return }
        let copies = base.appendingPathExtension("repairs")
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        guard RAWVerification.safeDirectory(copies) else { throw HistoryError() }
        let target = copies.appendingPathComponent(UUID().uuidString).appendingPathExtension(slot.format)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at:file,to:target)
        guard verification.matches(target,slot.file,slot.sha256) else { throw HistoryError() }
    }

    func retainedWrite(_ batch: UUID, _ frame: Int) throws -> RetainedWrite? {
        try retainedWrites(batch, only: frame)[frame]
    }

    func retainedWrites(_ batch: UUID, only frame: Int? = nil) throws -> [Int:RetainedWrite] {
        try query("""
            CREATE TABLE IF NOT EXISTS retained_trial(
                batch TEXT, frame INTEGER, payload BLOB NOT NULL, PRIMARY KEY(batch,frame))
            """)
        var records = [Int:RetainedWrite]()
        let suffix = frame == nil ? "" : " AND frame=?"
        let args = [batch.uuidString] + (frame.map { [String($0)] } ?? [])
        try query("SELECT frame,payload FROM retained_trial WHERE batch=?" + suffix, args) { row in
            guard let bytes = sqlite3_column_blob(row, 1) else { throw HistoryError() }
            let entry = try JSONDecoder().decode(RetainedWrite.self,
                from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1))))
            guard entry.owner == owner, entry.batch == batch, entry.frame == sqlite3_column_int64(row, 0),
                  (entry.phase == .saved) == (entry.receipt != nil) else { throw HistoryError() }
            records[entry.frame] = entry
        }
        return records
    }

    func checkpointRetained(_ next: RetainedWrite, replacing prior: RetainedWrite?) throws {
        try transaction {
            guard next.owner == owner, try retainedWrite(next.batch, next.frame) == prior else { throw HistoryError() }
            try query("INSERT OR REPLACE INTO retained_trial VALUES (?,?,?)",
                      [next.batch.uuidString, String(next.frame)], try JSONEncoder().encode(next))
        }
    }
}
#endif

// MARK: - Final camera selection

extension ImportHistory {
    /// Presence protects a review-first batch from direct choices, including
    /// remote choices that arrive before the importing phone has the edit.
    func requiresSelection(_ batch: UUID?) throws -> Bool {
        guard let batch else { return false }
        var found = false
        try query("SELECT owner FROM camera_selections WHERE batch=?", [batch.uuidString]) { row in
            guard UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) == owner else { throw HistoryError() }
            found = true
        }
        return found
    }

    private func protectedEdit(_ edit: UUID) throws -> Bool {
        var found = false
        try query("""
            SELECT 1 FROM camera_frames JOIN camera_selections USING(batch) WHERE edit=?
            """, [edit.uuidString]) { _ in found = true }
        return found
    }

    func selection(_ batch: UUID) throws -> CameraSelection? {
        var result: CameraSelection?
        try query("SELECT plan,owner FROM camera_selections WHERE batch=? AND plan IS NOT NULL", [batch.uuidString]) { row in
            guard let bytes = sqlite3_column_blob(row, 0) else { throw HistoryError() }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
            let plan = try JSONDecoder().decode(CameraSelection.self, from: data)
            guard plan.owner == owner, plan.batch == batch,
                  UUID(uuidString: String(cString: sqlite3_column_text(row, 1))) == owner else { throw HistoryError() }
            result = plan
        }
        return result
    }

    // A declined edit is still part of the owner's final selection.
    func markUnedited(_ job: PhotoJob) throws {
        guard let frame = job.selection, try requiresSelection(job.batch) else { return }
        try query("""
            UPDATE camera_frames SET curation='omitted'
            WHERE parent=? AND slot=? AND edit=? AND exported IS NULL AND edition IS NULL
            """, [frame.parent.uuidString, String(frame.choice.pick), job.id.uuidString])
    }

    func selectionBatches() throws -> [CameraReview.Batch] {
        var rows = [CameraReview.Batch]()
        try query("""
            SELECT b.id,b.source,b.started,s.batch IS NOT NULL,s.plan IS NOT NULL
            FROM import_batches b LEFT JOIN camera_selections s ON b.id=s.batch
            WHERE EXISTS (SELECT 1 FROM camera_frames f WHERE f.batch=b.id)
            ORDER BY (s.batch IS NOT NULL AND s.plan IS NULL) DESC,b.started DESC
            """) { row in
            guard let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else { throw HistoryError() }
            rows.append(.init(owner: owner, id: id, name: String(cString: sqlite3_column_text(row, 1)),
                              date: Date(timeIntervalSince1970: sqlite3_column_double(row, 2)),
                              protected: sqlite3_column_int(row, 3) == 1, locked: sqlite3_column_int(row, 4) == 1))
        }
        return rows
    }

    private func editHash(_ job: PhotoJob) throws -> String {
        let url = editURL(job)
        let file = CameraFile(id: job.id.uuidString, name: url.lastPathComponent, folder: "", byteCount: 0, capturedAt: nil)
        return try RAWFingerprint.read(url, file: file).sha256
    }

    func cameraReview(_ batch: UUID) throws -> CameraReview {
        let inventory = try cameraInventory(batch)
        let plan = try selection(batch)
        let busy = try pending().contains { $0.batch == batch }
        if let plan, plan.entries.count != inventory.frames.count || plan.entries.count != inventory.expected {
            throw CameraSelection.Failure.stale
        }
        let items = try inventory.frames.enumerated().map { index, frame -> CameraReview.Item in
            try Task.checkCancellation()
            let entry = plan?.entries[index]
            guard entry?.matches(frame) != false else { throw CameraSelection.Failure.stale }
            let request = try frame.edit.flatMap { try reviewRequest($0) }
            let job = try frame.edit.flatMap { try jobs("SELECT manifest FROM suggestions WHERE id=?", [$0.uuidString.lowercased()]).first }
            let digest = job.flatMap { try? editHash($0) }
            let state: CameraReview.State
            if frame.local == nil || frame.sha256 == nil { state = .recover }
            else if busy || frame.curation == .pending { state = .unavailable }
            else if request?.verified == true { state = .manualCheck }
            else if request?.state == .writing { state = .checkPhotos }
            else if entry?.choice == .reject {
                state = request == nil && frame.exported == nil ? .rejected : .unavailable
            }
            else if frame.exported != nil && frame.edit != nil && frame.edition != nil {
                // A new lock-created save must have both checkpoints. A
                // historical automatic save can precede the review outbox.
                let matches = request?.choice == .keep && request?.state == .saved &&
                    (entry?.editDigest == nil || request?.selectionBatch == batch)
                let prior = request == nil && entry?.editDigest == nil
                state = matches || prior ? (entry == nil ? .alreadySaved : .saved) : .unavailable
            } else if frame.curation == .omitted || frame.curation == .skipped {
                state = request == nil && frame.exported == nil && entry == nil && job == nil &&
                    frame.edition == nil ? .originalOnly : .unavailable
            } else if let job, job.id == frame.edit, job.batch == batch, job.selection?.parent == frame.parent,
                      job.selection?.choice.pick == frame.slot, job.shots.first?.original.historyID == frame.source,
                      job.selection?.verdict?.decision == .review, job.resultEdition == frame.edition,
                      frame.edition != nil, let digest, frame.exported == nil {
                if let entry {
                    state = entry.editDigest == digest && request?.choice == .keep &&
                        request?.selectionBatch == batch && request?.state == .queued ?
                        .waiting : .unavailable
                } else { state = request == nil ? .choose : .unavailable }
            } else { state = .unavailable }
            let cached = directory.appendingPathComponent(frame.parent.uuidString.lowercased())
                .appendingPathComponent("\(frame.slot).jpg")
            let original = FileManager.default.fileExists(atPath: cached.path) ? cached : frame.local
            let saved = frame.exported == nil ? nil : frame.edit.map(previewURL)
            let preview = saved.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            return .init(frame: frame, editURL: job.map(editURL), previewURL: preview ?? original,
                         editDigest: digest, state: state, choice: entry?.choice,
                         needsSync: request?.confirmed == true && request?.synced == false,
                         originalPreview: frame.exported != nil && preview == nil)
        }
        return CameraReview(owner: owner, batch: batch, expected: inventory.expected, locked: plan != nil, items: items)
    }

    /// Publish the whole plan and its save outbox together. An exact replay
    /// never requeues a keep, even if Photos or the server has since replied.
    func lockSelection(_ plan: CameraSelection) throws {
        guard owner == plan.owner else { throw CameraSelection.Failure.stale }
        try transaction {
            try Task.checkCancellation()
            if let previous = try selection(plan.batch) {
                guard previous == plan else { throw CameraSelection.Failure.conflict }
                return
            }
            let current = try cameraReview(plan.batch)
            let choices = Dictionary(plan.entries.map { ($0.source, $0.choice) }, uniquingKeysWith: { a, _ in a })
            guard try current.proposal(choices) == plan else { throw CameraSelection.Failure.stale }
            try query("""
                INSERT INTO camera_selections VALUES (?,?,?)
                ON CONFLICT(batch) DO UPDATE SET plan=excluded.plan WHERE owner=excluded.owner AND plan IS NULL
                """, [plan.batch.uuidString, owner.uuidString], JSONEncoder().encode(plan))
            guard sqlite3_changes(database) == 1 else { throw HistoryError() }
            for (item, entry) in zip(current.items, plan.entries) {
                guard let edit = entry.edit else { continue }
                let id = edit.uuidString.lowercased()
                try query("DELETE FROM review_alerts WHERE id=?", [id])
                guard entry.choice == .save, item.frame.exported == nil else { continue }
                guard let job = try jobs("SELECT manifest FROM suggestions WHERE id=?", [id]).first,
                      try reviewRequest(edit) == nil else { throw CameraSelection.Failure.stale }
                try storeReview(ReviewRequest(id: edit, batch: job.directed == true ? plan.batch : nil,
                                              choice: .keep, state: .queued, selectionBatch: plan.batch))
            }
            try Task.checkCancellation()
        }
    }

    /// Never dispatch an unapproved edition, even after restoring the outbox
    /// in a new process. An interrupted write must first be checked by hand.
    private func authorizeWriting(_ request: ReviewRequest, snapshot: URL?) throws {
        let id = request.id
        guard let protected = request.selectionBatch else {
            guard snapshot == nil, try !protectedEdit(id) else { throw CameraSelection.Failure.protected }
            return
        }
        guard let job = try jobs("SELECT manifest FROM suggestions WHERE id=?", [id.uuidString.lowercased()]).first,
              let batch = job.batch, protected == batch, let plan = try selection(batch),
              let entry = plan.entries.first(where: { $0.edit == id }), entry.choice == .save,
              job.selection?.parent == entry.parent, job.selection?.choice.pick == entry.slot,
              job.id == id, job.shots.count == 1, let file = job.shots.first?.original, file.isRAW,
              file.historyID == entry.source, file.byteCount <= 0 || file.byteCount == entry.bytes,
              job.resultEdition == entry.edition, job.selection?.verdict?.decision == .review,
              let snapshot, let expected = entry.editDigest else { throw CameraSelection.Failure.stale }
        var valid = false
        try query("""
            SELECT 1 FROM camera_frames f JOIN raw_content r ON r.id=f.source
            WHERE f.batch=? AND f.parent=? AND f.slot=? AND f.source=? AND f.edit=?
              AND f.edition=? AND f.curation=? AND f.exported IS NULL AND r.sha256=? AND r.bytes=?
              AND f.format=? AND (f.bytes<=0 OR f.bytes=r.bytes)
            """, [batch.uuidString, entry.parent.uuidString, String(entry.slot), entry.source, id.uuidString,
                  entry.edition.map(String.init) ?? "", entry.curation, entry.digest, String(entry.bytes),
                  file.fileExtension]) { _ in valid = true }
        guard valid else { throw CameraSelection.Failure.stale }

        // Check actual custody at dispatch, including append-only repairs.
        // A fresh verifier deliberately ignores any earlier mount cache.
        var proof = RAWVerification()
        guard proof.verified(original(job, 0), file, entry.digest) != nil else {
            throw CameraSelection.Failure.recover
        }
        // Only PhotoKit receives this private copy. Hash the exact snapshot
        // after copying, so a replacement of the cached edit cannot race it.
        let source = editURL(job)
        guard snapshot.lastPathComponent == source.lastPathComponent else { throw CameraSelection.Failure.stale }
        try FileManager.default.copyItem(at: source, to: snapshot)
        let image = CameraFile(id: id.uuidString, name: source.lastPathComponent, folder: "", byteCount: 0, capturedAt: nil)
        guard proof.matches(snapshot, image, expected) else { throw CameraSelection.Failure.stale }
        try Task.checkCancellation()
    }
}
