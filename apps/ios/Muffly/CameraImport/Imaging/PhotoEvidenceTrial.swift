#if DEBUG || MUFFLY_EVIDENCE_CANARY
import CryptoKit
import Foundation
import os
import UIKit

/// Dormant until explicitly injected with a live owner/batch authorization.
/// No background task, SQL credential, persistent queue or selection side effect.
@MainActor
final class PhotoEvidenceTrial {
    struct Page: Codable, Equatable, Sendable {
        struct Target: Codable, Equatable, Sendable {
            let parent: String
            let slot, frame: Int
            let preview: String // SHA256 of the exact stripped, upright JPEG
            let x, y: Int? // normalized ten-thousandths, top left
        }
        let version: Int
        let batch, catalog, request, subject: String
        let crops: Bool
        let targets: [Target]

        var overview: Bool { subject == "overview" }
        func valid(for batchID: UUID) -> Bool {
            guard version == 1, UUID(uuidString: batch) == batchID, UUID(uuidString: catalog) != nil,
                  UUID(uuidString: request) != nil, ["overview","eye","face","texture"].contains(subject),
                  (!overview || !crops), (overview ? 1...20 : 2...6).contains(targets.count),
                  Set(targets.map(\.frame)).count == targets.count else { return false }
            return targets.allSatisfy {
                guard $0.frame > 0, (0..<20).contains($0.slot), UUID(uuidString: $0.parent) != nil,
                      $0.preview.utf8.count == 64 else { return false }
                if overview { return $0.x == nil && $0.y == nil }
                return (0...10000).contains($0.x ?? -1) && (0...10000).contains($0.y ?? -1)
            }
        }
    }

    struct Item: Encodable {
        let frame, bytes: Int
        let source: String
        let orientation = 1 // normalized upright pixels, never an EXIF claim about the RAW
        let aesthetics, faceQuality: Float?
        let width, height, x, y, focus: Int?
        let jpeg: Data?
        let confirmedBps: Int?
    }
    // ImageIO can insert generic EXIF and IPTC segments even for a new
    // bitmap. Emit only the local encoder's baseline scan and coding tables.
    static func strip(_ jpeg: Data?) -> Data? {
        guard let jpeg, jpeg.count <= 65536 else { return nil }
        let b = [UInt8](jpeg)
        guard b.starts(with: [255,216]), b.suffix(2) == [255,217] else { return nil }
        var out = Data([255,216]), offset = 2
        var frame = false
        while offset + 4 <= b.count {
            guard b[offset] == 255 else { return nil }
            let kind = b[offset+1]
            let end = offset + 2 + Int(b[offset+2])*256 + Int(b[offset+3])
            guard end >= offset + 4, end <= b.count else { return nil }
            switch kind {
            case 0xe0...0xef, 0xfe: break
            case 0xc0, 0xdb, 0xc4, 0xdd:
                if kind == 0xc0 {
                    guard !frame, end == offset+19,
                          b[offset+4..<offset+10] == [8,0,192,0,192,3] else { return nil }
                    frame = true
                }
                out.append(contentsOf: b[offset..<end])
            case 0xda:
                guard frame else { return nil }
                out.append(contentsOf: b[offset...])
                return out
            default: return nil
            }
            offset = end
        }
        return nil
    }

    struct Answer: Encodable { let page: Page; let items: [Item] }
    struct Reply: Decodable { let page: Page?; let accepted, inactive: Bool? }

    // Use the existing import ticks. A new handoff or accepted page buys
    // at most three earlier checks, with eight in total per grant.
    struct PollWindow {
        private var until: ContinuousClock.Instant?
        private var burst = 0
        private var remaining = 8
        private var accepted = Set<UUID>()

        mutating func take(acknowledged request: UUID?, now: ContinuousClock.Instant = .now) -> Bool {
            guard remaining > 0 else { return false }
            let fresh = request.map { accepted.insert($0).inserted } ?? false
            if until == nil || fresh {
                until = now.advanced(by: .seconds(9))
                burst = 3
            }
            guard let until, now < until, burst > 0 else { return false }
            burst -= 1
            remaining -= 1
            return true
        }
    }

    private var polling = PollWindow()
    private let authorized: (UUID,UUID) -> Bool
    private var inspector = BurstInspector()
    private let grant: SupabasePhotoService.EvidenceGrant
    private var expiry: Task<Void,Never>?
    private(set) var retired = false
    var onRetire: (() -> Void)?
    var cacheHits: Int { get async { await inspector.previewHits } }
    private var busy = false
    private var deadline: ContinuousClock.Instant?
    private var idle: () -> Bool = { true }
    static let pageLimit: Int64 = 256 * 1024 * 1024
    private var work: Task<Void, Never>?

