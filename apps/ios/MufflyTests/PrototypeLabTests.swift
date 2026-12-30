import Foundation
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
