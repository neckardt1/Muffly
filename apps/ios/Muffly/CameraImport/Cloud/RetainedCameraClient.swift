#if DEBUG
import CryptoKit
import Foundation
import Photos
import UIKit

// A rehearsal may only use an intercepted session and an isolated owner journal.
// There is deliberately no registration from the normal import loop.
protocol SyntheticCustodyTransport {}

enum RetainedRPC: String {
    case begin = "begin_retained", history, retained, lock, export
}

struct RetainedSnapshot: Decodable, Sendable {
    enum Source: String, Decodable { case cardOnly = "card_only", upload, stored, recovery }
    enum State: String, Codable { case writing, uncertain, failed, saved }

    struct Identity: Codable, Equatable, Sendable {
        let parent: UUID
        let slot: Int
        let bytes: Int64
        let sha256: String
        let edit: UUID?
        let edition: Int?
        let result_sha256: String?

        // JSON null is significant for an omission. Foundation otherwise omits optional keys.
        var json: [String: Any] {
            ["parent": parent.uuidString.lowercased(), "slot": slot, "bytes": bytes, "sha256": sha256,
             "edit": edit?.uuidString.lowercased() as Any, "edition": edition as Any,
             "result_sha256": result_sha256 as Any]
        }
    }

    struct Frame: Decodable, Sendable {
        let identity: Identity
        let frame, part: Int
        let stage: PhotoStatus.Stage
        let format, preview: String
        let review, result, raw: String?
        let parts: [String]?
        let source: Source
        let decision: CameraSelection.Choice?
        let attempt, receipt: UUID?
        let write: State?
        let registered_complete: Bool

        enum CodingKeys: CodingKey {
            case frame, part, stage, format, preview, review, result, source, raw, parts
            case decision, attempt, receipt, write, registered_complete
        }

        init(from decoder: Decoder) throws {
            identity = try Identity(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            frame = try c.decode(Int.self, forKey: .frame)
            part = try c.decode(Int.self, forKey: .part)
            stage = try c.decode(PhotoStatus.Stage.self, forKey: .stage)
            format = try c.decode(String.self, forKey: .format)
            preview = try c.decode(String.self, forKey: .preview)
            review = try c.decode(String?.self, forKey: .review)
            result = try c.decode(String?.self, forKey: .result)
            raw = try c.decode(String?.self, forKey: .raw)
            parts = try c.decode([String]?.self, forKey: .parts)
            source = try c.decode(Source.self, forKey: .source)
            decision = try c.decode(CameraSelection.Choice?.self, forKey: .decision)
            attempt = try c.decode(UUID?.self, forKey: .attempt)
            receipt = try c.decode(UUID?.self, forKey: .receipt)
            write = try c.decode(State?.self, forKey: .write)
            registered_complete = try c.decode(Bool.self, forKey: .registered_complete)
        }

        func validate(owner: UUID, phase: String, locked: Bool) throws {
            let id = identity
            let root = owner.uuidString.lowercased() + "/"
            guard (0..<20).contains(id.slot), part >= 0, (1...Int64(RawParts.maximum)).contains(id.bytes),
                  id.sha256.wholeMatch(of: #/[a-f0-9]{64}/#) != nil, CameraFile.rawExtensions.contains(format),
                  preview == root + id.parent.uuidString.lowercased() + "/preview/\(id.slot).jpg",
                  (decision != nil) == locked, (attempt != nil) == (write != nil),
                  (write == .saved) == (receipt != nil), write == nil || decision == .save,
                  decision != .save || stage == .ready,
                  decision == .save || result == nil else { throw CameraSelection.Failure.stale }
            if source == .stored {
                _ = try RetainedDownload(self, owner: owner)
            } else if raw != nil || (source == .cardOnly && parts != nil) {
                throw CameraSelection.Failure.stale
            }
            guard let edit = id.edit else {
                guard id.edition == nil, id.result_sha256 == nil, source == .cardOnly, review == nil,
                      result == nil, decision != .save, phase != "ready" || [.ranked,.rejected].contains(stage)
                else { throw CameraSelection.Failure.stale }
                return
            }
            guard source != .cardOnly, let edition = id.edition, edition >= 0 else { throw CameraSelection.Failure.stale }
            let prefix = root + edit.uuidString.lowercased() + "/"
            let suffix = edition == 0 ? "" : "-\(edition)"
            if phase == "ready" {
                guard [.ready,.rejected].contains(stage),
                      id.result_sha256?.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
                      review == (stage == .ready ? prefix + "review" + suffix + ".jpg" : nil)
                else { throw CameraSelection.Failure.stale }
            } else if review != nil || result != nil { throw CameraSelection.Failure.stale }
            if let result {
                guard source == .stored, ["jpg","heic"].contains(where: {
                    result == prefix + "result" + suffix + "." + $0
                }) else { throw CameraSelection.Failure.stale }
            }
        }
    }

    let owner, batch: UUID
    let phase: String
    let revision, lock: UUID?
    let can_delete: Bool
    let frames: [Frame]
}

/// A recovered queue binds only the immutable original identities. Review,
/// lock and receipt state must always come from a fresh owner snapshot.
struct RetainedRecovery: Codable, Equatable, Sendable {
    struct Slot: Codable, Equatable, Sendable {
        let parent: UUID
        let part, slot, frame: Int
        let bytes: Int64
        let sha256, format: String

