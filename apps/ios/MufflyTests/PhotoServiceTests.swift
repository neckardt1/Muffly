import Foundation
import Testing
@testable import Muffly

private let owner = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
private let burst = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
private let keeper = "cccccccc-cccc-cccc-cccc-cccccccccccc"
private let suggestion = "dddddddd-dddd-dddd-dddd-dddddddddddd"
private let object = "\(owner)/\(burst)"
private let child = "\(owner)/\(keeper)"
private let heic = Data("synthetic HEIC transfer".utf8)
private let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])

@MainActor
struct PhotoServiceTests {
    let job = UUID(uuidString: burst)!

    private func service(allowCellular: @escaping @MainActor () -> Bool = { false },
                         wifiOrWired: @escaping @MainActor () -> Bool? = { nil },
                         token: @escaping @MainActor (Bool) -> String = { _ in "test" }) -> SupabasePhotoService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PhotoProtocol.self]
        return SupabasePhotoService(userID: UUID(uuidString: owner)!, session: URLSession(configuration: config),
                                    allowCellular: allowCellular, wifiOrWired: wifiOrWired, token: token)
    }

    @Test func diagnosticsRespectWiFiAndUseAnAuthenticatedTypedEnvelope() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var wifi = false
        let client = service(wifiOrWired: { wifi })
        let db = try ImportHistory(root: root, owner: client.userID)
        await db.diagnose(job, nil, .source, .noEligible, local: true)
        let events = try await db.diagnostics()
        await #expect(throws: URLError.self) { try await client.sendDiagnostics(events) }
        let trace = PhotoTrace(db, job, nil, .manifest, local: true)
        let waiting = Task { try await trace.run { try await client.begin(job: job, formats: ["arw","dng"]) } }
        for _ in 0..<100 {
            if try await db.diagnostics().last?.code == .waitingWifi { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await db.diagnostics().last?.code == .waitingWifi)
        wifi = true
        _ = try await waiting.value
        #expect(try await db.diagnostics().last?.http == 200)
        #expect(try await client.sendDiagnostics(events) == [.accepted])
    }

    @Test func matchesEditFormatAndEditionBeforeReplacingAnExistingFile() async throws {
        let client = service()
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: file) }
        try await client.download(path: "\(child)/result-2.heic", to: file)
        #expect(try Data(contentsOf: file) == heic)
        for name in ["result.heic", "result-0.heic", "result-01.heic", "result.heif", "../result.heic"] {
            await #expect(throws: PhotoServiceError.self) {
                try await client.download(path: "\(child)/\(name)", to: file)
            }
            #expect(try Data(contentsOf: file) == heic)
        }
        #expect(client.usage.completedEdits == 1)
    }

    @Test func sendsOnlyJobAndFormatsThenRefreshesExpiredSessionOnce() async throws {
        var calls = [Bool]()
        let client = service(token: { force in
            calls.append(force)
            return force ? "test" : "expired"
        })
        let status = try await client.begin(job: job, formats: ["arw", "dng"])
        #expect(calls == [false, true])
        #expect(status.stage == .previews)
        #expect(status.missing == [1])
        #expect(status.choices == [])
    }

    @Test func bindsNewPartsAndReviewHighlightsToTheirImportOnly() async throws {
        let client = service()
        let batch = try #require(UUID(uuidString: keeper))
        let part = PhotoBatchPart(index: 1, count: 3)
        let status = try await client.beginBatch(job: job, formats: ["arw"], batch: batch, part: part)
        #expect(status.stage == .previews && status.missing == [0])
        let review = PhotoBatchPart(index: 1, count: 3, autoSaveTenths: 0, focusNote: "Top 3 only")
        let fresh = try await client.beginBatch(job: job, formats: ["arw"], batch: batch, part: review)
        #expect(fresh.directed == true)
        #expect(try await client.reviewFocus([batch]) == [batch: [job]])
        #expect(try await client.pendingChoices([job]) == [job: .keep])
        #expect(try await client.requestChoice(.keep, job: job, batch: batch) == "pending")
        #expect(try await client.action(job: job, action: .verified).stage == .saved)
        await #expect(throws: PhotoServiceError.self) { _ = try await client.reviewFocus([self.job]) }
    }

    @Test func readsOnlyRequestedEditStatesAndValidatesIDs() async throws {
        let client = service()
        let id = try #require(UUID(uuidString: keeper))
        #expect(try await client.editQueue([id]) == [id: .active])
        #expect(try await client.editQueue([]).isEmpty)
        await #expect(throws: PhotoServiceError.self) { _ = try await client.editQueue([self.job]) }
    }

    @Test func decodesLegacySinglePickWithoutChoices() throws {
        let data = Data(#"{"stage":"need_raw","missing":[],"pick":1,"raw":"\#(object)/raw/1.dng"}"#.utf8)
        let status = try JSONDecoder().decode(PhotoStatus.self, from: data)
        #expect(status.stage == .needRaw)
        #expect(status.pick == 1)
        #expect(status.choices == nil)
    }

    @Test func preciseVerdictsPreserveLegacyClientsAndRankAcrossBatches() throws {
        struct LegacyVerdict: Decodable {
            let decision: String
            let score: Int
        }
        let decoder = JSONDecoder()
        let high = try decoder.decode(EditVerdict.self, from: Data(#"{"decision":"review","score":9,"score_tenths":87}"#.utf8))
        let low = try decoder.decode(EditVerdict.self, from: Data(#"{"decision":"review","score":8,"score_tenths":82}"#.utf8))
        let old = try decoder.decode(EditVerdict.self, from: Data(#"{"decision":"review","score":8}"#.utf8))
        #expect(high.scoreText == "8.7" && low.scoreText == "8.2" && old.scoreText == "8")
        let legacy = try decoder.decode(LegacyVerdict.self, from: JSONEncoder().encode(high))
        #expect(legacy.decision == "review" && legacy.score == 9)
        #expect(try decoder.decode(EditVerdict.self, from: JSONEncoder().encode(high)) == high)
        let frames = [old, low, high].map {
            RankedFrame(parent: UUID(), rank: 0,
                        choice: PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID()), verdict: $0)
        } + [RankedFrame(parent: UUID(), rank: 0,
                         choice: PhotoChoice(pick: 0, score: 9, auto: false, job: UUID()), verdict: nil)]
        #expect(frames.sorted { $0.rankScore > $1.rankScore }.map(\.rankScore) == [90, 87, 82, 80])
        #expect(frames[2].rating == "Edited · 8.7/10")
    }

    @Test func rejectsInvalidPreciseVerdicts() throws {
        for data in [
            #"{"decision":"review","score":9,"score_tenths":101}"#,
            #"{"decision":"review","score":1,"score_tenths":9}"#,
            #"{"decision":"review","score":9,"score_tenths":82}"#,
            #"{"decision":"review","score":8,"score_tenths":82.5}"#,
            #"{"decision":"review","score":8,"score_tenths":"NaN"}"#,
            #"{"decision":"review","score":0}"#,
            #"{"decision":"review","score":8.7}"#
        ] {
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(EditVerdict.self, from: Data(data.utf8))
            }
        }
    }

    @Test func keepsOriginalBurstIndexAndUsesChildJobForPrivateStorageAndSave() async throws {
        let client = service()
        try await client.uploadPreview(jpeg, job: job, index: 1)
        let ranked = try await client.status(job: job)
        #expect(ranked.stage == .ranked)
        #expect(ranked.choices == [
            PhotoChoice(pick: 1, score: 9, auto: true, job: UUID(uuidString: keeper)!),
            PhotoChoice(pick: 0, score: 8, auto: false, job: UUID(uuidString: suggestion)!)
        ])
        let choice = try #require(ranked.choices?.first)
        let status = try await client.keep(job: job, pick: choice.pick)
        #expect(status.stage == .needRaw)
        #expect(status.pick == 0)
        #expect(status.choices == nil)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("raw bytes".utf8).write(to: file)
        try await client.uploadRAW(file, path: #require(status.raw))
        try await client.download(path: "\(child)/result.jpg", to: file)
        #expect(try Data(contentsOf: file) == jpeg)
        #expect(client.usage.previewUploaded == Int64(jpeg.count))
        #expect(client.usage.rawUploaded == Int64("raw bytes".utf8.count))
        #expect(client.usage.confirmed.bytes == Int64(jpeg.count + "raw bytes".utf8.count))
        #expect(client.usage.downloaded == Int64(jpeg.count))
        #expect(client.usage.completedEdits == 1)
        let saved = try await client.action(job: choice.job, action: .saved)
        #expect(saved.stage == .saved)
    }

    @Test func abandonedRawPartsRespectActiveTasksAndNeverRemoveOriginals() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let active = UUID().uuidString, abandoned = UUID().uuidString, new = UUID().uuidString
        for name in [active, abandoned, new, "original.arw"] {
            try Data([1]).write(to: folder.appending(path: name))
        }
        RawParts.discardUnused([active, abandoned, "original.arw", "../" + new], active: [active], in: folder)
        #expect(Set(try files.contentsOfDirectory(atPath: folder.path)) == [active, new, "original.arw"])
        RawParts.discard(active, in: folder)
        #expect(Set(try files.contentsOfDirectory(atPath: folder.path)) == [new, "original.arw"])
    }

    @Test func cancellationFetchingRetryTokenKeepsIntentButAnInterruptedDispatchOnlyPolls() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var calls = 0
        let client = service(token: { _ in
            calls += 1
            if calls == 2 { withUnsafeCurrentTask { $0?.cancel() } } // Cancel during token lookup, after status.
            return "retry-both"
        })
        let db = try ImportHistory(root: root, owner: client.userID)
        let batch = UUID()
        let original = CameraFile(id: keeper, name: "1.ARW", folder: "Fixture", byteCount: 42, capturedAt: nil)
        let edit = PhotoJob(id: UUID(uuidString: keeper)!, shots: [Shot(original: original, companion: nil)],
                            started: true, batch: batch, issue: PhotoJobIssue(kind: .processing, message: "Synthetic"))
        try await db.enqueue([edit])
        _ = try await db.queueRetries(group: batch, ids: [edit.id])
        let first = CameraImport(service: client, destination: nil, history: db, retryDelay: nil)
        let run = Task { _ = try await first.run(source: nil) { _ in } }
        await #expect(throws: CancellationError.self) { try await run.value }
        let reopened = try ImportHistory(root: root, owner: client.userID)
        #expect(try await reopened.pending().first?.retryIntent == .pending)
        let cancelled = Task {
            try await client.retry(job: edit.id) {
                try await reopened.transitionRetry(edit.id, to: .dispatching)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: RetryCancelledBeforeSend.self) { _ = try await cancelled.value }
        try await reopened.transitionRetry(edit.id, to: .pending)
        try await reopened.transitionRetry(edit.id, to: .dispatching) // Simulate process death at the handoff.
        let journal = try ImportHistory(root: root, owner: client.userID)
        #expect(try await journal.pending().first?.retryIntent == .dispatching)
        let next = CameraImport(service: client, destination: nil, history: journal, retryDelay: nil)
        _ = try await next.run(source: nil) { _ in }
        #expect(calls == 4) // Only the status check on relaunch.
        #expect(try await journal.issues().first?.canRetryTogether == true)
    }

    @Test func retryAllReopensSingleAndMultipartUploadsWithoutReplacingDamagedParts() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = service(token: { _ in "retry-both" })
        let db = try ImportHistory(root: root, owner: client.userID)
        let batch = UUID()
        var edits = [PhotoJob]()
        for (index, id) in [suggestion, keeper].enumerated() {
            let size = index == 0 ? 128 : RawParts.singleLimit + 1
            let original = CameraFile(id: id, name: "\(index).ARW", folder: "Fixture", byteCount: Int64(size), capturedAt: nil)
            let choice = PhotoChoice(pick: index, score: nil, auto: nil, job: UUID(uuidString: id)!)
            let edit = PhotoJob(id: choice.job, shots: [Shot(original: original, companion: nil)], started: true,
                                selection: RankedFrame(parent: job, rank: index + 1, choice: choice), batch: batch,
                                issue: PhotoJobIssue(kind: .processing, message: "Synthetic failure"))
            let copy = root.appending(path: original.name)
            try Data(repeating: 1, count: size).write(to: copy)
            _ = try await db.stage(copy, from: root, job: edit, index: 0)
            edits.append(edit)
        }
        try await db.enqueue(edits, source: "Fixture")
        let ids = Set(edits.map(\.id))
        #expect(try await db.queueRetries(group: batch, ids: ids) == ids)
        let pipeline = CameraImport(service: client, destination: nil, history: db, pollInterval: .zero, retryDelay: nil)
        _ = try await pipeline.run(source: nil) { _ in }
        let events = try await db.diagnostics()
        #expect(events.filter { $0.stage == .retry && $0.code == .workerRetry }.count == 2)
        #expect(events.contains { $0.stage == .original && $0.http == 413 })
        #expect(events.contains { $0.stage == .partPlan && $0.http == 422 })
        #expect(!events.contains { $0.stage == .partUpload })
        #expect(try await db.issues().count == 2)
        #expect(try await db.issues().contains { $0.issue.damagedParts && !$0.canRetryTogether })
        for edit in edits { #expect(await db.staged(edit, 0) != nil) }
    }

    @Test func selectedRawResumesOnlyMissingPartsAndConfirmsTheSeal() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("test.arw")
        try Data(repeating: 1, count: RawParts.chunk).write(to: input)
        let writer = try FileHandle(forWritingTo: input)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(repeating: 2, count: 18 * 1024 * 1024 + 1))
        try writer.close()

        let path = child + "/raw/0.arw"
        var calls = 0
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: UUID(uuidString: owner)!)
        let batch = UUID()
        let source = CameraFile(id: "folder|DCIM/test.arw|52428801|1", name: "test.arw", folder: "DCIM",
                                byteCount: 52_428_801, capturedAt: nil)
        let selected = PhotoJob(id: UUID(uuidString: keeper)!, shots: [Shot(original: source, companion: nil)], batch: batch)
        try await db.enqueue([selected])
        let file = try await db.stage(input, from: scratch, job: selected, index: 0)
        let digest = try RAWFingerprint.read(file, file: source).sha256
        var remaining: [Int64] = []
        func upload(_ client: SupabasePhotoService) async throws {
            remaining.removeAll()
            let trace = PhotoTrace(db, UUID(uuidString: keeper)!, batch, .original, bytes: PhotoTrace.size(file))
            try await trace.run { try await client.uploadRAW(file, path: path) { remaining.append($0) } }
        }
        let first = service(token: { _ in calls += 1; return "parts-\(calls)" })
        do {
            try await upload(first)
            Issue.record("First response should have been lost")
        } catch PhotoServiceError.http(503) {}
        #expect(first.usage.confirmed.bytes == 0)
        #expect(remaining == [52_428_801])
        #expect(calls == 2)
        let reopened = try ImportHistory(root: root, owner: db.owner)
        #expect(await reopened.staged(selected, 0) == file)
        #expect(try RAWFingerprint.read(file, file: source).sha256 == digest)
        let resumed = service(token: { _ in calls += 1; return "parts-\(calls)" })
        try await upload(resumed)
        #expect(remaining == [18_874_369, 0])
        #expect(calls == 5)
        let events = try await db.diagnostics()
        let parts = events.filter { $0.stage == .partUpload && $0.code != .started }
        #expect(parts.map(\.http) == [503, 200])
        #expect(parts.map(\.bytes) == [33_554_432, 18_874_369])
        #expect(parts.map(\.attempt) == [1, 2])
        #expect(events.filter { $0.stage == .partPlan && $0.code == .ok }.map(\.http) == [200, 200, 200])
        #expect(events.filter { $0.stage == .original && $0.code == .ok }.map(\.bytes) == [52_428_801])
        #expect(resumed.usage.rawUploaded == 18 * 1024 * 1024 + 1)
        try await upload(resumed)
        #expect(remaining == [0])
        #expect(resumed.usage.confirmed.rawBytes == 18_874_369)
        #expect(resumed.usage.confirmed.bytes == 18 * 1024 * 1024 + 1)
        #expect(calls == 6)
        for invalid in [child + "/raw/0.heic", child + "/raw/1.arw", path + ".part0",
                        path.replacingOccurrences(of: owner, with: suggestion)] {
            await #expect(throws: PhotoServiceError.self) { try await resumed.uploadRAW(file, path: invalid) }
        }
        #expect(calls == 6)
        let legacy = service(token: { _ in "parts-legacy" })
        do {
            try await upload(legacy)
            Issue.record("Missing multipart support must block this job")
        } catch PhotoServiceError.rawPartsUnavailable {}
        let mismatch = service(token: { _ in "parts-mismatch" })
        do {
            try await upload(mismatch)
            Issue.record("Changed parts must not be uploaded")
        } catch ImportFailure.worker(let reason) {
            #expect(reason.contains("Verify the original") && reason.contains("Reprocess photos"))
        }
        let failedPlans = try await db.diagnostics().filter { $0.stage == .partPlan && $0.code == .http }
        #expect(failedPlans.map(\.http) == [404, 422])
        let plan = try await RawParts.inspect(file, size: RawParts.singleLimit + 1)
        let temp = try RawParts.temporaryFile()
        defer { try? FileManager.default.removeItem(at: temp) }
        try await plan.stage(1, from: file, to: temp)
        #expect(temp.deletingLastPathComponent().path == RawParts.scratch.path)
        #if os(iOS) && !targetEnvironment(simulator)
        let attrs = try FileManager.default.attributesOfItem(atPath: temp.path)
        #expect(attrs[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
        #endif
        #expect(try RAWFingerprint.read(file, file: source).sha256 == digest)
        try Data([0]).write(to: input)
        let part = input.appendingPathExtension("part")
        await #expect(throws: PhotoServiceError.self) { try await plan.stage(0, from: input, to: part) }
        #expect(!FileManager.default.fileExists(atPath: part.path))
        await #expect(throws: PhotoServiceError.self) { _ = try await RawParts.inspect(file, size: RawParts.maximum + 1) }
    }

    @Test func pauseCancelsOnlyTheReattachedTransferDuringPolling() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: PhotoProject.url.appending(path: "storage/v1/object/photos/\(object)/preview/1.jpg"))
        let differentMethod = session.dataTask(with: request)
        request.httpMethod = "POST"
        let matching = session.dataTask(with: request)
        var other = request
        other.url = PhotoProject.url.appending(path: "storage/v1/object/photos/\(child)/preview/1.jpg")
        let otherJob = session.dataTask(with: other)
        other.url = PhotoProject.url.appending(path: "storage/v1/object/photos/\(suggestion)/\(burst)/preview/1.jpg")
        let otherOwner = session.dataTask(with: other)
        let waiting = Task {
            try await PhotoTransfers.waitForPrevious([matching, differentMethod, otherOwner, otherJob], matching: request)
        }
        try await Task.sleep(for: .milliseconds(30))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(matching.state == .canceling || matching.state == .completed)
        #expect(differentMethod.state == .suspended)
        #expect(otherJob.state == .suspended)
        #expect(otherOwner.state == .suspended)
    }

    @Test func wifiPolicyGatesEveryPhotoRequestUntilExplicitCellularOptIn() async throws {
        var cellular = false
        var calls = 0
        let client = service(allowCellular: { cellular }, wifiOrWired: { false }) { _ in
            calls += 1
            return cellular ? "cellular-enabled" : "wifi-only"
        }
        let waiting = Task { try await client.uploadPreview(jpeg, job: job, index: 1) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(calls == 0)
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        cellular = true
        try await client.uploadPreview(jpeg, job: job, index: 1)
        #expect(calls == 1)
        let wifi = service(allowCellular: { false }, wifiOrWired: { true }) { _ in "wifi-only" }
        _ = try await wifi.status(job: job)
        try await wifi.uploadPreview(jpeg, job: job, index: 1)
        var request = URLRequest(url: PhotoProject.url)
        PhotoNetworkPolicy.apply(&request, allowsCellular: false)
        #expect(!request.allowsCellularAccess)
        PhotoNetworkPolicy.apply(&request, allowsCellular: true)
        #expect(request.allowsCellularAccess)
    }

    @Test func rejectsUnexpectedPathsAndSizesBeforeRequestingToken() async throws {
        let client = service(token: { _ in Issue.record("Unexpected request"); return "test" })
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([0]).write(to: file)
        for path in ["\(burst)/\(owner)/raw/0.arw", "\(object)/raw/../0.arw", "\(object)/raw/20.dng"] {
            await #expect(throws: PhotoServiceError.self) { try await client.uploadRAW(file, path: path) }
        }
        await #expect(throws: PhotoServiceError.self) {
            try await client.download(path: "\(burst)/\(owner)/result.jpg", to: file)
        }
        await #expect(throws: PhotoServiceError.self) {
            try await client.uploadPreview(Data(count: 2_097_153), job: job, index: 0)
        }
        await #expect(throws: PhotoServiceError.self) { try await client.begin(job: job, formats: ["jpeg"]) }
    }

    @Test func onlyTheSuccessfulStorageResponseCountsAfterTokenRefresh() async throws {
        let client = service(token: { $0 ? "test" : "expired" })
        try await client.uploadPreview(jpeg, job: job, index: 1)
        #expect(client.usage.previewUploaded == Int64(jpeg.count * 2))
        #expect(client.usage.confirmed.bytes == Int64(jpeg.count))
    }

    @Test func refusesRedirectsForPrivateUploads() async throws {
        let client = service(token: { _ in "redirect" })
        do {
            try await client.uploadPreview(jpeg, job: job, index: 1)
            Issue.record("A photo upload followed a redirect")
        } catch PhotoServiceError.http(307) {}
        #expect(client.usage.confirmed.bytes == 0)
    }

    @Test func conflictsReturnToQueueWithoutReplayingBytesOrExposingServerText() async throws {
        var requests = 0
        let client = service(token: { _ in requests += 1; return "duplicate" })
        do {
            try await client.uploadPreview(jpeg, job: job, index: 1)
            Issue.record("Expected a conflict")
        } catch let error as PhotoServiceError {
            #expect(error.retryable)
            #expect(!error.localizedDescription.contains("private"))
        }
        #expect(requests == 1)
        #expect(client.usage.confirmed.bytes == 0)
    }
}

