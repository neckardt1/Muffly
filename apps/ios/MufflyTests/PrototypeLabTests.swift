import Foundation
import SwiftUI
import Testing
@testable import Muffly

@MainActor
struct PrototypeLabTests {
    @Test func independentTrialsWithTheSameOfflineSamples() {
        let compare = CoastRoll()
        let grid = CoastRoll()
        #expect(CoastAtlas.images.count == 24)
        #expect(compare.frames == grid.frames)
        #expect(compare.selected == grid.selected)
        #expect(!compare.selected.contains(12))
        compare.toggle(0)
        compare.byTime = true
        #expect(grid.selected.contains(0))
        compare.topThree(compare: true)
        grid.topThree(compare: false)
        #expect(compare.selected == Set([0, 1, 2]))
        #expect(grid.selected == compare.selected)
        #expect(compare.comparing == 0)
        #expect(grid.comparing == nil)
        grid.toggle(1)
        grid.round = 0
        #expect(grid.selected == Set(0..<12))
        grid.topThree(compare: false)
        #expect(grid.selected == Set([0, 2]))
        #expect(compare.selected.contains(1))
    }

    @Test func scopedHistoryPreservesLiveCorrectionsAndComments() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID()
        let journal = PilotJournal(owner: owner, root: root)
        let pick = PilotReply(.pick, variant: .compare, note: "", live: false)
        let live = PilotReply(.neither, variant: .grid, note: "At the Mini", live: true)
        let comment = PilotReply(.comment, variant: .grid, note: "  Try again  ", live: false)
        #expect(try PilotReply.current(in: journal.record(pick)) == pick)
        #expect(try PilotReply.current(in: journal.record(live)) == live)
        #expect(try PilotReply.current(in: journal.record(comment)) == live)
        #expect(try PilotJournal(owner: owner, root: root).read() == [pick, live, comment])
        #expect(try PilotJournal(owner: UUID(), root: root).read().isEmpty)
        #expect(try PilotJournal(owner: nil, root: root).read().isEmpty)
        #expect(live.variant == nil)
        #expect(live.receipt.contains(PilotReply.decision))
        #expect(live.receipt.contains(PilotReply.revision))
        #expect(live.receipt.contains("Live"))
        #expect(comment.note == "Try again")
        let previous = String(decoding: try JSONEncoder().encode(pick), as: UTF8.self)
            .replacingOccurrences(of: PilotReply.revision, with: "previous")
        let old = try JSONDecoder().decode(PilotReply.self, from: Data(previous.utf8))
        #expect(PilotReply.current(in: [old, comment]) == nil)
    }

    @Test func inaccessibleHistoryIsNeverOverwritten() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = PilotJournal(owner: nil, root: root)
        let pick = PilotReply(.pick, variant: .grid, note: "", live: true)
        _ = try journal.record(pick)
        let unexpected = Data("unrecognized version".utf8)
        try unexpected.write(to: journal.file)
        #expect(throws: DecodingError.self) { try journal.record(pick) }
        #expect(try Data(contentsOf: journal.file) == unexpected)
    }
}

extension PrototypeLabTests {
    @Test func separateDecisionsKeepTheOriginalReceiptAndIndependentOutcomes() throws {
        let original = PilotReply(.pick, variant: .grid, note: "Sample", live: false)
        let marks = PilotReply(.pick, variant: .compare, note: "", live: false, decision: .marks)
        let neither = PilotReply(.neither, variant: nil, note: "", live: true, decision: .marks)
        let replies = [original, marks, neither]
        #expect(original.decisionID == "camera.review.second-round")
        #expect(PilotReply.current(in: replies) == original)
        #expect(PilotReply.current(in: replies, decision: .marks) == neither)
        #expect(marks.receipt.contains("camera.review.selection-marks"))
        #expect(marks.receipt.contains("Checks only"))
        #expect(original.receipt.contains("Switch rounds"))
        #expect(!marks.receipt.contains(original.decisionID))
    }

