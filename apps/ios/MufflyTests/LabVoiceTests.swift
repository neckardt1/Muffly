import Foundation
import Testing
@testable import Muffly

@MainActor
struct LabVoiceTests {
    @Test func chronologyContainsOnlyDistinctScreensAndRelativeTime() {
        var trace = LabTrace()
        trace.visit(.score, seconds: 0)
        trace.visit(.score, seconds: 3)
        trace.visit(.time, seconds: 9)
        trace.visit(.photo, seconds: 64)
        #expect(trace.text == "0:00 Score → 0:09 Time → 1:04 Photo")
        #expect(trace.comment("   ") == nil)
        #expect(trace.comment(" Edited words\n") == "Edited words\n\n0:00 Score → 0:09 Time → 1:04 Photo")
        for i in 65..<90 { trace.visit(i.isMultiple(of: 2) ? .time : .review, seconds: i) }
        #expect(trace.visits.count == 10)
        #expect(trace.text.contains(" → … → "))
        #expect(trace.visits.first?.0 == 0)
        #expect(trace.visits.last?.0 == 89)
    }

    @Test func voiceUsesTheExistingTextReceiptAndRetryIdentity() throws {
        var trace = LabTrace()
        trace.visit(.time, seconds: 0)
        let comment = try #require(trace.comment("Synthetic feedback"))
        let pending = PilotReply(.comment, variant: .cut, note: comment, live: false, decision: .pair).updating(.pending)
        let fields = pending.detail
        #expect(Set(fields.keys) == ["decision", "revision", "build", "action", "variant", "comment_on", "comment", "live"])
        #expect(fields["comment"] as? String == comment)
        #expect(fields["variant"] as? String == "B")
        #expect(fields["comment_on"] as? String == "B")
        #expect(fields["revision"] as? String == CameraDecision.pair.revision)
        #expect(fields["action"] as? String == "comment")
        #expect(try JSONDecoder().decode(PilotReply.self, from: JSONEncoder().encode(pending)) == pending)
        #expect(pending.updating(.failed).id == pending.id)
    }

    @Test func idleAndDiscardedDraftsCannotSubmit() {
        let draft = LabVoice()
        draft.screen = .photo
        draft.words = "sample"
        #expect(draft.trace.visits.isEmpty)
        #expect(draft.reply(for: .pair) == nil)
        draft.interrupt()
        draft.discard()
        #expect(draft.phase == .idle)
        #expect(draft.localAudio == nil)
        #expect(draft.comment == nil)
        #expect(draft.variant == nil)
        #expect(!draft.editor)
    }
}

extension LabVoiceTests {
    @Test func cleanupTargetsOnlyOrphanedNarration() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let other = folder.appendingPathComponent("Lab-other.m4a")
        try Data([1]).write(to: other)
        var clip: LabVoiceClip? = LabVoiceClip(folder: folder)
        let url = try #require(clip?.url)
        try Data([2]).write(to: url)
        try clip?.protect()
        clip = nil
        #expect(!files.fileExists(atPath: url.path))
        try Data([3]).write(to: url)
        #expect(LabVoiceClip.removeOrphans(in: folder) == 1)
        #expect(!files.fileExists(atPath: url.path))
        #expect(files.fileExists(atPath: other.path))
    }
}

@MainActor
struct PilotAudioTests {
    @Test func voiceNeedsAnExactAudioReceipt() throws {
        var note = PilotReply(.comment, variant: .closeLook, note: "Edited", live: false, decision: .inspection)
        let digest = PilotAudio.digest(Data("recording".utf8))
        note.audioSHA256 = digest
        let saved = try JSONDecoder().decode(PilotReply.self, from: JSONEncoder().encode(note.updating(.failed)))
        func receipt(_ sha: String?, sent: Bool = true, available: Bool? = true) throws -> Data {
            var body: [String: Any] = ["id": saved.id.uuidString, "sent": sent]
            if let sha { body["audio_sha256"] = sha }
            if let available { body["available"] = available }
            return try JSONSerialization.data(withJSONObject: body)
        }
        #expect(saved.id == note.id)
        #expect(saved.audioSHA256 == digest)
        #expect(saved.detail["voice"] == nil)
        #expect(try saved.acknowledgement(receipt(digest)) == .sent)
        #expect(try saved.acknowledgement(receipt(digest, sent: false)) == .pending)
        #expect(try saved.acknowledgement(receipt(digest, available: false)) == .sentExpired)
        #expect(try saved.acknowledgement(receipt(digest, sent: false, available: false)) == .pendingExpired)
        #expect(throws: URLError.self) { try saved.acknowledgement(receipt(nil)) }
        #expect(throws: URLError.self) { try saved.acknowledgement(receipt("other")) }
        #expect(throws: URLError.self) { try saved.acknowledgement(receipt(digest, available: nil)) }
    }

    @Test func retryCopyIsOwnerScopedAndExpires() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let owner = UUID(), id = UUID()
        let clip = PilotAudio(owner: owner, request: id, root: root)
        let data = Data(repeating: 9, count: 1024)
        let digest = PilotAudio.digest(data)
        try files.createDirectory(at: clip.folder, withIntermediateDirectories: true)
        try data.write(to: clip.url)
        let other = PilotAudio(owner: UUID(), request: id, root: root)
        #expect(try other.bytes(for: digest, since: .now) == nil)
        #expect(try clip.bytes(for: digest, since: .now) == data)
        #expect(throws: URLError.self) { try clip.bytes(for: "wrong", since: .now) }
        #expect(try clip.bytes(for: digest, since: Date(timeIntervalSinceNow: -86401)) == nil)
        #expect(!files.fileExists(atPath: clip.url.path))
        try data.write(to: clip.url)
        try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86500)], ofItemAtPath: clip.url.path)
        PilotAudio.prune(root: root)
        #expect(!files.fileExists(atPath: clip.url.path))
    }
}
