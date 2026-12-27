import Foundation
import Testing
@testable import Muffly

private struct TestClips: VideoProcessing {
    static let source = ClipInfo(duration: 6000, width: 720, height: 1280, fps: 30, codec: "HEVC", audio: true, created: nil)
    func prepare(_ source: URL, sheet: URL, proxy: URL) async throws -> (ClipInfo, [Int]) {
        if try Data(contentsOf: source) == Data("HDR".utf8) { throw VideoIssue.hdr }
        let marker = UInt8(source.deletingPathExtension().lastPathComponent) ?? 0
        try Data([0xff, 0xd8, 0xff, marker, 0xff, 0xd9]).write(to: sheet)
        return (Self.source, Self.source.sampleTimes)
    }

    func trim(_ source: URL, info: ClipInfo, range: ClipRange, to output: URL) async throws {
        try Data("\(range.start)-\(range.end)".utf8).write(to: output)
    }
}

@MainActor struct VideoInboxTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let owner = UUID()
    private let bytes = Data("private source file".utf8)
    private func load(_ store: VideoStore) throws -> VideoInbox {
        try VideoInbox(store: store, media: TestClips(), active: { true },
                       add: { _, _ in throw VideoIssue.storage }, review: { _,_,_ in throw VideoIssue.reply })
    }

    private func prepare(_ inbox: VideoInbox) async throws -> UUID {
        await inbox.importClips(source: .picker, names: ["private.mov"]) { _, dest in
            try bytes.write(to: dest)
            return Int64(bytes.count)
        }
        for _ in 0..<200 where inbox.batches.first?.canAsk != true { try await Task.sleep(for: .milliseconds(5)) }
        let batch = try #require(inbox.batches.first)
        try #require(batch.canAsk)
        return batch.id
    }

    private func importFiles(_ contents: [String], into inbox: VideoInbox) async throws -> UUID {
        await inbox.importClips(source: .files, names: contents.indices.map { "video-\($0).mov" }) { index, dest in
            let data = Data(contents[index].utf8)
            try data.write(to: dest)
            return Int64(data.count)
        }
        let id = try #require(inbox.batches.first?.id)
        for _ in 0..<200 {
            if inbox.batch(id)?.clips.contains(where: { $0.stage == .staged && $0.problem == nil }) == false { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        return id
    }

    @Test func anUnsupportedClipDoesNotBlockReviewOfItsNeighbours() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let inbox = try load(store)
        let id = try await importFiles(["first", "HDR", "last"], into: inbox)
        let batch = try #require(inbox.batch(id))
        #expect(batch.clips.map(\.stage) == [.ready, .staged, .ready])
        #expect(batch.clips[1].problem == VideoIssue.hdr.localizedDescription)
        #expect(batch.canAsk)
        #expect(batch.reviewIDs == [1, 3])
        inbox.dismiss(id, 2)
        #expect(inbox.batch(id)?.canAsk == true)
        inbox.dismiss(id, 1)
        await inbox.keep(id, clip: 3, range: TestClips.source.full) // Save denied.
        #expect(inbox.batch(id)?.reviewIDs == [3])
        #expect(inbox.batch(id)?.canAsk == true)
        inbox.dismiss(id, 3)
        #expect(inbox.batch(id)?.canAsk == false)
        #expect(!FileManager.default.fileExists(atPath: store.packet(id).path))
        let none = try await importFiles(["HDR"], into: inbox)
        inbox.ask(none)
        #expect(inbox.batch(none)?.review == .local)
    }

    @Test func retryKeepsTheSentOrderAndLateHintsRespectLocalDecisions() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        var sends = [Data]()
        var writes = [Data]()
        func open() throws -> VideoInbox {
            try VideoInbox(store: store, media: TestClips(), active: { true }, add: { file, _ in
                writes.append(try Data(contentsOf: file))
            }, review: { _, packet, close in
                if close { return .init(stage: .closed, suggestions: nil) }
                let url = try #require(packet)
                sends.append(try Data(contentsOf: url))
                if sends.count == 1 { throw VideoIssue.reply }
                return .init(stage: .ready, suggestions: (1...3).map {
                    VideoHint(clip: $0, start_ms: 50, end_ms: 400, note: "Choice \($0)")
                })
            })
        }
        let first = try open()
        let id = try await importFiles(["first", "draft", "HDR", "left", "right", "last"], into: first)
        await first.keep(id, clip: 1, range: TestClips.source.full)
        first.dismiss(id, 2)
        let draft = ClipRange(start: 1000, end: 3000)
        first.remember(id, clip: 6, range: draft)
        first.ask(id)
        for _ in 0..<200 where first.syncing.contains(id) { try await Task.sleep(for: .milliseconds(5)) }
        let data = try #require(sends.first)
        struct Packet: Decodable {
            struct Preview: Decodable { let clip: Int; let jpeg: Data }
            let p_clips: [Preview]
        }
        let previews = try JSONDecoder().decode(Packet.self, from: data).p_clips
        #expect(data.count == first.batch(id)?.uploadBytes)
        #expect(previews.map(\.clip) == [1, 2, 3])
        #expect(previews.map { $0.jpeg[3] } == [4, 5, 6])
        first.dismiss(id, 4)
        await first.keep(id, clip: 5, range: TestClips.source.full)
        first.detach()

        let second = try open()
        second.resume()
        for _ in 0..<200 where second.syncing.contains(id) { try await Task.sleep(for: .milliseconds(5)) }
        let batch = try #require(second.batch(id))
        #expect(sends == [data, data])
        #expect(batch.reviewIDs == [4, 5, 6])
        #expect(batch.hints == [VideoHint(clip: 6, start_ms: 50, end_ms: 400, note: "Choice 3")])
        #expect(batch.clips[5].range == draft)
        #expect(batch.clips.map(\.stage) == [.saved, .dismissed, .staged, .dismissed, .saved, .ready])
        await second.keep(id, clip: 6, range: draft)
        for _ in 0..<200 where second.syncing.contains(id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(second.batch(id)?.review == .closed)
        #expect(writes == ["first", "right", "1000-3000"].map { Data($0.utf8) })
    }

    @Test func resumingAndRetryingPreviewsRebuildsOnlyTheLocalDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let first = try load(store)
        let id = try await importFiles(["one", "two", "three"], into: first)
        var draft = try #require(first.batch(id))
        draft.clips[0].stage = .writing
        draft.clips[2].stage = .staged
        draft.clips[2].problem = "Interrupted preview"
        try store.commit(draft)
        first.detach()

        let next = try load(store)
        next.resume()
        for _ in 0..<200 where next.batch(id)?.canAsk != true { try await Task.sleep(for: .milliseconds(5)) }
        #expect(next.batch(id)?.reviewIDs == [2])
        next.checkedPhotos(id, 1, present: false)
        #expect(next.batch(id)?.reviewIDs == [1, 2])
        next.retryPreparation(id, 3)
        for _ in 0..<200 where next.batch(id)?.canAsk != true { try await Task.sleep(for: .milliseconds(5)) }
        #expect(next.batch(id)?.reviewIDs == [1, 2, 3])
    }

    @Test func oldRequestsStillUseOriginalNumbersAndValidateTheResponse() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let inbox = try load(store)
        let id = try await importFiles(["one", "two"], into: inbox)
        var batch = try #require(inbox.batch(id))
        batch.packetIDs = nil // #199 sent every clip, including clips later dismissed.
        batch.review = .waiting
        batch.clips[0].stage = .dismissed
        try store.commit(batch)
        var older = try #require(try store.load().first)
        let hint = VideoHint(clip: 2, start_ms: 10, end_ms: 50, note: "This one")
        #expect(throws: VideoIssue.self) { try older.accept(.init(stage: .ready, suggestions: [hint, hint])) }
        try older.accept(.init(stage: .ready, suggestions: [hint]))
        #expect(older.hints == [hint])
    }

    @Test func partialCopyCannotAnnounceUnplugAndResumesOnlyTheMissingFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let source = root.appendingPathComponent("original.mp4")
        try bytes.write(to: source)
        let first = try load(store)
        await first.importClips(source: .files, names: ["clip.mp4","other.mp4"]) { i, dest in
            guard i == 0 else { throw VideoIssue.incomplete }
            return try VideoStore.stage(source, to: dest)
        }
        let batch = try #require(first.batches.first)
        #expect(batch.copied == 1 && !batch.allCopied && !batch.canAsk)
        first.detach()
        let second = try load(store)
        await second.importClips(source: .files, names: ["wrong.mp4"], retry: (batch.id,2)) { _,_ in
            Issue.record("A different selection cannot complete the original batch")
            return 0
        }
        #expect(second.batch(batch.id)?.allCopied == false)
        await second.importClips(source: .files, names: ["other.mp4"], retry: (batch.id,2)) { _,dest in
            try VideoStore.stage(source, to: dest)
        }
        #expect(second.batch(batch.id)?.allCopied == true)
        #expect(try VideoStore(root: root, owner: UUID()).load().isEmpty)
        let next = try await prepare(second)
        #expect(next != batch.id && second.batches.count == 2)
        second.dismiss(next, 1)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try store.load().first { $0.id == batch.id }?.copied == 2)
    }

    @Test func onlyTimedStillsLeaveThePhoneAndAnInterruptedSaveDoesNotRepeat() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let inbox = try load(store)
        let id = try await prepare(inbox)
        let packet = try Data(contentsOf: store.packet(id))
        let text = String(decoding: packet, as: UTF8.self)
        #expect(!text.contains("private.mov") && !text.contains(bytes.base64EncodedString()))
        #expect(text.contains("samples_ms") && text.contains("jpeg"))
        let cut = ClipRange(start: 1200, end: 3700)
        inbox.remember(id, clip: 1, range: cut)
        #expect(try load(store).batch(id)?.clips.first?.range == cut)
        await inbox.keep(id, clip: 1, range: cut)
        var batch = try #require(inbox.batch(id))
        #expect(batch.clips[0].stage == .ready && batch.clips[0].range == cut)
        #expect(try Data(contentsOf: store.movie(id, batch.clips[0])) == bytes)
        batch.clips[0].stage = .writing
        try store.commit(batch)
        let retry = try VideoInbox(store: store, media: TestClips(), active: { true },
                                   add: { _,_ in Issue.record("Never retry an uncertain save automatically") },
                                   review: { _,_,_ in throw VideoIssue.reply })
        await retry.keep(id, clip: 1, range: cut)
        #expect(retry.batch(id)?.clips[0].stage == .writing)
        retry.checkedPhotos(id, 1, present: true)
        #expect(try store.load().first?.clips[0].stage == .verified)
    }

    @Test func aDamagedLocalCopyCannotBecomeCompleteAcrossRelaunches() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let inbox = try load(store)
        let id = try await prepare(inbox)
        let clip = try #require(inbox.batch(id)?.clips.first)
        try Data([1]).write(to: store.movie(id, clip))
        let damaged = try #require(try store.load().first)
        #expect(!damaged.allCopied)
        try store.commit(damaged)
        #expect(try load(store).batch(id)?.allCopied == false)
    }

    @Test func aLateSuggestionNeverChangesTheUsersSelectionOrCrossesAccounts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VideoStore(root: root, owner: owner)
        let hint = VideoHint(clip: 1, start_ms: 30, end_ms: 300, note: "Alternative")
        let desk = try VideoInbox(store: store, media: TestClips(), active: { true }, add: { url, _ in
            let output = try Data(contentsOf: url)
            #expect(output == Data("1200-3700".utf8))
        }, review: { _,_,closing in
            try await Task.sleep(for: .milliseconds(5))
            return .init(stage: closing ? .closed : .ready, suggestions: closing ? nil : [hint])
        })
        let id = try await prepare(desk)
        desk.ask(id)
        let chosen = ClipRange(start: 1200, end: 3700)
        await desk.keep(id, clip: 1, range: chosen)
        for _ in 0..<100 where desk.syncing.contains(id) { try await Task.sleep(for: .milliseconds(5)) }
        let batch = try #require(try store.load().first)
        #expect(batch.review == .closed && batch.hints.isEmpty)
        #expect(batch.clips[0].range == chosen && batch.clips[0].stage == .saved)
        #expect(throws: VideoIssue.self) { try VideoStore(root: root, owner: UUID()).commit(batch) }
        desk.detach()
        #expect(desk.batches.isEmpty)
    }

    @Test func exportChecksRejectSilentShortOrRotatedResults() throws {
        let info = TestClips.source
        let cut = ClipRange(start: 1200, end: 3700)
        #expect(info.sampleTimes == [375,1125,1875,2625,3375,4125,4875,5625])
        func output(_ ms: Int, audio: Bool = true, rotated: Bool = false) -> ClipInfo {
            .init(duration: ms, width: rotated ? 1280 : 720, height: rotated ? 720 : 1280,
                  fps: 30, codec: "HEVC", audio: audio, created: nil)
        }
        try info.checkExport(output(2500), range: cut, proxy: false)
        #expect(throws: VideoIssue.self) { try info.checkExport(output(2000), range: cut, proxy: false) }
        #expect(throws: VideoIssue.self) { try info.checkExport(output(2500, audio: false), range: cut, proxy: false) }
        #expect(throws: VideoIssue.self) { try info.checkExport(output(2500, rotated: true), range: cut, proxy: false) }
        #expect(!ClipRange(start: 0, end: 6100).valid(for: info.duration))
    }
}
