import Foundation

/// An explicit, immutable selection on the importing phone. No outcome
/// authorizes deleting the original or clearing anything on a camera.
struct CameraSelection: Codable, Equatable, Sendable {
    enum Choice: String, Codable, Sendable { case save, reject }

    struct Entry: Codable, Equatable, Sendable {
        let parent: UUID
        let slot: Int
        let source: String
        let bytes: Int64
        let digest: String
        let curation: String
        let edit: UUID?
        let edition: Int?
        let editDigest: String?
        let choice: Choice

        func matches(_ frame: CameraInventory.Frame) -> Bool {
            frame.parent == parent && frame.slot == slot && frame.source == source &&
                frame.bytes == bytes && frame.sha256 == digest && frame.curation.rawValue == curation &&
                frame.edit == edit && frame.edition == edition
        }
    }

    let owner: UUID
    let batch: UUID
    let entries: [Entry]

    enum Failure: LocalizedError {
        case incomplete, stale, protected, conflict, recover, unexpectedResult

        var errorDescription: String? {
            switch self {
            case .incomplete: "Every original needs a verified copy and a decision. Check unfinished work first."
            case .stale: "This import changed. Reopen it and review the current edits."
            case .recover: "Reconnect the original card to restore the verified RAW before saving this edit."
            case .unexpectedResult: "The edit does not match this review-only import. Retry when the directed review is ready."
            case .protected: "Review and lock this import in Photos on the importing iPhone."
            case .conflict: "A different selection is already locked for this import."
            }
        }
    }
}

struct CameraReview: Sendable {
    struct Batch: Identifiable, Sendable {
        let owner, id: UUID
        let name: String
        let date: Date
        let protected, locked: Bool
    }

    enum State: Equatable, Sendable {
        case choose, originalOnly, alreadySaved, waiting, saved, rejected
        case recover, checkPhotos, manualCheck, unavailable

        var label: String {
            switch self {
            case .choose: "Edited"
            case .originalOnly: "No edit"
            case .alreadySaved: "Already saved"
            case .waiting: "Waiting for Photos"
            case .saved: "Saved to Photos"
            case .rejected: "Rejected · RAW retained"
            case .recover: "Reconnect the original card"
            case .checkPhotos: "Save interrupted · Check Photos"
            case .manualCheck: "Manually checked · No save receipt"
            case .unavailable: "Check unfinished work or missing proof"
            }
        }
    }

    struct Item: Identifiable, Sendable {
        let frame: CameraInventory.Frame
        let editURL: URL?
        let previewURL: URL?
        let editDigest: String?
        let state: State
        let choice: CameraSelection.Choice?
        let needsSync, originalPreview: Bool
        var id: String { frame.source }
        var status: String {
            if state == .saved || state == .alreadySaved {
                return state.label + (needsSync ? " · Sync pending" : "") + (originalPreview ? " · Original preview" : "")
            }
            guard let choice, state != .rejected else { return state.label }
            return (choice == .save ? "Keep · " : "Reject · ") + state.label
        }
        var name: String { PreviousRAW(frame.source)?.name ?? "Original \(frame.slot + 1)" }
        var canChoose: Bool { state == .choose || state == .originalOnly || state == .alreadySaved }
    }

    let owner: UUID
    let batch: UUID
    let expected: Int
    let locked: Bool
    let items: [Item]

    func proposal(_ choices: [String: CameraSelection.Choice]) throws -> CameraSelection {
        guard !locked, expected > 0, expected == items.count, choices.count == expected,
              Set(items.map(\.id)).count == expected else { throw CameraSelection.Failure.incomplete }
        let entries = try items.map { item -> CameraSelection.Entry in
            let frame = item.frame
            guard item.canChoose, let choice = choices[item.id], let digest = frame.sha256, frame.local != nil,
                  item.state != .alreadySaved || choice == .save,
                  item.state != .originalOnly || choice == .reject else { throw CameraSelection.Failure.incomplete }
            return .init(parent: frame.parent, slot: frame.slot, source: item.id, bytes: frame.bytes,
                         digest: digest, curation: frame.curation.rawValue, edit: frame.edit, edition: frame.edition,
                         editDigest: item.editDigest, choice: choice)
        }
        return CameraSelection(owner: owner, batch: batch, entries: entries)
    }
}
