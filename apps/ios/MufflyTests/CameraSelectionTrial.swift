import Foundation
@testable import Muffly

/// Synthetic selection protocol only. This file belongs to the test target.
/// It can record decisions in an isolated fixture. It cannot delete originals.
struct CameraSelectionTrial {
    enum Choice: String, Codable { case keep, reject }
    enum Outcome { case unlocked, recovery, waitingForSave, saved, rejected }
    enum Failure: Error { case incomplete, stale, conflict, interrupted }

    struct Decision: Codable, Equatable {
        let parent: UUID
        let slot: Int
        let digest: String
        let edit: UUID?
        let edition: Int?
        let choice: Choice
    }

    struct Lock: Codable, Equatable {
        let owner: UUID
        let batch: UUID
        let entries: [Decision]
    }

    let db: ImportHistory

    private func path(_ batch: UUID) -> URL {
        db.directory.appendingPathComponent(batch.uuidString + ".test-lock")
    }

    private func read(_ batch: UUID) throws -> Lock? {
        do { return try JSONDecoder().decode(Lock.self, from: Data(contentsOf: path(batch))) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func prepare(_ snapshot: CameraInventory, choices: [String: Choice]) throws -> Lock {
        guard db.owner == snapshot.owner, snapshot.complete, choices.count == snapshot.expected
        else { throw Failure.incomplete }
        let entries = try snapshot.frames.map { frame -> Decision in
            guard let choice = choices[frame.source], let digest = frame.sha256,
                  frame.curation != .pending, let local = frame.local,
                  choice == .reject || (frame.edit != nil && frame.edition != nil)
            else { throw Failure.incomplete }
            let file = CameraFile(id: frame.source, name: local.lastPathComponent, folder: "",
                                  byteCount: 0, capturedAt: nil)
            guard try RAWFingerprint.read(local, file: file).sha256 == digest else { throw Failure.stale }
            return Decision(parent: frame.parent, slot: frame.slot, digest: digest,
                            edit: frame.edit, edition: frame.edition, choice: choice)
        }
        return Lock(owner: snapshot.owner, batch: snapshot.batch, entries: entries)
    }

    /// Publish one complete plan without an overwrite window. Interruptions
    /// leave an unpublished file. A conflicting concurrent proposal loses.
    func commit(_ snapshot: CameraInventory, choices: [String: Choice], interrupt: Bool = false) async throws {
        let current = try await db.cameraInventory(snapshot.batch)
        let plan = try prepare(snapshot, choices: choices)
        if let prior = try read(snapshot.batch) {
            guard prior == plan, try prepare(current, choices: choices) == plan else { throw Failure.conflict }
            return
        }
        guard current == snapshot else { throw Failure.stale }
        let temp = db.directory.appendingPathComponent(UUID().uuidString + ".proposal")
        try JSONEncoder().encode(plan).write(to: temp)
        if interrupt { throw Failure.interrupted }
        defer { try? FileManager.default.removeItem(at: temp) }
        do { try FileManager.default.linkItem(at: temp, to: path(snapshot.batch)) }
        catch {
            guard try read(snapshot.batch) == plan else { throw Failure.conflict }
        }
    }

    func outcomes(_ batch: UUID) async throws -> [String: Outcome] {
        let inventory = try await db.cameraInventory(batch)
        guard inventory.complete else { throw Failure.incomplete }
        guard let locked = try read(batch) else {
            return Dictionary(uniqueKeysWithValues: inventory.frames.map { ($0.source, .unlocked) })
        }
        let choices = Dictionary(uniqueKeysWithValues: zip(inventory.frames, locked.entries).map { ($0.source, $1.choice) })
        guard try prepare(inventory, choices: choices) == locked else { throw Failure.stale }
        return Dictionary(uniqueKeysWithValues: zip(inventory.frames, locked.entries).map { frame, entry in
            let result: Outcome = entry.choice == .reject ? .rejected : frame.exported == nil ? .waitingForSave : .saved
            return (frame.source, result)
        })
    }

    /// Look up an actual reconnect digest across all known occurrences.
    /// Ambiguous, conflicting or incomplete history provides no clearance.
    func reconnect(_ digest: String) async throws -> Outcome {
        var result: Outcome?
        for batch in try await db.archive().batches where !batch.phone {
            let inventory = try await db.cameraInventory(batch.id)
            guard inventory.complete else { return .recovery }
            let matches = inventory.frames.filter { $0.sha256 == digest }
            if matches.isEmpty { continue }
            guard let decisions = try? await outcomes(batch.id) else { return .recovery }
            for match in matches {
                guard let current = decisions[match.source], result == nil || result == current else { return .recovery }
                result = current
            }
        }
        return result ?? .recovery
    }
}
