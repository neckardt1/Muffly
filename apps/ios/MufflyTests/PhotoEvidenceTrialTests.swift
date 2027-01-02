#if DEBUG
import CryptoKit
import Foundation
import ImageIO
import os
import Testing
import UIKit
@testable import Muffly

// Intercept the entire ephemeral session, including unexpected destinations.
private final class EvidenceWire: URLProtocol, SyntheticEvidenceTransport, @unchecked Sendable {
    struct State: Sendable {
        var page: Data
        var sent = [Data]()
        var polls = 0
        var status = 0
        var permissions = [String]()
        var code = 200
        var transfer = false, uploaded = false
        var held: EvidenceWire?
        var ttl = 600
        var lose: String?
        var nonce = EvidenceWire.nonce
        var committed = false
    }
    static let nonce = UUID(), epoch = UUID()
    static let state = OSAllocatedUnfairLock(initialState: State(page: Data()))
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    static func releasePreview() {
        let held = state.withLock { state in
            defer { state.held = nil }
            if state.held != nil { state.uploaded = true }
            return state.held
        }
        held?.respond(200, Data("{}".utf8))
    }

    private func respond(_ code: Int, _ data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func startLoading() {
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.httpMethod == "POST", !request.allowsCellularAccess else { return respond(403, Data()) }
        if ["/rest/v1/rpc/photo_status", "/rest/v1/rpc/photo_begin_with_policy"].contains(request.url?.path ?? "") {
            let waiting = Self.state.withLock { state in
                state.status += 1
                return state.transfer && !state.uploaded
            }
            if waiting { return respond(200, Data(#"{"stage":"previews","missing":[0],"directed":true}"#.utf8)) }
            return respond(200, Data(#"{"stage":"selecting","missing":[],"directed":true,"waiting":"previews_ready"}"#.utf8))
        }
        if request.url?.path.hasSuffix("/preview/0.jpg") == true {
            Self.state.withLock { $0.held = self }
            return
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
            let nonce = Self.state.withLock { $0.nonce.uuidString }
            switch action {
            case "prepare": payload = ["nonce":nonce]
            case "approve" where json["p_nonce"] as? String == nonce:
                if code == 200 { Self.state.withLock { $0.committed = true } }
                payload = ["epoch":Self.epoch.uuidString, "ttl":Self.state.withLock { $0.ttl }]
            case "revoke" where json["p_nonce"] as? String == nonce:
                if code == 200 { Self.state.withLock { $0.committed = false } }
                payload = ["revoked":true]
            default: return respond(400,Data())
            }
            if Self.state.withLock({ $0.lose == action }) {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            return respond(code, (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }
        guard request.url?.path == "/rest/v1/rpc/photo_evidence_v1",
              json["p_epoch"] as? String == Self.epoch.uuidString else { return respond(403, Data()) }
        if json["p_reply"] == nil {
            let response = Self.state.withLock { s in
                s.polls += 1
                // photo_evidence_v1 returns no page after accepting a reply.
                return (s.code, s.sent.isEmpty ? s.page : Data("{}".utf8))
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

    @MainActor private final class TestCamera: CameraSource {
        let bytes: Data
        let file: CameraFile
        init(_ bytes: Data, _ file: CameraFile) { self.bytes = bytes; self.file = file }
        func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
            CameraCatalog(name: "Test camera", files: [file])
        }
        var beforeCopy: (() -> Void)?
        func rawDigest(_ file: CameraFile) async throws -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        func download(_ file: CameraFile, to directory: URL) async throws -> URL {
            beforeCopy?()
            try Task.checkCancellation()
            let url = directory.appendingPathComponent(file.name)
            try bytes.write(to: url)
            return url
        }
        func disconnect() {}
    }

    enum Scan: CaseIterable { case camera, restored, paused, reopened, queue }

    @Test(arguments: Scan.allCases)
    func foregroundOfferDuringTransfer(scan: Scan) async throws {
        let newImport = scan == .camera || scan == .restored
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), batch = UUID()
        let preview = BurstFixtures.jpeg(BurstFixtures.render(.focus, 0, 0))
        let data = BurstFixtures.embedded(preview)
        let file = CameraFile(id: "usb|synthetic|DCIM|test.arw|\(data.count)|10",
                              name: "test.arw", folder: "DCIM", byteCount: Int64(data.count), capturedAt: nil)
        if scan == .queue {
            let history = try ImportHistory(root: root, owner: owner)
            let job = PhotoJob(shots: [Shot(original: file, companion: nil)], started: true,
                               batch: batch, part: .init(index: 0, count: 1), directed: true)
            try await history.enqueue([job], source: "synthetic")
            let copy = root.appendingPathComponent(file.name)
            try data.write(to: copy)
            _ = try await history.stage(copy, from: root, job: job, index: 0)
            let folder = history.directory.appendingPathComponent(job.id.uuidString.lowercased())
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try preview.write(to: folder.appendingPathComponent("0.jpg"))
        }
        let wire = EvidenceWire.state
        wire.withLock { $0 = .init(page: Data("{}".utf8), transfer: true, ttl: 1) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EvidenceWire.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = SupabasePhotoService(userID: owner, session: session) { _ in "synthetic" }
        var model = ImportModel(service: client, root: root)
        defer { EvidenceWire.releasePreview(); model.stop() }
        let camera = TestCamera(data, file)
        let folder = ImportModel.Input.folder(root.appendingPathComponent("simulated-card"))
        switch scan {
        case .queue: await model.resumeSaved()
        case .camera: model.read(.camera, source: camera)
        case .restored: model.read(folder, restored: true, source: camera)
        case .paused, .reopened:
            // Interrupt after enqueue, before the first RAW has been staged.
            var interrupted = false
            camera.beforeCopy = { interrupted = model.pauseCameraIfNeeded() }
            model.read(folder, restored: true, source: camera)
            for _ in 0..<250 where !interrupted { try await Task.sleep(for: .milliseconds(10)) }
            camera.beforeCopy = nil
            try #require(interrupted)
            let history = try ImportHistory(root: root, owner: owner)
            let waiting = try await history.catalogState().interrupted
            try #require(waiting.count == 1)
            if scan == .reopened { model = ImportModel(service: client, root: root) }
            model.read(folder, restored: true, source: camera)
        }
        for _ in 0..<300 where wire.withLock({ $0.held == nil }) { try await Task.sleep(for: .milliseconds(15)) }
        try #require(wire.withLock { $0.held != nil })
        if newImport {
            for _ in 0..<100 where model.detailAccess?.phase != .allowed { try await Task.sleep(for: .milliseconds(10)) }
            let access = try #require(model.detailAccess)
            #expect(access.filename == file.name && access.phase == .allowed)
            #expect(wire.withLock { $0.permissions == ["prepare", "approve"] })
            for _ in 0..<150 where access.phase != .stopped { try await Task.sleep(for: .milliseconds(15)) }
            #expect(access.confirmedStop)
        } else {
            #expect(model.detailAccess == nil && wire.withLock { $0.permissions.isEmpty })
        }
        EvidenceWire.releasePreview()
        for _ in 0..<200 where wire.withLock({ $0.status < 2 }) { try await Task.sleep(for: .milliseconds(15)) }
        let expected = newImport ? ["prepare","approve","revoke"] : []
        #expect(wire.withLock { $0.uploaded && $0.status >= 2 && $0.polls == 0 && $0.permissions == expected })
        model.stop()
        for _ in 0..<100 where model.processing { try await Task.sleep(for: .milliseconds(15)) }
        #expect(!model.processing)
    }
    @Test func approvalOrWithdrawalReplyLost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), batch = UUID()
        let history = try ImportHistory(root: root, owner: owner)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EvidenceWire.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = SupabasePhotoService(userID: owner, session: session) { _ in "synthetic" }
        let pipeline = CameraImport(service: client, destination: nil, history: history)
        var current = false
        func control() -> PhotoDetailAccess {
            PhotoDetailAccess(batch: batch, filename: "test.arw", client: client, pipeline: pipeline, history: history) { current }
        }
        let wire = EvidenceWire.state
        wire.withLock { $0 = .init(page: Data("{}".utf8), lose: "approve") }
        let stopped = control()
        await stopped.stop()
        current = true
        await stopped.allow { true }
        #expect(stopped.phase == .stopped && !stopped.confirmedStop)
        current = false
        let closed = control()
        await closed.allow { true }
        current = true
        closed.windowClosed()
        await closed.allow { true }
        #expect(wire.withLock { $0.permissions.isEmpty })
        let expired = control()
        await expired.allow { false }
        #expect(expired.phase == .closed && wire.withLock { $0.permissions.isEmpty })
        let interrupted = control()
        await interrupted.allow { wire.withLock { $0.permissions.isEmpty } }
        #expect(interrupted.phase == .closed && wire.withLock { $0.permissions == ["prepare"] })
        wire.withLock { $0 = .init(page: Data()) }
        let late = control()
        await late.allow { wire.withLock { !$0.committed } }
        for _ in 0..<100 where late.phase != .stopped { try await Task.sleep(for: .milliseconds(10)) }
        #expect(late.confirmedStop && pipeline.evidenceTrial == nil)
        #expect(wire.withLock { !$0.committed && $0.permissions == ["prepare","approve","revoke"] })
        wire.withLock { $0 = .init(page: Data("{}".utf8), lose: "approve") }
        let access = control()
        await access.allow { true }
        #expect(access.phase == .retryStop && pipeline.evidenceTrial == nil)
        await access.allow { true }
        wire.withLock { $0.lose = "revoke" }
        await access.stop()
        #expect(access.phase == .retryStop)
        wire.withLock { $0.lose = nil }
        await access.stop()
        #expect(access.phase == .stopped)
        #expect(wire.withLock { $0.permissions == ["prepare", "approve", "revoke", "revoke"] })
        let next = control()
        await next.allow { true }
        let live = try #require(pipeline.evidenceTrial)
        #expect(next.phase == .allowed)
        wire.withLock { $0.lose = "revoke" }
        await next.stop()
        #expect(next.phase == .retryStop && live.retired)
        wire.withLock { $0.lose = nil }
        await next.stop()
        #expect(next.phase == .stopped && wire.withLock { $0.polls == 0 })
    }

    @Test func quickChecksExpireAndOnlyNewReceiptsRenewThem() {
        let start = ContinuousClock.now
        let first = UUID()
        var window = PhotoEvidenceTrial.PollWindow()
        func take(_ seconds: Int, _ request: UUID? = nil) -> Bool {
            window.take(acknowledged: request, now: start.advanced(by: .seconds(seconds)))
        }
        #expect(take(0))
        #expect(take(3))
        #expect(take(6))
        #expect(!take(7)) // burst limit even with shorter test ticks
        #expect(!take(37))
        #expect(take(67, first)) // active again after a slow poll
        #expect(!take(76, first)) // a replay cannot extend the deadline
        #expect(!take(106))
        for tick in 0..<4 { #expect(take(136 + tick * 3, UUID())) }
        #expect(!take(148, UUID()))
        #expect(!take(178, UUID()))
    }

    @Test func onlyInterceptedOrIsolatedEvidenceTransport() async throws {
        let plain = SupabasePhotoService(userID: UUID()) { _ in
            Issue.record("Requested a token for a disabled transport")
            throw CancellationError()
        }
        try #require(!plain.canExchangeEvidence)
        await #expect(throws: CancellationError.self) { _ = try await plain.prepareEvidence(batch: UUID()) }
    }

    @Test func onlyCanonicalRehearsalProjects() throws {
        let origin = "https://" + String(repeating: "a", count: 20) + ".supabase.co"
        let key = "sb_publishable_" + String(repeating: "x", count: 31)
        let owner = UUID()
        func projectFor(_ origin: String, _ key: String) -> PhotoProject.Rehearsal? {
            PhotoProject.Rehearsal(origin: origin, key: key, owner: owner)
        }
        let project = try #require(projectFor(origin, key))
        #expect(project.url.absoluteString == origin && project.key == key)
        #expect(project.origin(for: owner) == origin)
        #expect(project.origin(for: UUID()) == nil)
        for value in [origin + "/", origin + ".", origin + ":443", origin + "?foo", origin + "#id",
                      origin.uppercased(), origin + ".example", "http" + origin.dropFirst(5),
                      origin.replacingOccurrences(of: "://", with: "://user@")] {
            #expect(projectFor(value, key) == nil)
        }
        for value in ["", "invalid", key + " ", key + "\n", "sb_secret_" + String(key.suffix(31))] {
            #expect(projectFor(origin, value) == nil)
        }
        #if !MUFFLY_EVIDENCE_CANARY
        // A rotation must not silently invalidate either shipping exclusion.
        let shippingOriginBlocked = projectFor(PhotoProject.url.absoluteString, key) == nil
        let shippingKeyBlocked = projectFor(origin, PhotoProject.key) == nil
        #expect(shippingOriginBlocked && shippingKeyBlocked)
        #endif
    }

    @Test func unknownStopSurvivesUntilTheOriginalServerCanConfirm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), batch = UUID()
        let history = try ImportHistory(root: root, owner: owner)
        let journal = EvidenceStopJournal(history)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EvidenceWire.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var tokenCalls = 0
        let client = SupabasePhotoService(userID: owner, session: session) { _ in
            tokenCalls += 1
            return "synthetic"
        }
        let wire = EvidenceWire.state
        wire.withLock { $0 = .init(page: Data(), committed: true) }
        let foreign = SupabasePhotoService.EvidenceOffer(owner: owner, batch: batch, nonce: EvidenceWire.nonce,
                                                         origin: "https://other.invalid")
        try journal.remember(foreign)
        let model = ImportModel(service: client, root: root)
        await model.resumeSaved()
        let retry = try #require(model.detailAccess)
        await retry.stop()
        #expect(retry.phase == .retryStop && retry.stopIssue == .changedServer)
        await #expect(throws: CancellationError.self) { try await client.withdrawEvidence(foreign) }
        await #expect(throws: CancellationError.self) { _ = try await client.approveEvidence(foreign) { true } }
        #expect(try journal.pending() == foreign)

        let pending = SupabasePhotoService.EvidenceOffer(owner: owner, batch: batch, nonce: EvidenceWire.nonce,
                                                         origin: try #require(client.evidenceOrigin))
        let old = try JSONEncoder().encode(["owner":owner, "batch":batch, "nonce":pending.nonce])
        for data in [old, Data("broken".utf8)] {
            try data.write(to: journal.path, options: .atomic)
            let wake = ImportModel(service: client, root: root)
            await wake.resumeSaved()
            let control = try #require(wake.detailAccess)
            await control.allow { true }
            await control.stop()
            #expect(control.phase == .retryStop && control.stopIssue == .unreadable)
            #expect(throws: (any Error).self) { try journal.remember(pending) }
            #expect(try Data(contentsOf: journal.path) == data)
            #expect(tokenCalls == 0 && wire.withLock { $0.committed && $0.permissions.isEmpty })
            control.invalidate()
        }
        // Model a protected record becoming readable after an unlock.
        let restored = try #require(PhotoDetailAccess(recovering: journal, client: client))
        try JSONEncoder().encode(pending).write(to: journal.path, options: .atomic)
        await restored.stop()
        #expect(restored.phase == .stopped && wire.withLock { !$0.committed && $0.permissions == ["revoke"] })
        #expect(try journal.pending() == nil)
    }

    @Test func withdrawalSurvivesAccountAndQueueChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), batch = UUID()
        let history = try ImportHistory(root: root, owner: owner)
        let journal = EvidenceStopJournal(history)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EvidenceWire.self]
        let connection = URLSession(configuration: config)
        defer { connection.invalidateAndCancel() }
        let wire = EvidenceWire.state
        wire.withLock { $0 = .init(page: Data(), lose: "approve") }
        var duringApproval: (() -> Void)?
        let client = SupabasePhotoService(userID: owner, session: connection) { _ in
            if wire.withLock({ $0.permissions == ["prepare"] }) {
                let recorded = try journal.pending()?.nonce
                #expect(recorded == EvidenceWire.nonce)
                duringApproval?()
            }
            return "synthetic"
        }
        let pipeline = CameraImport(service: client, destination: nil, history: history)
        func control() -> PhotoDetailAccess {
            PhotoDetailAccess(batch: batch, filename: "test.arw", client: client,
                              pipeline: pipeline, history: history) { true }
        }
        let lost = control()
        await lost.allow { true }
        #expect(lost.phase == .retryStop && wire.withLock { $0.committed })
        lost.invalidate()
        let pending = try #require(try journal.pending())
        #expect(try JSONSerialization.jsonObject(with: Data(contentsOf: journal.path)) is [String: String])
        let other = SupabasePhotoService(userID: UUID(), session: connection) { _ in "synthetic" }
        let foreign = ImportModel(service: other, root: root)
        await foreign.resumeSaved()
        #expect(foreign.detailAccess == nil && wire.withLock { $0.permissions.count == 2 })
        #expect(try journal.pending() == pending)
        // No import remains. Sign back in with the right owner and lose
        // the first revoke acknowledgement, then retry on the next wake.
        let model = ImportModel(service: client, root: root)
        wire.withLock { $0.lose = "revoke" }
        await model.resumeSaved()
        for _ in 0..<100 where model.detailAccess?.phase != .retryStop { try await Task.sleep(for: .milliseconds(15)) }
        #expect(model.detailAccess?.phase == .retryStop && wire.withLock { !$0.committed })
        #expect(try journal.pending() == pending)
        #if targetEnvironment(simulator)
        // Run the actual sign-out callback on the dedicated signed-out
        // simulator. It clears the view and starts a new synthetic wake.
        model.accountChanged(openCamera: false)
        #expect(model.detailAccess == nil)
        #expect(try journal.pending() == pending)
        #endif
        wire.withLock { $0.lose = nil }
        await model.resumeSaved()
        for _ in 0..<100 where model.detailAccess?.phase != .stopped { try await Task.sleep(for: .milliseconds(15)) }
        #expect(model.detailAccess?.phase == .stopped && wire.withLock {
            $0.permissions == ["prepare", "approve", "revoke", "revoke"]
        })
        #expect(try journal.pending() == nil)
        let newer = SupabasePhotoService.EvidenceOffer(owner: owner, batch: batch, nonce: UUID(), origin: pending.origin)
        try journal.remember(newer)
        try journal.confirmed(pending)
        #expect(try journal.pending() == newer)
        #expect(throws: CancellationError.self) { try journal.remember(pending) }
        try journal.confirmed(newer)

        // Queue completion after preparing, just before sending approval.
        wire.withLock { $0 = .init(page: Data()) }
        let finishing = control()
        duringApproval = { finishing.finishImport() }
        await finishing.allow { true }
        duringApproval = nil
        for _ in 0..<100 where finishing.phase != .stopped { try await Task.sleep(for: .milliseconds(15)) }
        #expect(finishing.phase == .stopped && wire.withLock { $0.permissions == ["prepare", "revoke"] })
        #expect(try journal.pending() == nil)
        #expect(pipeline.evidenceTrial == nil)
    }

    #if targetEnvironment(simulator)
    // Explicit, signed-out process-death probe. The harness kills the test
    // host after the synthetic server commits and before the owner can retry.
    @Test func interruptedApprovalProbe() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["MUFFLY_RECOVERY_PROBE"], ["interrupt","resume"].contains(mode),
              let owner = env["MUFFLY_RECOVERY_OWNER"].flatMap(UUID.init(uuidString:)) else { return }
        let root = URL.applicationSupportDirectory.appendingPathComponent("fixture-" + owner.uuidString)
        let proof = root.appendingPathComponent("mock-server.json")
        let history = try ImportHistory(root: root, owner: owner)
        let journal = EvidenceStopJournal(history)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EvidenceWire.self]
        let connection = URLSession(configuration: config)
        defer { connection.invalidateAndCancel() }
        let wire = EvidenceWire.state
        let client = SupabasePhotoService(userID: owner, session: connection) { _ in "synthetic" }
        if mode == "interrupt" {
            wire.withLock { $0 = .init(page: Data(), lose: "approve") }
            let pipeline = CameraImport(service: client, destination: nil, history: history)
            let access = PhotoDetailAccess(batch: UUID(), filename: "synthetic.arw", client: client,
                                           pipeline: pipeline, history: history) { true }
            await access.allow { true }
            try #require(access.phase == .retryStop && wire.withLock { $0.committed })
            try JSONEncoder().encode(try #require(try journal.pending())).write(to: proof, options: .atomic)
            try await Task.sleep(for: .seconds(90))
            Issue.record("Harness did not terminate the test host")
        } else {
            let committed = try JSONDecoder().decode(SupabasePhotoService.EvidenceOffer.self, from: Data(contentsOf: proof))
            try #require(try journal.pending() == committed && committed.owner == owner)
            wire.withLock { $0 = .init(page: Data(), nonce: committed.nonce, committed: true) }
            let model = ImportModel(service: client, root: root)
            await model.resumeSaved()
            for _ in 0..<150 where model.detailAccess?.phase != .stopped { try await Task.sleep(for: .milliseconds(15)) }
            #expect(model.detailAccess?.phase == .stopped && wire.withLock { !$0.committed && $0.permissions == ["revoke"] })
            #expect(try journal.pending() == nil)
        }
    }
    #endif

    @Test func ownerCatalogAndStagedBytes() async throws {
        try await exercise()
    }

    @Test func boundedSparsePages() async throws {
        try await exercise(frames: 20, mib: 12)
        try await exercise(frames: 2, mib: 128)
        try await exercise(frames: 20, mib: 128)
    }

    #if !targetEnvironment(simulator)
    @Test func repeatedNativePagesOnDevice() async throws {
        let pages = ProcessInfo.processInfo.environment["MUFFLY_NATIVE_PAGES"].flatMap(Int.init) ?? 10
        try #require((1...120).contains(pages))
        try await exercise(frames: 6, nativePages: pages)
    }
    #endif

    private func exercise(frames: Int = 2, mib: Int = 0, nativePages: Int = 0) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), batch = UUID()
        let history = try ImportHistory(root: root, owner: owner)
        let processor = PhotoProcessor()
        let pair = (0..<2).map { BurstFixtures.embedded(BurstFixtures.jpeg(BurstFixtures.render(.focus, 0, $0))) }
        let large = nativePages > 0 ? autoreleasepool { BurstFixtures.large() } : Data()
        let bytes = (0..<frames).map { i -> Data in
            if nativePages == 0 { return pair[i % 2] }
            // Distinct primary-plane bytes, identical embedded image. This
            // exercises resource cost only, never comparative quality.
            var copy = large
            copy[copy.count-1] = UInt8(i)
            return copy
        }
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
            if mib == 0 && nativePages == 0 { Attachment.record(body, named: "synthetic-\(page.subject).json") }
            print("Evidence wire", page.subject, body.count, "bytes")
            return try #require(reply["items"] as? [[String: Any]])
        }
        var receipts = [UUID?]()
        func respond() async throws {
            var meter = ConfirmedUploads()
            let route = PhotoConnectivity.shared.revision, end = ProcessInfo.processInfo.systemUptime
            // Stress measures decode and hashing with no network evidence.
            // A simulated rate on a changing live route would invalidate a page.
            if nativePages == 0 {
                meter.received(5_000_000, start: end-2, end: end, startedOn: route, finishedOn: route)
            }
            try await trial.respond(client: client, batch: batch, history: history,
                                    processor: processor, measured: meter) { receipts.append($0) }
        }

        if nativePages > 0 {
            let info = ProcessInfo.processInfo
            let start = info.systemUptime, cpu = clock()
            var stats = rusage()
            getrusage(RUSAGE_SELF, &stats)
            let initialPeak = stats.ru_maxrss
            var low = os_proc_available_memory(), total = 0, worst = 0.0
            for round in 1...nativePages {
                let page = try prepare("texture", crops: true)
                let began = info.systemUptime, route = PhotoConnectivity.shared.revision
                do { try await respond() }
                catch {
                    print("Native interruption", round, info.systemUptime - began,
                          "foreground", UIApplication.shared.applicationState == .active,
                          "thermal", info.thermalState.rawValue, "low power", info.isLowPowerModeEnabled,
                          "available", os_proc_available_memory(), "route changed", route != PhotoConnectivity.shared.revision,
                          "retired", trial.retired, "sent", wire.withLock { !$0.sent.isEmpty })
                    throw error
                }
                let duration = info.systemUptime - began
                worst = max(worst, duration)
                let rows = try answer(page)
                try #require(rows.count == frames)
                #expect(rows.allSatisfy { $0["width"] as? Int == 6000 && $0["jpeg"] != nil })
                low = min(low, os_proc_available_memory())
                total += wire.withLock { $0.sent.first?.count ?? 0 }
                getrusage(RUSAGE_SELF, &stats)
                print("Native page", round, stats.ru_maxrss, info.thermalState.rawValue, duration)
            }
            let seconds = info.systemUptime - start
            print("Native repeated", frames * nativePages, "wall", seconds, "slowest", worst,
                  "CPU", Double(clock() - cpu) / Double(CLOCKS_PER_SEC), "bytes", total,
                  "peak before/after", initialPeak, stats.ru_maxrss, "available minimum", low)
            trial.retire()
            return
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
        #expect(wire.withLock { $0.status > 0 && $0.sent.count == 1 })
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
        #expect(receipts == [UUID(uuidString: score.request)])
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
        receipts.removeAll()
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

        #expect(receipts.isEmpty) // cancelled and failed calls never advance a handoff

        // A legacy server or an unavailable page makes no request for evidence.
        _ = try prepare("overview")
        wire.withLock { $0.page = Data("{}".utf8) }
        try await respond()
        #expect(calls == 1 && wire.withLock { $0.sent.isEmpty })
        #expect(!trial.retired)
        _ = try prepare("overview")
        wire.withLock { $0.page = Data(#"{"inactive":true}"#.utf8) }
        try await respond()
        #expect(trial.retired)
        await #expect(throws: CancellationError.self) { try await respond() }
        #expect(receipts == [nil, nil]) // empty and inactive, then no more after retirement
        trial = PhotoEvidenceTrial(grant: grant) { _,_ in true }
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
        _ = try prepare("overview")
        try await respond()
        #expect(await trial.cacheHits > 0)
        wire.withLock { $0.code = 503 }
        await #expect(throws: PhotoServiceError.self) { try await trial.revoke(client: client) }
        #expect(trial.retired)
        #expect(await trial.cacheHits == 0)
        wire.withLock { $0.code = 200 }
        try await client.withdrawEvidence(offer)
        #expect(wire.withLock { $0.permissions == ["revoke","revoke"] })
        let missingReply = try await client.prepareEvidence(batch: batch)
        wire.withLock { $0.code = 401 }
        await #expect(throws: SupabasePhotoService.ConsentError.self) {
            _ = try await client.approveEvidence(missingReply) { true }
        }
        #expect(wire.withLock { $0.permissions.suffix(2) == ["prepare","approve"] })
        wire.withLock { $0.code = 200 }
        try await client.withdrawEvidence(missingReply)
        let freshOffer = try await client.prepareEvidence(batch: batch)
        let renewed = try await client.approveEvidence(freshOffer) { active }
        let expiring = SupabasePhotoService.EvidenceGrant(offer: freshOffer, epoch: renewed.epoch,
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
        // The budget lookup is not a custody verdict. Bad bytes found
        // before processing must give the whole comparison an empty reply.
        _ = try prepare("overview")
        try await respond()
        let body = try #require(wire.withLock { $0.sent.first })
        let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let reply = try #require(envelope["p_reply"] as? [String: Any])
        #expect((reply["items"] as? [[String: Any]])?.isEmpty == true)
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
