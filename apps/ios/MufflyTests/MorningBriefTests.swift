import Foundation
import Testing
@testable import Muffly

@MainActor
struct MorningBriefTests {
    @Test func everyPairFitsAndTheTabsAreIndependent() {
        for first in BriefPlan.Item.allCases {
            for second in BriefPlan.Item.allCases where first != second {
                var plan = BriefPlan()
                plan.toggle(first)
                plan.confirm()
                #expect(!plan.ready)
                var copy = plan
                plan.toggle(second)
                #expect(plan.available.isEmpty)
                #expect(plan.start(first) == "8:50")
                #expect(plan.start(second) == "8:\(50 + first.minutes)")
                #expect(plan.remaining == 10 - first.minutes - second.minutes)
                plan.confirm()
                plan.toggle(first)
                #expect(plan.ready && plan.picks == [first, second])
                plan.edit()
                plan.toggle(first)
                #expect(plan.start(second) == "8:50")
                copy.toggle(first)
                #expect(copy.remaining == 10 && plan.picks == [second])
            }
        }
    }

    @Test func briefJournalDoesNotChangeThePhotoDecision() throws {
        let decision = CameraDecision.experiment(.morningBrief)
        #expect(CameraDecision.allCases.contains(decision))
        #expect(decision.variants.map(\.wireID) == ["focus", "lineup"])
        let reply = PilotReply(.pick, variant: decision.variants[1], note: "Test", live: false,
                               decision: decision, commentOn: decision.variants[0])
        #expect(reply.detail["decision"] as? String == "home.brief")
        #expect(reply.detail["revision"] as? String == "ten-minutes-v1")
        #expect(reply.detail["variant"] as? String == "lineup")
        #expect(reply.detail["comment_on"] as? String == "focus")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = PilotJournal(owner: nil, root: root)
        _ = try journal.record(reply)
        let saved = try journal.read()
        #expect(PilotReply.current(in: saved, decision: decision)?.title == "Pick · Lineup")
        #expect(PilotReply.current(in: saved, decision: .experiment(.photoPipeline)) == nil)
    }
}