        var file: CameraFile {
            let id = "recovered-\(parent.uuidString)-\(slot)"
            return CameraFile(id: id, name: id + "." + format, folder: "", byteCount: bytes, capturedAt: nil)
        }

        func path(_ directory: URL, batch: UUID) -> URL {
            directory.appendingPathComponent("trial-\(batch.uuidString)-\(frame)-" + file.name)
        }
    }

    let owner, batch: UUID
    let slots: [Slot]

    init(_ s: RetainedSnapshot) {
        owner = s.owner
        batch = s.batch
        slots = s.frames.map {
            let id = $0.identity
            return Slot(parent: id.parent, part: $0.part, slot: id.slot, frame: $0.frame, bytes: id.bytes,
                        sha256: id.sha256, format: $0.format)
        }
    }
}

/// Remember facts already observed from the authenticated service, including
/// receipts from a different installation. An older reply may never reopen them.
struct RetainedObservation: Codable, Equatable {
    struct Decision: Codable, Equatable {
        let identity: RetainedSnapshot.Identity
        let choice: CameraSelection.Choice?
        let attempt, receipt: UUID?
        let state: RetainedSnapshot.State?

        func follows(_ prior: Decision) -> Bool {
            guard identity == prior.identity, choice == prior.choice else { return false }
            switch prior.state {
            case nil: return true
            case .saved: return self == prior
            case .writing: return attempt == prior.attempt
            case .uncertain: return attempt == prior.attempt && (state == .uncertain || state == .saved)
            case .failed: return self == prior || (attempt != nil && attempt != prior.attempt)
            }
        }
    }

    let originals: RetainedRecovery
    let lock, revision: UUID?
    let decisions: [Decision]

    init(_ s: RetainedSnapshot) {
        originals = RetainedRecovery(s)
        lock = s.lock
        revision = s.lock == nil ? nil : s.revision
        decisions = s.lock == nil ? [] : s.frames.map {
            Decision(identity: $0.identity, choice: $0.decision, attempt: $0.attempt, receipt: $0.receipt, state: $0.write)
        }
    }

    func follows(_ prior: Self) -> Bool {
        guard originals == prior.originals else { return false }
        guard let pinned = prior.lock else { return true }
        return lock == pinned && revision == prior.revision && decisions.count == prior.decisions.count &&
            zip(decisions, prior.decisions).allSatisfy { $0.follows($1) }
    }
}

// A nonce, the exact approved identity and callback evidence are one SQLite record.
// A failed CAS or unreadable journal cannot authorize an additional Photos call.
struct RetainedWrite: Codable, Equatable, Sendable {
    enum Phase: String, Codable { case requesting, writing, uncertain, failed, saved }
    let owner, batch, lock, attempt: UUID
    let frame: Int
    let identity: RetainedSnapshot.Identity
    var phase: Phase
    var receipt: UUID?
}

@MainActor
final class RetainedCameraClient {
    typealias Failure = CameraSelection.Failure
    typealias Snapshot = RetainedSnapshot
    enum Outcome: Equatable { case saved, failed, checkPhotos, rejected }

