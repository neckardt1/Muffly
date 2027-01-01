import Foundation

/// One imported occurrence. A rerun can share the same content and still
/// have different decisions. The owner is the enclosing ImportHistory.
struct CameraInventory: Equatable, Sendable {
    struct Frame: Equatable, Sendable {
        enum Curation: String, Sendable { case pending, omitted, selected, skipped }
        let parent: UUID
        let slot: Int
        let source: String
        let bytes: Int64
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

    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    // Local preflight only. A source can recur across imports, accounts and
    // reruns. Bind a request to its occurrence and current editor catalog.
    struct CandidateRequest {
        struct Occurrence: Hashable {
            let parent: UUID
            let slot: Int
        }
        let owner, batch, catalog: UUID
        let frames: [Occurrence]
    }

    /// Check the entire editor request before sending a one-shot shortlist.
    /// No implicit trimming, ranking, final choices or network routing.
    struct CandidateCost {
        let originals: Int
        let uploadBytes: Int64
        let objects: Int
        let seconds: TimeInterval?

        enum Allowance {
            case measured(maxSeconds: TimeInterval)
            case explicit(maxBytes: Int64)
        }

        func fits(_ allowance: Allowance, availableRAWBytes: Int64, renderBudget: Int) -> Bool {
            guard uploadBytes <= availableRAWBytes, originals <= renderBudget else { return false }
            switch allowance {
            case .measured(let limit):
                guard let seconds, limit.isFinite else { return false }
                return seconds <= limit
            case .explicit(let bytes):
                return uploadBytes <= bytes
            }
        }
    }

    func candidateCost(_ request: CandidateRequest, catalog: UUID, throughput: ConfirmedUploads,
                       route: UInt, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> CandidateCost? {
        guard complete, owner == request.owner, batch == request.batch, catalog == request.catalog,
              frames.allSatisfy({ $0.curation == .pending }) else { return nil }
        var needed = Set(request.frames)
        guard !needed.isEmpty, needed.count == request.frames.count else { return nil }
        let candidates = frames.filter { needed.remove(.init(parent: $0.parent, slot: $0.slot)) != nil }
        guard needed.isEmpty else { return nil }
        var bytes: Int64 = 0
        var objects = 0
        for frame in candidates {
            guard (1...Int64(RawParts.maximum)).contains(frame.bytes) else { return nil }
            let size = Int(frame.bytes)
            bytes += frame.bytes
            objects += size <= RawParts.singleLimit ? 1 : (size + RawParts.chunk - 1) / RawParts.chunk
        }
        let duration = throughput.perSecond(route: route, at: now).map { Double(bytes) / $0 }
        return CandidateCost(originals: candidates.count, uploadBytes: bytes, objects: objects, seconds: duration)
    }
    #endif
}
