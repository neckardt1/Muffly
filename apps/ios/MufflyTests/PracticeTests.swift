import Foundation
import Testing
@testable import Muffly

struct PracticeTests {
    @Test func revealAndDurableReplay() throws {
        let item = PracticeItem(round_id: "round", event_id: "event", card_id: "card", item_kind: "review",
                                front: "Fixture", opportunity_id: nil, back: "Answer", due_at: nil, finished_at: nil,
                                revision: 2, position: 0, returning_card: nil, paired_action: false,
                                answer: nil, answered_at: nil)
        var state = PracticeState(round: PracticeRound(items: [item], waiting: nil, undo: nil, repeats: 0))
        let hidden = state.answer(item.id, "medium")
        #expect(!hidden)
        state.revealed = item.id
        let invalid = state.answer(item.id, "yes")
        #expect(!invalid)
        let graded = state.answer(item.id, "medium")
        #expect(graded)
        let repeated = state.answer(item.id, "hard")
        #expect(!repeated)
        let saved = try JSONDecoder().decode(PracticeState.self, from: JSONEncoder().encode(state))
        let answer = try #require(saved.pending.first)
        #expect(answer.timestamp.hasSuffix("Z"))
        #expect(answer.timestamp == state.pending.first?.timestamp)
        #expect(answer.fields["review_id"] as? String == item.id)
        #expect(saved.current == nil)
        #expect(saved.pending.count == 1)
    }
}