    // Keep one RAW or full-edit working set, including decode and PhotoKit.
    private static var transferring = false
    private let history: ImportHistory
    private let service: SupabasePhotoService
    private let active: @MainActor () -> Bool
    private var owner: UUID { history.owner }

    init(history: ImportHistory, service: SupabasePhotoService,
         active: @escaping @MainActor () -> Bool) throws {
        guard service.canRehearseCustody, service.userID == history.owner else { throw Failure.protected }
        self.history = history
        self.service = service
        self.active = active
    }

    private func check() throws {
        try Task.checkCancellation()
        guard active(), service.userID == owner else { throw Failure.protected }
    }

    private func call<T: Decodable>(_ method: RetainedRPC, batch: UUID? = nil, _ args: [String: Any] = [:]) async throws -> T {
        try check()
        var body = args
        body["p_owner"] = owner.uuidString.lowercased()
        body["p_batch"] = batch?.uuidString.lowercased()
        let data = try await service.custody(method, body: JSONSerialization.data(withJSONObject: body)) {
            try self.check()
        }
        try check()
        return try JSONDecoder().decode(T.self, from: data)
    }

    func register(_ batch: UUID) async throws {
        try check()
        let inventory = try await history.cameraInventory(batch)
        let jobs = try await history.pending().filter { $0.batch == batch }
            .sorted { ($0.part?.index ?? -1) < ($1.part?.index ?? -1) }
        guard try await history.requiresSelection(batch), inventory.complete, inventory.expected <= 10_000,
              try await history.selection(batch) == nil,
              jobs.flatMap(\.shots).count == inventory.expected else { throw Failure.incomplete }
        let groups = Dictionary(grouping: inventory.frames, by: \.parent)
        let parts: [[String: Any]] = try jobs.enumerated().map { index, job in
            guard !job.started, job.selection == nil, job.copying != true, job.part?.autoSaveTenths == 0,
                  job.part?.index == index, job.part?.count == jobs.count, (1...20).contains(job.shots.count),
                  job.part?.focusNote == jobs.first?.part?.focusNote,
                  let originals = groups[job.id], originals.count == job.shots.count else { throw Failure.incomplete }
            let frames: [[String: Any]] = try originals.enumerated().map { slot, row in
                let file = job.shots[slot].original
                guard file.isRAW, file.historyID == row.source, row.curation == .pending, row.slot == slot,
                      let digest = row.sha256, row.bytes == file.byteCount else { throw Failure.incomplete }
                return ["sha256": digest, "bytes": row.bytes, "format": file.fileExtension]
            }
            return ["job": job.id.uuidString.lowercased(), "frames": frames]
        }
        let result: UUID = try await call(.begin, batch: batch,
            ["p_parts": parts, "p_focus_note": jobs.first?.part?.focusNote as Any])
        guard result == batch else { throw Failure.stale }
    }

    func snapshot(_ batch: UUID) async throws -> Snapshot {
        let s: Snapshot = try await call(.retained, batch: batch)
        guard s.owner == owner, s.batch == batch, !s.can_delete, ["previews","edits","ready"].contains(s.phase),
              (s.phase == "ready") == (s.revision != nil), s.lock == nil || s.revision != nil,
              (1...10_000).contains(s.frames.count) else { throw Failure.stale }
        var parents = Set<UUID>(), edits = Set<UUID>()
        for (i, row) in s.frames.enumerated() {
            let id = row.identity
            if id.slot == 0 {
                guard row.part == parents.count, parents.insert(id.parent).inserted else { throw Failure.stale }
            } else {
                guard i > 0, row.part == s.frames[i-1].part, id.parent == s.frames[i-1].identity.parent,
                      id.slot == s.frames[i-1].identity.slot + 1 else { throw Failure.stale }
            }
            guard row.frame == i + 1, id.edit.map({ edits.insert($0).inserted }) ?? true else { throw Failure.stale }
            try row.validate(owner: owner, phase: s.phase, locked: s.lock != nil)
        }
        try await history.remember(s)
        try check()
        return s
    }