    @Test func promptsAreBoundToTheOwnerScreenDecisionAndRevision() throws {
        let owner = UUID()
        let text = "  Sample question\n**verbatim**  "
        func data(id: String = PilotSource.screenID, decision: String = PilotReply.decision,
                  revision: String = PilotReply.revision) throws -> Data {
            let state: [String: Any] = [
                "owner": owner.uuidString, "decision": decision, "revision": revision,
                "prompts": [["sentAt": "2026-01-02T12:00:00Z", "text": text],
                            ["sentAt": "2026-01-02T13:00:00Z", "text": "Second sample"]]]
            return try JSONSerialization.data(withJSONObject: ["id": id, "state": state, "html": "Ignored"])
        }
        let payload = try data()
        let prompts = try PilotSource.read(payload, for: owner)
        #expect(prompts.map(\.text) == [text, "Second sample"])
        #expect(try PilotSource.read(payload, for: UUID()).isEmpty)
        #expect(try PilotSource.read(data(id: "another-screen"), for: owner).isEmpty)
        #expect(try PilotSource.read(data(decision: "unrelated"), for: owner).isEmpty)
        #expect(try PilotSource.read(data(revision: "stale"), for: owner).isEmpty)
        #expect(try PilotSource.read(Data("null".utf8), for: owner).isEmpty)
        #expect(try PilotSource.read(Data(), for: owner).isEmpty)
        #expect(throws: DecodingError.self) { try PilotSource.read(Data("{}".utf8), for: owner) }
        let reply = PilotReply(.pick, variant: .compare, note: "", live: true)
        #expect(!reply.receipt.contains(text))
    }
}

extension PrototypeLabTests {
    @Test func privateSnapshotKeepsCommentTargetSeparateFromPick() throws {
        let reply = PilotReply(.pick, variant: .grid, note: "  Keep highlights  ", live: true,
                               decision: .marks, commentOn: .compare)
        let detail = reply.detail
        #expect(Set(detail.keys) == ["action", "decision", "revision", "build", "variant", "live", "comment", "comment_on"])
        #expect(detail["decision"] as? String == CameraDecision.marks.id)
        #expect(detail["revision"] as? String == PilotReply.revision)
        #expect(detail["variant"] as? String == "B")
        #expect(detail["comment_on"] as? String == "A")
        #expect(detail["comment"] as? String == "Keep highlights")
        #expect(detail["live"] as? Bool == true)
        let neither = PilotReply(.neither, variant: .grid, note: "", live: false)
        #expect(neither.detail["variant"] is NSNull)
        #expect(neither.detail["comment_on"] is NSNull)
        let comment = PilotReply(.comment, variant: .compare, note: "Smaller", live: false)
        #expect(comment.detail["action"] as? String == "comment")
        #expect(comment.detail["comment_on"] as? String == "A")
    }

    @Test func lostReplyRetriesTheSameReceiptAcrossLaunchesAndDoesNotRegress() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID()
        let journal = PilotJournal(owner: owner, root: root)
        let original = PilotReply(.pick, variant: .grid, note: "Looks good", live: false)
        _ = try journal.record(original.updating(.pending))
        let other = PilotReply(.neither, variant: nil, note: "Again", live: true, decision: .marks)
        _ = try journal.record(other)
        _ = try journal.record(original.updating(.failed))
        let saved = try #require(try PilotJournal(owner: owner, root: root).read().first)
        #expect(saved.id == original.id)
        #expect(saved.delivery == .failed)
        func response(_ id: UUID, sent: Bool) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "sent": sent])
        }
        #expect(try saved.acknowledgement(response(saved.id, sent: false)) == .pending)
        #expect(throws: URLError.self) { try saved.acknowledgement(response(UUID(), sent: true)) }
        let sent = try saved.updating(saved.acknowledgement(response(saved.id, sent: true)))
        _ = try journal.record(sent)
        #expect(try journal.record(saved) == [sent, other])
        #expect(try PilotJournal(owner: UUID(), root: root).read().isEmpty)
        #expect(try PilotJournal(owner: nil, root: root).read().isEmpty)
    }
}

extension PrototypeLabTests {

