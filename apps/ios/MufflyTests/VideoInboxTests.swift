import Foundation
import Testing
@testable import Muffly

private struct TestClips: VideoProcessing {
    static let source = ClipInfo(duration: 6000, width: 720, height: 1280, fps: 30, codec: "HEVC", audio: true, created: nil)
    func prepare(_ source: URL, sheet: URL, proxy: URL) async throws -> (ClipInfo, [Int]) {
        try Data([0xff, 0xd8, 0xff, 0, 0xff, 0xd9]).write(to: sheet)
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