    struct Match {
        let batch: UUID
        let frame: Snapshot.Frame
    }

    /// One explicit mount pass. Hash each candidate once, page the owner's
    /// ledger in groups and read each matching import at most once. This has
    /// no monitor or timer. A rename and a fresh install both use the bytes.
    func reconnect(_ files: [CameraFile], on source: any CameraSource) async throws -> [String:[Match]] {
        struct Hit: Decodable { let batch: UUID }
        var ids = [String:[String]](), lengths = [String:Int64]()
        var seen = Set<String>()
        for file in files where file.isRAW {
            try check()
            guard seen.insert(file.id).inserted, file.byteCount > 0 else { throw Failure.incomplete }
            let digest = try await source.rawDigest(file)
            guard digest.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
                  lengths[digest] == nil || lengths[digest] == file.byteCount else { throw Failure.stale }
            ids[digest,default:[]].append(file.id)
            lengths[digest] = file.byteCount
        }
        let hashes = ids.keys.sorted()
        var batches = Set<UUID>()
        for start in stride(from: 0, to: hashes.count, by: 256) {
            let group = Array(hashes[start..<min(start + 256, hashes.count)])
            var cursor: String?
            while true {
                let page: [Hit] = try await call(.history, ["p_sha256":group, "p_after":cursor as Any])
                guard page.count <= 50 else { throw Failure.stale }
                for hit in page {
                    let next = hit.batch.uuidString.lowercased()
                    guard next > (cursor ?? "") else { throw Failure.stale }
                    batches.insert(hit.batch)
                    cursor = next
                }
                if page.count < 50 { break }
            }
        }
        var results = [String:[Match]]()
        for batch in batches {
            let s = try await snapshot(batch)
            var matched = false
            for frame in s.frames {
                let digest = frame.identity.sha256
                guard let names = ids[digest] else { continue }
                guard lengths[digest] == frame.identity.bytes else { throw Failure.stale }
                matched = true
                for name in names {
                    results[name,default:[]].append(Match(batch: batch, frame: frame))
                }
            }
            guard matched else { throw Failure.stale }
        }
        try check()
        return results
    }

    struct RecoveryItem {
        enum Next { case recover, processing, review, confirmSave, retry, checkPhotos, acknowledge, saved, rejected }
        let row: Snapshot.Frame
        let verified: Bool
        let next: Next
    }

    /// A fresh journal has no callback proof. A server reservation must never
    /// become another write just because the card now supplies the right bytes.
    func recoveryQueue(_ batch: UUID) async throws -> [RecoveryItem] {
        let s = try await snapshot(batch)
        let known = try await history.recovered(RetainedRecovery(s))
        let records = try await history.retainedWrites(batch)
        try check()
        return s.frames.map { row in
            let verified = known.contains(row.frame)
            let prior = records[row.frame]
            let next: RecoveryItem.Next
            if row.write == .saved { next = .saved }
            else if row.decision == .reject { next = .rejected }
            else if row.write == .writing || row.write == .uncertain {
                if let prior, prior.attempt == row.attempt,
                   prior.phase == .saved || (row.write == .writing && prior.phase == .failed) { next = .acknowledge }
                else { next = .checkPhotos }
            }
            else if !verified || row.source == .recovery { next = .recover }
            else if row.decision == nil { next = s.revision == nil ? .processing : .review }
            else if row.result == nil { next = .recover }
            else { next = row.write == .failed ? .retry : .confirmSave }
            return RecoveryItem(row: row, verified: verified, next: next)
        }
    }