private final class PhotoProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        func respond(_ code: Int, _ json: String = "{}", image: Data? = nil) {
            let type = image == nil ? "application/json" : (image == heic ? "image/heic" : "image/jpeg")
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil,
                                           headerFields: ["Content-Type": type])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: image ?? Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        let begin = request.url?.path.hasPrefix("/rest/v1/rpc/photo_begin") == true
        guard request.value(forHTTPHeaderField: "X-Muffly-Photo-Result") == (begin ? "heic" : nil),
              request.value(forHTTPHeaderField: "apikey") == PhotoProject.key,
              request.value(forHTTPHeaderField: "x-upsert") == nil else { return respond(403) }
        switch request.value(forHTTPHeaderField: "Authorization") {
        case let token? where token.hasPrefix("Bearer parts-"):
            guard request.httpMethod == "POST", !request.allowsCellularAccess else { return respond(403) }
            if request.url?.path == "/rest/v1/rpc/photo_raw_parts" {
                guard matches(["p_owner": owner, "p_job": keeper, "p_bytes": 52_428_801,
                    "p_sha256": "ec0df2ce278739f82495c965616d21cc2983a65ba905b496be8020bcb48a31d3",
                    "p_parts": ["e35460e26db59551591797d5d9f6c5dcc1177e7b9ad3947eaafe1fe7432e84ee",
                                "f8367042101bb3968d1c0f411234530a099fdad0fbc0b909ee84b12ad358bafb"]])
                else { return respond(422) }
                switch token {
                case "Bearer parts-legacy": return respond(404)
                case "Bearer parts-mismatch": return respond(422)
                case "Bearer parts-1": return respond(200, "[0,1]")
                case "Bearer parts-3": return respond(200, "[1]")
                case "Bearer parts-5", "Bearer parts-6": return respond(200, "[]")
                default: return respond(422)
                }
            }
            let raw = "/storage/v1/object/photos/\(child)/raw/0.arw"
            if token == "Bearer parts-2", request.url?.path == raw + ".part0" { return respond(503) }
            if token == "Bearer parts-4", request.url?.path == raw + ".part1" { return respond(200) }
            return respond(422)
        case "Bearer retry-both":
            guard request.httpMethod == "POST" else { return respond(403) }
            if request.url?.path == "/storage/v1/object/photos/\(owner)/\(suggestion)/raw/0.arw" { return respond(413) }
            if request.url?.path == "/rest/v1/rpc/photo_raw_parts" { return respond(422) }
            guard let fields = try? JSONSerialization.jsonObject(with: body()) as? [String: String],
                  let id = fields["p_job"], [suggestion, keeper].contains(id) else { return respond(403) }
            if request.url?.path == "/rest/v1/rpc/photo_status", fields == ["p_job": id] {
                return respond(200, #"{"stage":"failed","missing":[]}"#)
            }
            if request.url?.path == "/rest/v1/rpc/photo_action", fields == ["p_job": id, "p_action": "retry"] {
                return respond(200, #"{"stage":"need_raw","missing":[],"pick":0,"raw":"\#(owner)/\#(id)/raw/0.arw"}"#)
            }
            return respond(403)
        case "Bearer expired": return respond(401)
        case "Bearer duplicate": return respond(400, #"{"statusCode":"409","message":"private"}"#)
        case "Bearer redirect":
            let url = URL(string: "https://other.invalid/upload")!
            if request.url == url { return respond(200) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil,
                                           headerFields: ["Location": url.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
            return respond(307)
        case "Bearer wifi-only":
            guard !request.allowsCellularAccess else { return respond(403) }
        case "Bearer cellular-enabled":
            guard request.allowsCellularAccess else { return respond(403) }
        case "Bearer test": break
        default: return respond(403)
        }
        switch (request.httpMethod, request.url?.path) {
        case ("POST", "/rest/v1/rpc/photo_record_diagnostics"):
            guard let fields = try? JSONSerialization.jsonObject(with: body()) as? [String: Any],
                  (fields["p_owner"] as? String)?.lowercased() == owner,
                  let events = fields["p_events"] as? [[String: Any]], events.count == 1,
                  let event = events.first,
                  Set(event.keys) == ["id", "job", "local", "stage", "code", "attempt", "occurred"],
                  let stamp = event["occurred"] as? Double, abs(stamp/1000 - Date().timeIntervalSince1970) < 60,
                  (event["job"] as? String)?.lowercased() == burst,
                  event["code"] as? String == "noEligible" else { return respond(400) }
            respond(200, #"["accepted"]"#)
        case ("POST", "/rest/v1/rpc/photo_begin_with_policy")
            where matches(["p_job": burst, "p_batch": keeper, "p_formats": ["arw"], "p_part": 1, "p_count": 3,
                           "p_auto_save_tenths": 0, "p_focus_note": "Top 3 only"]):
            respond(200, #"{"stage":"previews","missing":[0],"directed":true}"#)
        case ("POST", "/rest/v1/rpc/photo_begin_directed")
            where matches(["p_job": burst, "p_batch": keeper, "p_formats": ["arw"], "p_part": 1, "p_count": 3]):
            respond(200, #"{"stage":"previews","missing":[0]}"#)
        case ("POST", "/rest/v1/rpc/photo_pending") where matches(["p_jobs": [burst]]):
            respond(200, #"{"\#(burst)":"keep"}"#)
        case ("POST", "/rest/v1/rpc/photo_choice")
            where matches(["p_owner": owner, "p_job": burst, "p_batch": keeper, "p_choice": "keep"]):
            respond(200, #""pending""#)
        case ("POST", "/rest/v1/rpc/photo_batch_focus")
            where matches(["p_batches": [keeper]]) || matches(["p_batches": [burst]]):
            respond(200, #"{"\#(keeper)":["\#(burst)"]}"#)
        case ("POST", "/rest/v1/rpc/photo_begin_shortlist") where matches(["p_job": burst, "p_formats": ["arw", "dng"]]):
            respond(200, #"{"stage":"previews","missing":[1],"choices":[]}"#)
        case ("POST", "/rest/v1/rpc/photo_edit_queue")
            where matches(["p_jobs": [keeper]]) || matches(["p_jobs": [burst]]):
            respond(200, #"{"\#(keeper)":"active"}"#)
        case ("POST", "/rest/v1/rpc/photo_status") where matches(["p_job": burst]):
            respond(200, #"""
            {"stage":"ranked","missing":[],"choices":[
                {"pick":1,"score":9,"auto":true,"job":"\#(keeper)"},
                {"pick":0,"score":8,"auto":false,"job":"\#(suggestion)"}
            ]}
            """#)
        case ("POST", "/rest/v1/rpc/photo_keep") where matches(["p_job": burst, "p_pick": 1]):
            respond(200, #"{"stage":"need_raw","missing":[],"pick":0,"raw":"\#(child)/raw/0.dng","choices":null}"#)
        case ("POST", "/rest/v1/rpc/photo_action") where matches(["p_job": keeper, "p_action": "saved"]):
            respond(200, #"{"stage":"saved","missing":[]}"#)
        case ("POST", "/rest/v1/rpc/photo_action") where matches(["p_job": burst, "p_action": "verified"]):
            respond(200, #"{"stage":"saved","missing":[],"choice":"keep"}"#)
        case ("POST", "/storage/v1/object/photos/\(object)/preview/1.jpg")
            where request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg" && body() == jpeg:
            respond(200)
        case ("POST", "/storage/v1/object/photos/\(child)/raw/0.dng")
            where request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream":
            respond(200)
        case ("GET", "/storage/v1/object/authenticated/photos/\(child)/result-2.heic"):
            respond(200, image: heic)
        case ("GET", "/storage/v1/object/authenticated/photos/\(child)/result.heic"),
             ("GET", "/storage/v1/object/authenticated/photos/\(child)/result.jpg"):
            respond(200, image: jpeg)
        default:
            respond(422)
        }
    }

    private func matches(_ expected: NSDictionary) -> Bool {
        guard request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              let fields = try? JSONSerialization.jsonObject(with: body()) as? NSDictionary else { return false }
        return fields == expected
    }

    private func body() -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = stream.read(&buffer, maxLength: buffer.count)
        return Data(buffer.prefix(max(0, count)))
    }
}