    init(grant: SupabasePhotoService.EvidenceGrant, authorized: @escaping (UUID,UUID) -> Bool) {
        self.grant = grant
        self.authorized = authorized
        expiry = Task { [weak self, until = grant.until] in
            do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
            self?.retire()
        }
    }

    deinit { expiry?.cancel() }

    // Disconnect the old actor synchronously. A suspended decode can finish
    // privately but cannot repopulate the current cache or send a reply.
    func retire() {
        guard !retired else { return }
        retired = true
        expiry?.cancel()
        work?.cancel()
        inspector = BurstInspector()
        onRetire?()
        onRetire = nil
    }

    func revoke(client: SupabasePhotoService) async throws {
        retire()
        guard client.userID == grant.owner else { throw CancellationError() }
        try await client.withdrawEvidence(grant.offer)
    }

    private var availableMemory: Int {
        let bytes = os_proc_available_memory()
        #if DEBUG && MUFFLY_EVIDENCE_CANARY && targetEnvironment(simulator)
        // iOS Simulator reports no per-process allowance. Only the isolated,
        // intercepted simulator rehearsal may budget against reclaimable Mac
        // memory. Keep 512 MiB in reserve and fail closed on a missing sample.
        if bytes == 0, PhotoProject.isolated == nil, grant.offer.origin == "https://synthetic.invalid" {
            let host = mach_host_self()
            defer { mach_port_deallocate(mach_task_self_, host) }
            var stats = vm_statistics64_data_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &stats) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics64(host, HOST_VM_INFO64, $0, &count)
                }
            }
            guard status == KERN_SUCCESS else { return 0 }
            let pages = Int(stats.free_count) + Int(stats.inactive_count)
            return max(0, pages * Int(getpagesize()) - 512 * 1024 * 1024)
        }
        #endif
        return bytes
    }

    private func check(_ owner: UUID, _ batch: UUID, detail: Bool) throws {
        try Task.checkCancellation()
        let info = ProcessInfo.processInfo
        guard !retired, grant.owner == owner, grant.batch == batch, grant.until > .now,
              authorized(owner,batch) else { retire(); throw CancellationError() }
        guard idle(), deadline.map({ .now < $0 }) ?? true,
              UIApplication.shared.applicationState == .active,
              !info.isLowPowerModeEnabled,
              [.nominal, .fair].contains(info.thermalState),
              availableMemory > (detail ? 900 : 128) * 1024 * 1024
        else { throw CancellationError() }
    }

    // A missing RPC, a slow network or an unavailable decoder must not delay
    // the existing poller. At most one foreground page per import at a time.
    func start(client: SupabasePhotoService, batch: UUID, history: ImportHistory,
               processor: PhotoProcessor, expedite: @escaping () -> Void, idle: @escaping () -> Bool) {
        guard !retired, batch == grant.batch, work == nil, idle() else { return }
        self.idle = idle
        work = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { work = nil; self.idle = { true } }
            try? await respond(client: client, batch: batch, history: history,
                               processor: processor, measured: client.usage.confirmed) { request in
                if self.polling.take(acknowledged: request) { expedite() }
            }
        }
    }

    func stop(batch: UUID? = nil) {
        if batch == nil || batch == grant.batch {
            work?.cancel()
            inspector = BurstInspector()
        }
    }

    /// The existing preview handoff can continue irrespective of trial support.
    func respond(client: SupabasePhotoService, batch: UUID, history: ImportHistory,
                 processor: PhotoProcessor, measured: ConfirmedUploads,
                 onPoll: (UUID?) -> Void = { _ in }) async throws {
        guard client.evidenceOrigin == grant.offer.origin else { retire(); throw CancellationError() }
        let owner = client.userID
        guard owner == history.owner else { retire(); throw CancellationError() }
        guard !busy else { return }
        busy = true
        var completed = false
        defer {
            busy = false
            deadline = nil
            if !completed { inspector = BurstInspector() }
        }
        try check(owner,batch,detail: false)
        let reply = try await client.evidence(batch: batch, epoch: grant.epoch, answer: nil) {
            try self.check(owner,batch,detail: false)
        }
        guard let page = reply.page, reply.inactive != true else {
            // One already-budgeted status check can pick up a shortlist
            // after withdrawal. Retirement prevents further detail polls.
            defer { if reply.inactive == true { retire() } }
            try check(owner,batch,detail: false)
            onPoll(nil)
            return
        }
        guard page.valid(for: batch),
              let catalog = UUID(uuidString: page.catalog) else { return }
        deadline = .now.advanced(by: .seconds(5))
        let inventory = try await history.evidenceCandidates(batch)
        let route = PhotoConnectivity.shared.revision
        let occurrences = page.targets.compactMap { target in
            UUID(uuidString: target.parent).map { CameraInventory.CandidateRequest.Occurrence(parent: $0, slot: target.slot) }
        }
        let request = CameraInventory.CandidateRequest(owner: owner, batch: batch, catalog: catalog, frames: occurrences)
        let cost = inventory.candidateCost(request, catalog: catalog, throughput: measured, route: route)
        // Bound both complete digest passes before any image work. Oversize
        // evidence pages abstain, leaving the actual candidate list untouched.
        let affordable = cost.map { $0.uploadBytes <= Self.pageLimit } == true
        var identities = [URL: BurstInspector.Identity]()
        var pairs = [(BurstEvidence, BurstEvidence.Scope?)]()
        var bindings = [CameraInventory.Frame]()
        var items = [Item]()
        let rate = measured.perSecond(route: route).flatMap { (1...1_000_000_000).contains($0) ? Int($0) : nil }
        for target in affordable ? page.targets : [] {
            await Task.yield()
            try check(owner,batch,detail: !page.overview)
            guard let parent = UUID(uuidString: target.parent),
                  let frame = inventory.frames.first(where: { $0.parent == parent && $0.slot == target.slot }),
                  !bindings.contains(frame), let url = frame.local, frame.curation == .pending,
                  let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  (1...RawParts.maximum).contains(count), Int64(count) == frame.bytes,
                  let stamp = BurstInspector.Identity(url) else { break }
            identities[url] = stamp
            let scope = BurstEvidence.Scope(owner: owner,batch: batch,parent: parent,catalog: catalog,
                                            slot: target.slot,frame: target.frame)
            let point = page.overview ? nil : CGPoint(x: Double(target.x!)/10000, y: Double(target.y!)/10000)
            // A companion, stale preview, changed orientation or different decode
            // must not silently supply pixels for a point on another image.
            let detail: BurstInspector.Detail = page.overview ? .overview : (page.crops ? .crop : .focus)
            guard let evidence = try await inspector.evidence(in: inventory, scope: scope, processor: processor,
                                                              point: point, detail: detail,
                                                              expectedPreview: target.preview),
                  let packet = evidence.packet(for: scope) else { break }
            let h = packet.hints
            guard page.overview || h.source == .embedded else { break }
            items.append(Item(frame: h.frame, bytes: count, source: page.overview ? "preview" : h.source.rawValue,
                              aesthetics: h.aesthetics, faceQuality: h.faceQuality,
                              width: h.width, height: h.height, x: h.x, y: h.y, focus: h.focus,
                              jpeg: page.crops ? Self.strip(packet.crop) : nil, confirmedBps: rate))
            bindings.append(frame)
            pairs.append((evidence,scope))
        }
        if items.count != page.targets.count || (!page.overview && !BurstEvidence.matched(pairs)) ||
            (page.crops && items.contains(where: { $0.jpeg == nil })) {
            // Abstain on the entire comparison. A partial set can change the apparent winner.
            items = []
            bindings = []
            identities = [:]
        }
        let checked = bindings, stamps = identities
        let result = try await client.evidence(batch: batch, epoch: grant.epoch, answer: Answer(page: page, items: items)) {
            try self.check(owner,batch,detail: !page.overview)
            let latest = try await history.evidenceCandidates(batch)
            guard latest.owner == owner && latest.batch == batch else { throw CancellationError() }
            for frame in checked {
                await Task.yield()
                try self.check(owner,batch,detail: !page.overview)
                try await self.inspector.revalidate(frame, in: latest)
            }
            let current = try await history.evidenceCandidates(batch)
            guard current.owner == owner, current.batch == batch, checked.allSatisfy(current.frames.contains),
                  stamps.allSatisfy({ BurstInspector.Identity($0.key) == $0.value }),
                  rate == nil || measured.perSecond(route: PhotoConnectivity.shared.revision) != nil
            else { throw CancellationError() }
            try self.check(owner,batch,detail: !page.overview)
        }
        guard result.accepted == true else { throw PhotoServiceError.invalidResponse }
        try check(owner,batch,detail: false)
        completed = true
        onPoll(UUID(uuidString: page.request))
    }
}

extension BurstInspector {
    func revalidate(_ frame: CameraInventory.Frame, in latest: CameraInventory) throws {
        try Task.checkCancellation()
        guard latest.frames.contains(frame), let url = frame.local, let digest = frame.sha256,
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...RawParts.maximum).contains(size) else { throw CancellationError() }
        let file = CameraFile(id: frame.source, name: url.lastPathComponent, folder: "",
                              byteCount: Int64(size), capturedAt: nil)
        guard try RAWFingerprint.read(url,file: file).sha256 == digest else { throw CancellationError() }
    }
}
#endif