    /// Deliberate per-frame opt-in only. A snapshot, receipt, replug or relaunch
    /// never starts a download. Recover a missing queue, never adopt a live job.
    func restoreStored(_ batch: UUID, frame: Int, capacity: (URL) -> Int64? = {
        try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }) async throws {
        try check()
        guard !Self.transferring else { throw Failure.protected }
        Self.transferring = true
        defer { Self.transferring = false }
        guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
        let free = capacity(history.directory)
        // Cancelling the operation also cancels its in-flight URLSession task.
        // A late callback after a return to the foreground cannot re-arm it.
        let operation = Task { try await self.downloadStored(batch, frame: frame, free: free) }
        let token = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                          object: nil, queue: nil) { _ in operation.cancel() }
        defer { NotificationCenter.default.removeObserver(token) }
        try await withTaskCancellationHandler {
            do { try await operation.value }
            catch where operation.isCancelled { throw CancellationError() }
        } onCancel: { operation.cancel() }
    }

    private func downloadStored(_ batch: UUID, frame: Int, free: Int64?) async throws {
        let s = try await snapshot(batch)
        guard (1...s.frames.count).contains(frame) else { throw Failure.stale }
        let plan = RetainedRecovery(s)
        if try await history.recovered(plan, only: frame).contains(frame) { return }
        let row = s.frames[frame - 1]
        let transfer = try RetainedDownload(row, owner: owner)
        let folder = plan.slots[frame - 1].path(history.directory, batch: batch).appendingPathExtension("incoming")
        try check()
        let copy = try await transfer.stage(in: folder, free: free) { index in
            try self.check()
            return try await self.service.custodyRAW(transfer, index: index) { try self.check() }
        }
        let current = try await snapshot(batch)
        guard RetainedRecovery(current) == plan,
              try RetainedDownload(current.frames[frame - 1], owner: owner) == transfer
        else { throw Failure.stale }
        try check()
        try await history.publishRecovered(plan, frame: frame, from: copy, in: folder)
        try check()
    }

    /// Explicit restoration accepts a previous reconnect pass as a hint only.
    /// The copied bytes must independently match the authenticated occurrence.
    func restore(_ batch: UUID, files: [CameraFile], matches: [String:[Match]], on source: any CameraSource,
                 capacity: (URL) -> Int64? = {
                     try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                         .volumeAvailableCapacityForImportantUsage
                 }) async throws {
        let s = try await snapshot(batch)
        let plan = RetainedRecovery(s)
        let have = try await history.recovered(plan)
        var candidates = [Int:CameraFile]()
        for file in files where file.isRAW {
            for hit in matches[file.id] ?? [] where hit.batch == batch && !have.contains(hit.frame.frame) {
                let n = hit.frame.frame
                guard n > 0, n <= plan.slots.count else { throw Failure.stale }
                let slot = plan.slots[n-1]
                let id = hit.frame.identity
                guard id.parent == slot.parent, id.slot == slot.slot, id.sha256 == slot.sha256,
                      id.bytes == slot.bytes, file.byteCount == slot.bytes, file.fileExtension == slot.format
                else { throw Failure.stale }
                if candidates[n] == nil { candidates[n] = file }
            }
        }
        var remaining = candidates.values.reduce(Int64(0)) { $0 + $1.byteCount }
        for n in candidates.keys.sorted() {
            try check()
            guard let file = candidates[n] else { throw Failure.stale }
            if let free = capacity(history.directory), remaining > free { throw ImportFailure.storage(remaining,free) }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:false)
            defer { try? FileManager.default.removeItem(at:scratch) }
            let copy = try await source.download(file, to:scratch)
            try check()
            try await history.publishRecovered(plan, frame:n, from:copy, in:scratch)
            remaining -= file.byteCount
        }
        try check()
    }

