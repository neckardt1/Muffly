#if DEBUG
import CryptoKit
import Foundation
import ImageIO
import os
import Testing
@testable import Muffly

// Intercept the entire ephemeral session, including unexpected destinations.
private final class EvidenceWire: URLProtocol {
    struct State: Sendable {
        var page: Data
        var sent = [Data]()
        var polls = 0
        var status = 0
        var permissions = [String]()
        var code = 200
    }
    static let nonce = UUID(), epoch = UUID()
    static let state = OSAllocatedUnfairLock(initialState: State(page: Data()))
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        func respond(_ code: Int, _ data: Data) {
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.httpMethod == "POST", !request.allowsCellularAccess else { return respond(403, Data()) }
        if request.url?.path == "/rest/v1/rpc/photo_status" {
            Self.state.withLock { $0.status += 1 }
            return respond(200, Data(#"{"stage":"selecting","missing":[],"directed":true,"waiting":"previews_ready"}"#.utf8))
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return respond(400, Data()) }
        if request.url?.path == "/rest/v1/rpc/photo_evidence_consent_v1",
           let action = json["p_action"] as? String {
            let code = Self.state.withLock { s in s.permissions.append(action); return s.code }
            let payload: [String: Any]
            switch action {
            case "prepare": payload = ["nonce":Self.nonce.uuidString]
            case "approve" where json["p_nonce"] as? String == Self.nonce.uuidString:
                payload = ["epoch":Self.epoch.uuidString, "ttl":600]
            case "revoke": payload = ["revoked":true]
            default: return respond(400,Data())
            }
            return respond(code, (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }
        guard request.url?.path == "/rest/v1/rpc/photo_evidence_v1",
              json["p_epoch"] as? String == Self.epoch.uuidString else { return respond(403, Data()) }
        if json["p_reply"] == nil {
            let response = Self.state.withLock { s in
                s.polls += 1
                return (s.code, s.page)
            }
            return respond(response.0, response.1)
        }
        let payload = body
        Self.state.withLock { $0.sent.append(payload) }
        respond(200, Data(#"{"accepted":true}"#.utf8))
    }
}

@MainActor @Suite(.serialized)
struct PhotoEvidenceTrialTests {
    typealias Page = PhotoEvidenceTrial.Page

    @Test func ownerCatalogAndStagedBytes() async throws {
        try await exercise()
    }

    @Test func boundedSparsePages() async throws {
        try await exercise(frames: 20, mib: 12)
        try await exercise(frames: 2, mib: 128)
        try await exercise(frames: 20, mib: 128)
    }

    private func exercise(frames: Int = 2, mib: Int = 0) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), batch = UUID()
        let history = try ImportHistory(root: root, owner: owner)
        let processor = PhotoProcessor()
        let pair = (0..<2).map { BurstFixtures.embedded(BurstFixtures.jpeg(BurstFixtures.render(.focus, 0, $0))) }
        let bytes = (0..<frames).map { pair[$0 % 2] }
        let length = bytes.map { mib == 0 ? $0.count : mib * 1024 * 1024 }
        let oversize = length.reduce(0,+) > PhotoEvidenceTrial.pageLimit
        let shots = bytes.indices.map { i in
            let file = CameraFile(id: "usb|synthetic|DCIM|frame\(i).arw|\(length[i])|10",
                                  name: "frame\(i).arw", folder: "DCIM", byteCount: Int64(length[i]), capturedAt: nil)
            return Shot(original: file, companion: nil)
        }
        let job = PhotoJob(shots: shots, started: true, batch: batch, part: .init(index: 0, count: 1), directed: true)
        try await history.enqueue([job], source: "synthetic")
        var saved = [URL](), hashes = [String]()
        for i in shots.indices {
            let copy = root.appendingPathComponent(shots[i].original.name)
            try bytes[i].write(to: copy)
            if mib != 0 {
                let padding = try FileHandle(forWritingTo: copy)
                try padding.truncate(atOffset: UInt64(length[i]))
                try padding.close()
            }
            let file = try await history.stage(copy, from: root, job: job, index: i)
            saved.append(file)
            let data = try await processor.preview(file)
            hashes.append(SHA256.hash(data: data).map { String(format: "%02x",$0) }.joined())
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EvidenceWire.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var calls = 0
        var onAuth: (() throws -> Void)?
        let client = SupabasePhotoService(userID: owner, session: session) { _ in
            calls += 1
            if calls == 2 { try onAuth?() }
            return "synthetic"
        }
        var active = true
        let wire = EvidenceWire.state
        wire.withLock { $0 = .init(page: Data()) }
        let offer = try await client.prepareEvidence(batch: batch)
        await #expect(throws: CancellationError.self) {
            _ = try await client.approveEvidence(offer) { false }
        }
        #expect(wire.withLock { $0.permissions == ["prepare"] })
        let grant = try await client.approveEvidence(offer) { active }
        #expect(grant.owner == owner && grant.batch == batch && grant.epoch == EvidenceWire.epoch)
        var trial = PhotoEvidenceTrial(grant: grant) { active && $0 == owner && $1 == batch }
        func prepare(_ subject: String, crops: Bool = false, mismatch: Bool = false) throws -> Page {
            calls = 0
            onAuth = nil
            let point = subject == "overview" ? nil : 5000
            let targets = shots.indices.map { i in
                Page.Target(parent: job.id.uuidString.lowercased(), slot: i, frame: i+1,
                            preview: mismatch ? hashes[0] : hashes[i], x: point, y: point)
            }
            let page = Page(version: 1, batch: batch.uuidString.lowercased(), catalog: UUID().uuidString.lowercased(),
                            request: UUID().uuidString.lowercased(), subject: subject, crops: crops, targets: targets)
            let response = try JSONEncoder().encode(["page":page])
            wire.withLock { $0 = .init(page: response) }
            return page
        }
        func answer(_ page: Page) throws -> [[String: Any]] {
            let body = try #require(wire.withLock { $0.sent.first })
            let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect((envelope["p_epoch"] as? String) == grant.epoch.uuidString)
            #expect((envelope["p_owner"] as? String) == owner.uuidString)
            #expect((envelope["p_batch"] as? String) == batch.uuidString)
            let reply = try #require(envelope["p_reply"] as? [String: Any])
            let echoed = try JSONSerialization.data(withJSONObject: try #require(reply["page"]))
            #expect(try JSONDecoder().decode(Page.self, from: echoed) == page)
            if mib == 0 { Attachment.record(body, named: "synthetic-\(page.subject).json") }
            print("Evidence wire", page.subject, body.count, "bytes")
            return try #require(reply["items"] as? [[String: Any]])
        }
        func respond() async throws {
            var meter = ConfirmedUploads()
            let route = PhotoConnectivity.shared.revision, end = ProcessInfo.processInfo.systemUptime
            meter.received(5_000_000, start: end-2, end: end, startedOn: route, finishedOn: route)
            try await trial.respond(client: client, batch: batch, history: history,
                                    processor: processor, measured: meter)
        }

        // Real foreground import loop, with a mock authenticated handoff.
        let page = try prepare("overview")
        let queue = CameraImport(service: client, destination: nil, history: history, pollInterval: .milliseconds(100))
        queue.evidenceTrial = trial
        let start = ContinuousClock.now
        let runner = Task { try await queue.run(source: nil) { _ in } }
        defer { runner.cancel() }
        for _ in 0..<100 {
            if wire.withLock({ !$0.sent.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(60))
        }
        runner.cancel()
        do { _ = try await runner.value } catch is CancellationError {}
        #expect(wire.withLock { $0.status > 0 })
        let rows = try answer(page)
        print("Sparse overview", frames, mib, start.duration(to: .now), rows.count)
        #expect(rows.count == (oversize ? 0 : frames))
        if frames > 2 { return }
        for row in rows {
            #expect(row["source"] as? String == "preview" && row["jpeg"] == nil && row["focus"] == nil)
            let number = try #require(row["frame"] as? Int)
            try #require(bytes.indices.contains(number-1))
            #expect(row["bytes"] as? Int == length[number-1])
        }
        let score = try prepare("face")
        try await respond()
        let focus = try answer(score)
        #expect(focus.count == 2)
        #expect(focus.allSatisfy { $0["jpeg"] == nil && $0["source"] as? String == "embedded" })
        let stamp = ContinuousClock.now
        let detail = try prepare("texture", crops: true)
        try await respond()
        let patches = try answer(detail)
        print("Sparse crops", frames, mib, stamp.duration(to: .now), patches.count)
        #expect(patches.count == 2)
        for row in patches {
            #expect(row["source"] as? String == "embedded" && row["orientation"] as? Int == 1)
            #expect(row["confirmedBps"] as? Int == 2_500_000 && row["width"] as? Int == 1920)
            let encoded = try #require(row["jpeg"] as? String)
            let data = try #require(Data(base64Encoded: encoded))
            for kind in [0xe0, 0xe1, 0xed, 0xfe] {
                #expect(data.range(of: Data([255,UInt8(kind)])) == nil)
            }
            let src = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let tile = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
            #expect(tile.width == 192 && tile.height == 192)
        }

        if mib != 0 { return }
        let hits = await trial.cacheHits
        #expect(hits >= 2)
        // A new inode with identical content must invalidate the cached image.
        try bytes[0].write(to: saved[0], options: .atomic)
        _ = try prepare("overview")
        try await respond()
        #expect(await trial.cacheHits == hits+1)
        // Reject an entire pair on a single preview mismatch.
        let stale = try prepare("eye", crops: true, mismatch: true)
        try await respond()
        #expect(try answer(stale).isEmpty)
        _ = try prepare("overview")
        onAuth = { active = false }
        await #expect(throws: CancellationError.self) { try await respond() }
        #expect(wire.withLock { $0.sent.isEmpty })
        #expect(trial.retired)
        #expect(await trial.cacheHits == 0)
        active = true
        await #expect(throws: CancellationError.self) { try await respond() }
        trial = PhotoEvidenceTrial(grant: grant) { $0 == owner && $1 == batch }
        _ = try prepare("overview")
        wire.withLock { $0.code = 401 }
        await #expect(throws: PhotoServiceError.self) { try await respond() }
        #expect(calls == 1 && wire.withLock { $0.sent.isEmpty })

        // A legacy server or an unavailable page makes no request for evidence.
        _ = try prepare("overview")
        wire.withLock { $0.page = Data("{}".utf8) }
        try await respond()
        #expect(calls == 1 && wire.withLock { $0.sent.isEmpty })
        let unauthorized = PhotoEvidenceTrial(grant: grant) { _,_ in false }
        await #expect(throws: CancellationError.self) {
            try await unauthorized.respond(client: client, batch: batch, history: history,
                                             processor: processor, measured: .init())
        }
        #expect(calls == 1)

        // Revocation clears the local cache immediately, even if delivery
        // fails. Preserve the error until the owner gets confirmation.
        _ = try prepare("overview")
        try await respond()
        try await respond()
        #expect(await trial.cacheHits > 0)
        wire.withLock { $0.code = 503 }
        await #expect(throws: PhotoServiceError.self) { try await trial.revoke(client: client) }
        #expect(trial.retired)
        #expect(await trial.cacheHits == 0)
        wire.withLock { $0.code = 200 }
        try await client.withdrawEvidence(batch: batch)
        #expect(wire.withLock { $0.permissions == ["revoke","revoke"] })
        let missingReply = try await client.prepareEvidence(batch: batch)
        wire.withLock { $0.code = 401 }
        await #expect(throws: SupabasePhotoService.ConsentError.self) {
            _ = try await client.approveEvidence(missingReply) { true }
        }
        #expect(wire.withLock { $0.permissions.suffix(2) == ["prepare","approve"] })
        wire.withLock { $0.code = 200 }
        try await client.withdrawEvidence(batch: batch)
        let freshOffer = try await client.prepareEvidence(batch: batch)
        let renewed = try await client.approveEvidence(freshOffer) { active }
        let expiring = SupabasePhotoService.EvidenceGrant(owner: owner, batch: batch, epoch: renewed.epoch,
                                                         until: .now.advanced(by: .milliseconds(25)))
        trial = PhotoEvidenceTrial(grant: expiring) { _,_ in true }
        try await Task.sleep(for: .milliseconds(100))
        #expect(trial.retired)
        trial = PhotoEvidenceTrial(grant: renewed) { _,_ in true }
        // Even a same-length replacement after measurement invalidates dispatch.
        _ = try prepare("texture", crops: true)
        onAuth = {
            var changed = bytes[0]
            changed[changed.count-1] ^= 1
            try changed.write(to: saved[0], options: .atomic)
        }
        await #expect(throws: CancellationError.self) { try await respond() }
        #expect(calls == 2 && wire.withLock { $0.sent.isEmpty })
        queue.evidenceTrial = trial
        queue.evidenceTrial = nil
        #expect(trial.retired)
        let inventory = try await history.cameraInventory(batch)
        try #require(inventory.frames.count == 2)
        #expect(inventory.frames.allSatisfy { $0.curation == .pending })
        // No edit or discard on a changed original. The retained slot needs recovery.
        #expect(inventory.frames[0].local == nil && inventory.frames[1].local != nil)
        #expect(!inventory.complete)
    }
}
#endif