    @Test func pairUsesTheSameStartingRollAndChanges() throws {
        var table = LightTableSession()
        let cut = CutModel()
        #expect(table.frames == cut.frames)
        #expect(table.current.picks == cut.selected)
        #expect(cut.selected == Set(0..<12))
        table.toggle(0)
        cut.toggle(0)
        #expect(Set(table.review.map(\.id)) == cut.selected)
        #expect(cut.selected == Set(1..<12))
        table.toggle(0)
        cut.toggle(0)
        table.apply(try #require(table.proposal("Pick top 3")))
        cut.recut("Pick top 3")
        #expect(table.current.picks == cut.selected)
        #expect(cut.selected == Set(0..<3))
        #expect(Set(table.changes.map(\.id)) == cut.removed)
        #expect(cut.removed == Set(3..<12))
    }

    @Test func cameraFeedbackIsScopedToTheExactComparison() throws {
        let old = PilotReply(.pick, variant: .grid, note: "", live: false)
        let marks = PilotReply(.pick, variant: .compare, note: "", live: false, decision: .marks)
        let a = PilotReply(.pick, variant: .lightTable, note: "", live: false, decision: .pair)
        let b = PilotReply(.comment, variant: .cut, note: "Compare", live: false, decision: .pair)
        let mixed = try JSONDecoder().decode([PilotReply].self, from: JSONEncoder().encode([old, marks, a, b]))
        #expect(CameraDecision.pair.variants == [.lightTable, .cut])
        #expect(PilotReply.current(in: mixed, decision: .pair) == a)
        #expect(PilotReply.current(in: mixed, decision: .marks) == marks)
        #expect(PilotReply.current(in: mixed) == old)
        #expect(mixed.filter(CameraDecision.pair.contains) == [a, b])
        #expect(mixed.filter(CameraDecision.rounds.contains) == [old])
        #expect(marks.title == "Pick · Checks only")
        #expect(old.title == "Pick · Switch rounds")
        #expect(a.title == "Pick · Light Table")
        #expect(b.title == "Comment · The Cut")
        #expect(a.detail["decision"] as? String == "camera.review.second-round")
        #expect(a.detail["revision"] as? String == "pair-6106d7b2bec3")
        #expect(b.revisionID == a.revisionID && b.revisionID != old.revisionID)
        #expect(a.detail["variant"] as? String == "A")
        #expect(b.detail["variant"] as? String == "B")
        #expect(b.detail["comment_on"] as? String == "B")
        #expect(b.detail["action"] as? String == "comment")
        let correction = PilotReply(.neither, variant: nil, note: "", live: true, decision: .pair)
        #expect(PilotReply.current(in: mixed + [correction], decision: .pair) == correction)
        #expect(PilotReply.current(in: mixed + [correction]) == old)
    }
}

extension PrototypeLabTests {
    @Test func closeLookFiltersWithoutChangingSortOrPicks() {
        let model = CutModel()
        let initial = model.selected
        var filter = CloseLookFilter()
        #expect(filter.photos(in: model.frames).map(\.id) == CutModel.moments.flatMap(\.ids))
        filter.minimum = 90
        let time = filter.photos(in: model.frames)
        #expect(time.map(\.id) == [12, 0, 1, 2, 3, 6, 4, 5])
        #expect(model.selected == initial)
        #expect(!initial.contains(12))
        model.toggle(12)
        filter.chronological = false
        #expect(filter.photos(in: model.frames).map(\.id) == [0, 1, 2, 3, 4, 12, 5, 6])
        filter.minimum = 95
        #expect(filter.photos(in: model.frames).map(\.id) == [0, 1, 2])
        filter.minimum = 0
        #expect(!filter.chronological)
        #expect(filter.photos(in: model.frames).count == 24)
        #expect(model.selected == initial.union([12]))
        #expect(CutModel().selected == initial)
        #expect(Set(model.frames.map(\.scoreNote)).count == 24)
        #expect(model.frames.allSatisfy { $0.scoreNote.count > $0.reason.count })
    }