    @discardableResult
    private func validateLocal(_ s: Snapshot, only index: Int? = nil) async throws -> Shot? {
        guard owner == s.owner else { throw Failure.protected }
        if try await !history.requiresSelection(s.batch) {
            let plan = RetainedRecovery(s)
            let known = try await history.recovered(plan, only:index)
            for row in s.frames where index == nil || row.frame == index {
                guard known.contains(row.frame),
                      row.source == (row.identity.edit == nil ? .cardOnly : .stored)
                else { throw Failure.recover }
            }
            try check()
            guard let index, index > 0, index <= plan.slots.count else { return nil }
            return Shot(original:plan.slots[index-1].file, companion:nil)
        }
        let inventory = try await history.cameraInventory(s.batch)
        guard inventory.expected == s.frames.count, inventory.frames.count == inventory.expected
        else { throw Failure.recover }
        let groups = Dictionary(grouping: inventory.frames, by: \.parent)
        for row in s.frames where index == nil || row.frame == index {
            let id = row.identity
            guard let rows = groups[id.parent], rows.indices.contains(id.slot) else { throw Failure.recover }
            let local = rows[id.slot]
            guard local.slot == id.slot, local.local?.pathExtension == row.format,
                  local.bytes == id.bytes, local.sha256 == id.sha256, local.exported == nil,
                  row.source == (id.edit == nil ? .cardOnly : .stored) else { throw Failure.recover }
        }
        try check()
        guard let index, index > 0, index <= s.frames.count else { return nil }
        let id = s.frames[index-1].identity
        guard let parent = try await history.pending().first(where: {
            $0.batch == s.batch && $0.id == id.parent && $0.selection == nil
        }), parent.shots.indices.contains(id.slot),
              parent.shots[id.slot].original.historyID == groups[id.parent]?[id.slot].source
        else { throw Failure.recover }
        try check()
        return parent.shots[id.slot]
    }

    /// Review is bounded to preview/review JPEGs, even if status names a full result.
    func review(_ s: Snapshot, frame: Int) async throws -> Data {
        try check()
        guard owner == s.owner, s.revision != nil, (1...s.frames.count).contains(frame) else { throw Failure.stale }
        let row = s.frames[frame-1]
        try row.validate(owner: owner, phase: s.phase, locked: s.lock != nil)
        let data = try await service.custodyImage(row.review ?? row.preview, result: false) { try self.check() }
        try check()
        return data
    }

    func lock(_ reviewed: Snapshot, choices: [Int: CameraSelection.Choice]) async throws -> Snapshot {
        guard let revision = reviewed.revision, reviewed.lock == nil, choices.count == reviewed.frames.count
        else { throw Failure.incomplete }
        try await validateLocal(reviewed)
        let plan = try reviewed.frames.map { row -> [String: Any] in
            guard let choice = choices[row.frame], choice == .reject || row.review != nil
            else { throw Failure.incomplete }
            var decision = row.identity.json
            decision["decision"] = choice.rawValue
            return decision
        }
        let token: UUID = try await call(.lock, batch: reviewed.batch,
            ["p_revision": revision.uuidString.lowercased(), "p_decisions": plan])
        let current = try await snapshot(reviewed.batch)
        guard current.lock == token, current.revision == revision,
              current.frames.map(\.identity) == reviewed.frames.map(\.identity),
              current.frames.allSatisfy({ choices[$0.frame] == $0.decision }) else { throw Failure.conflict }
        return current
    }

    private struct Reply: Decodable {
        let attempt: UUID
        let dispatch: Bool
        let state: Snapshot.State
        let receipt: UUID?
    }

    private func event(_ row: RetainedWrite) async throws -> Reply {
        let reply: Reply = try await call(.export, batch: row.batch, [
            "p_lock": row.lock.uuidString.lowercased(), "p_frame": row.frame, "p_identity": row.identity.json,
            "p_attempt": row.attempt.uuidString.lowercased(),
            "p_action": row.phase == .requesting ? "start" : row.phase.rawValue,
            "p_receipt": row.receipt?.uuidString.lowercased() as Any])
        guard reply.attempt == row.attempt, row.receipt == reply.receipt,
              row.phase == .requesting ? reply.state == .writing :
                  (!reply.dispatch && reply.state.rawValue == row.phase.rawValue)
        else { throw Failure.conflict }
        return reply
    }

