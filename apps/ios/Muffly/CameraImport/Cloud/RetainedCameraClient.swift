#if DEBUG
import CryptoKit
import Foundation
import Photos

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
        let review, result: String?
        let source: Source
        let decision: CameraSelection.Choice?
        let attempt, receipt: UUID?
        let write: State?
        let registered_complete: Bool

        enum CodingKeys: CodingKey {
            case frame, part, stage, format, preview, review, result, source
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
            guard let edit = id.edit else {
                guard id.edition == nil, id.result_sha256 == nil, source == .cardOnly, review == nil,
                      result == nil, decision != .save, phase != "ready" || [.ranked,.rejected].contains(stage)
                else { throw CameraSelection.Failure.stale }
                return
            }
            guard let edition = id.edition, edition >= 0 else { throw CameraSelection.Failure.stale }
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

    private func validateLocal(_ s: Snapshot, only index: Int? = nil) async throws {
        let inventory = try await history.cameraInventory(s.batch)
        guard owner == s.owner, inventory.expected == s.frames.count, inventory.frames.count == inventory.expected,
              try await history.requiresSelection(s.batch) else { throw Failure.recover }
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
    }

    /// Review is bounded to preview/review JPEGs, even if status names a full result.
    func review(_ s: Snapshot, frame: Int) async throws -> Data {
        try check()
        guard owner == s.owner, s.revision != nil, (1...s.frames.count).contains(frame) else { throw Failure.stale }
        let row = s.frames[frame-1]
        try row.validate(owner: owner, phase: s.phase, locked: s.lock != nil)
        let file = history.directory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        try await service.custodyThumbnail(row.review ?? row.preview, to: file)
        try check()
        return try Data(contentsOf: file)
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
                retryFailure: Bool = false) async throws -> Outcome {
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
            guard let prior, prior.attempt == row.attempt else { return .checkPhotos }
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
        try await validateLocal(s, only: frame)
        try await destination.prepare()
        try check()
        let file = history.directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension((result as NSString).pathExtension)
        defer { try? FileManager.default.removeItem(at: file) }
        try await service.download(path: result, to: file)
        try check()
        let data = try await Task.detached {
            let bytes = try Data(contentsOf: file)
            guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest
            else { throw Failure.unexpectedResult }
            return bytes
        }.value
        try check()
        guard let parent = try await history.pending().first(where: {
            $0.batch == batch && $0.id == row.identity.parent && $0.selection == nil
        }), parent.shots.indices.contains(row.identity.slot) else { throw Failure.recover }
        let shot = parent.shots[row.identity.slot]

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
        try await validateLocal(s, only: frame)
        let frozen = history.directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(file.pathExtension)
        try data.write(to: frozen, options: .withoutOverwriting)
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