    @Test func inspectionKeepsEarlierVotesDistinct() throws {
        let earlier = PilotReply(.pick, variant: .cut, note: "", live: false, decision: .pair)
        let a = PilotReply(.pick, variant: .originalCut, note: "", live: false, decision: .inspection)
        let b = PilotReply(.comment, variant: .closeLook, note: "Sample", live: false, decision: .inspection)
        let replies = try JSONDecoder().decode([PilotReply].self, from: JSONEncoder().encode([earlier, a, b]))
        #expect(CameraDecision.inspection.variants == [.originalCut, .closeLook])
        #expect(CameraDecision.inspection.revision == "look-5bc458d092f1")
        #expect(a.detail["decision"] as? String == "camera.review.second-round")
        #expect(a.detail["variant"] as? String == "A")
        #expect(b.detail["variant"] as? String == "B")
        #expect(b.detail["comment_on"] as? String == "B")
        #expect(b.title == "Comment · Close Look")
        #expect(replies.filter(CameraDecision.inspection.contains) == [a, b])
        #expect(PilotReply.current(in: replies, decision: .inspection) == a)
        #expect(PilotReply.current(in: replies, decision: .pair) == earlier)
    }
}

extension PrototypeLabTests {
    private func pipeline(_ names: [String], revision: String = "trial-01") -> CameraDecision {
        .experiment(LabExperiment(id: "photos.pipeline", revision: revision, heading: "Trial",
                                  question: "Which flow?", task: "Inspect the same samples.",
                                  variants: names.map { .init(id: $0, title: $0.capitalized) }) { Text($0) })
    }

    @Test func stableVariantKeysRemainIndependentOfOrderAndLetter() throws {
        let names = ["contact", "stack", "proof", "shelf", "roll"]
        let three = pipeline(Array(names.prefix(3)))
        let five = pipeline(names, revision: "trial-02")
        let proof = three.variants[2]
        let roll = five.variants[4]
        #expect(three.badge(proof) == "C")
        #expect(five.badge(roll) == "E")
        #expect(three.id != five.id)
        let reply = PilotReply(.pick, variant: roll, note: "Sample", live: false, decision: five, commentOn: proof)
        #expect(reply.detail["decision"] as? String == "photos.pipeline")
        #expect(reply.detail["revision"] as? String == "trial-02")
        #expect(reply.detail["variant"] as? String == "roll")
        #expect(reply.detail["comment_on"] as? String == "proof")
        #expect(reply.title == "Pick · Roll")
        let stored = try JSONEncoder().encode(reply)
        #expect(try JSONDecoder().decode(PilotReply.self, from: stored) == reply)
        #expect(PilotReply.current(in: [reply], decision: three) == nil)
        #expect(PilotReply.current(in: [reply], decision: .inspection) == nil)
        let more = pipeline(["roll", "proof", "one", "two", "three", "four"])
        #expect(more.variants.first == roll)
        #expect(more.badge(roll) == "A")
        #expect(more.badge(more.variants[5]) == "F")
        #expect(more.variants[0].wireID == "roll")
        let none = PilotReply(.neither, variant: roll, note: "", live: false, decision: five)
        #expect(none.detail["variant"] is NSNull)
        #expect(PilotReply.current(in: [reply, none], decision: five) == none)
    }

    @Test func voiceContextAndLegacyDeliveryRemainDistinct() throws {
        let flow = pipeline(["start", "contact", "proof"])
        var trace = LabTrace()
        trace.visit(.source, seconds: 0)
        trace.visit(.review, seconds: 4)
        let reply = PilotReply(.comment, variant: flow.variants[2], note: try #require(trace.comment("Sample")),
                               live: false, decision: flow)
        #expect(reply.detail["variant"] as? String == "proof")
        #expect(reply.detail["comment_on"] as? String == "proof")
        #expect(reply.note == "Sample\n\n0:00 Source → 0:04 Review")
        let original = try JSONDecoder().decode(GalleryVariant.self, from: Data(#""The Cut""#.utf8))
        #expect(original == .cut)
        for decision in [CameraDecision.inspection, .pair, .rounds, .marks] {
            #expect(decision.variants.map(\.wireID) == ["A", "B"])
            #expect(!decision.contains(reply))
        }
    }
}