    /// Recovery always starts from server state. Replay callback proof without
    /// downloading or writing again, including after a sign-out during PhotoKit.
    func export(_ batch: UUID, frame: Int, to destination: any PhotoDestination,
                retryFailure: Bool = false, confirmingMissingReceipt confirmed: Snapshot? = nil) async throws -> Outcome {
        let s = try await snapshot(batch)
        guard let lock = s.lock, (1...s.frames.count).contains(frame) else { throw Failure.protected }
        let row = s.frames[frame-1]
        guard row.decision == .save else { return .rejected }
        let prior = try await history.retainedWrite(batch, frame)
        if let prior {
            guard prior.owner == owner, prior.lock == lock, prior.batch == batch,
                  prior.frame == frame, prior.identity == row.identity else { throw Failure.conflict }
        }
        if row.write == .saved {
            if let prior {
                guard prior.attempt == row.attempt, prior.phase == .saved, prior.receipt == row.receipt
                else { throw Failure.conflict }
            }
            return .saved
        }
        if row.write == .writing || row.write == .uncertain {
            guard let prior, prior.attempt == row.attempt,
                  row.write == .writing || prior.phase == .saved else { return .checkPhotos }
            switch prior.phase {
            case .saved, .failed, .uncertain:
                _ = try await event(prior)
                return prior.phase == .saved ? .saved : prior.phase == .failed ? .failed : .checkPhotos
            case .requesting, .writing: return .checkPhotos
            }
        }
        if row.write == .failed {
            guard retryFailure else { return .failed }
            guard prior == nil || prior?.phase == .requesting ||
                (prior?.phase == .failed && prior?.attempt == row.attempt) else { throw Failure.conflict }
        } else if let prior, prior.phase != .requesting { return .checkPhotos }

        guard let result = row.result, let digest = row.identity.result_sha256 else { throw Failure.recover }
        guard !Self.transferring else { throw Failure.protected }
        Self.transferring = true
        defer { Self.transferring = false }
        try await validateLocal(s, only: frame)
        // A new journal cannot tell "never written" from a server rollback
        // before first contact. Require explicit confirmation for this lock.
        // A reservation or uncertain write above cannot be overridden here.
        if row.write == nil, try await !history.requiresSelection(batch) {
            guard let confirmed else { return .checkPhotos }
            guard confirmed.owner == owner, confirmed.batch == batch, confirmed.lock == lock,
                  confirmed.revision == s.revision, confirmed.frames.count == s.frames.count,
                  confirmed.frames[frame - 1].identity == row.identity,
                  confirmed.frames[frame - 1].decision == .save, confirmed.frames[frame - 1].write == nil
            else { throw Failure.conflict }
        }
        try check()
        try await destination.prepare()
        try check()
        let bytes = try await service.custodyImage(result, result: true) { try self.check() }
        let suffix = (result as NSString).pathExtension
        try check()
        try await Task.detached {
            guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest
            else { throw Failure.unexpectedResult }
            try RetainedReply.validateEdit(bytes, suffix: suffix)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(suffix)
            try bytes.write(to: file, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: file) }
            try await PhotoProcessor().validateResult(file)
        }.value
        try check()

        var record = RetainedWrite(owner: owner, batch: batch, lock: lock, attempt: UUID(),
            frame: frame, identity: row.identity, phase: .requesting)
        if let prior, prior.phase == .requesting { record = prior }
        else { try await history.checkpointRetained(record, replacing: prior) }
        guard try await event(record).dispatch else { return .checkPhotos }
        var writing = record
        writing.phase = .writing
        try await history.checkpointRetained(writing, replacing: record)
        // If the source disappeared or the account changed while the server
        // was claiming the write, leave the reservation held for inspection.
        guard let shot = try await validateLocal(s, only: frame) else { throw Failure.recover }
        let frozen = history.directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
        try bytes.write(to: frozen, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: frozen) }
        try check()
        var callback = writing
        do {
            try await destination.save(frozen, shot: shot)
            callback.phase = .saved
            callback.receipt = UUID()
        } catch {
            let cause = error as NSError
            let denied = cause.domain == PHPhotosErrorDomain &&
                [PHPhotosError.Code.accessUserDenied, .notEnoughSpace].contains { $0.rawValue == cause.code }
            callback.phase = error is PhotoLibrary.AccessDenied || denied ? .failed : .uncertain
        }
        // Preserve a real successful callback in the original owner's journal
        // even if the account changed. The network event checks the session again.
        try await history.checkpointRetained(callback, replacing: writing)
        _ = try await event(callback)
        return callback.phase == .saved ? .saved : callback.phase == .failed ? .failed : .checkPhotos
    }
}
#endif
