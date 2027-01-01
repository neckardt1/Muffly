import Foundation

/// One imported occurrence. A rerun can share the same content and still
/// have different decisions. The owner is the enclosing ImportHistory.
struct CameraInventory: Equatable, Sendable {
    struct Frame: Equatable, Sendable {
        enum Curation: String, Sendable { case pending, omitted, selected, skipped }
        let parent: UUID
        let slot: Int
        let source: String
        let sha256: String?
        let local: URL?
        let curation: Curation
        let edit: UUID?
        let edition: Int?
        let exported: Date?
    }

    let owner: UUID
    let batch: UUID
    let expected: Int
    let frames: [Frame]

    // A legacy batch might have lost frames before this journal existed.
    // Never derive a complete selection from the surviving children alone.
    var complete: Bool {
        expected > 0 && expected == frames.count && Set(frames.map(\.source)).count == expected &&
            frames.allSatisfy { $0.local != nil && $0.sha256 != nil }
    }
}
