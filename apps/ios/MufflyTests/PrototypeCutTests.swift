import Foundation
import Testing
@testable import Muffly

@MainActor
struct PrototypeCutTests {
    private let width: CGFloat = 440

    private func plan(_ model: CutModel) -> CutPlan {
        CutPlan(sections: model.sections, width: width) { model.band($0) == .picks }
    }

    /// Every photo is placed exactly once, on screen horizontally, and never on top of another.
    private func expectWholeSet(_ model: CutModel) {
        #expect(model.order.sorted() == Array(0..<24))
        let tiles = plan(model).tiles
        #expect(tiles.count == 24)
        let rects = Array(tiles.values)
        for (index, rect) in rects.enumerated() {
            #expect(rect.width > 0 && rect.height > 0)
            #expect(rect.minX >= 0 && rect.maxX <= width + 0.5)
            #expect(rects.dropFirst(index + 1).allSatisfy { !$0.insetBy(dx: 0.5, dy: 0.5).intersects(rect) })
        }
    }

    @Test func firstCutSelectsOnlyTheSurePicksAndShowsThemLarger() {
        let model = CutModel()
        #expect(model.selected == Set(0..<12))
        #expect(model.sorts == [.score, .time])
        #expect(model.sections.map(\.title) == ["Picks", "Optional", "Unlikely"])
        #expect(model.sections.map(\.ids.count) == [12, 8, 4])
        // A high-scoring optional frame stays optional and unselected.
        #expect(model.band(12) == .maybe)
        #expect(!model.selected.contains(12))
        expectWholeSet(model)
        let tiles = plan(model).tiles
        #expect(tiles[0]!.width > tiles[12]!.width * 1.9)
    }

    @Test func timeOrderReadsChronologicallyInMoments() {
        let model = CutModel()
        model.sort = .time
        #expect(model.sections.count == CutModel.moments.count)
        #expect(model.order == model.frames.sorted { $0.minute < $1.minute }.map(\.id))
        expectWholeSet(model)
        let tiles = plan(model).tiles
        for (earlier, later) in zip(model.order, model.order.dropFirst()) {
            let (a, b) = (tiles[earlier]!, tiles[later]!)
            #expect(b.minY > a.minY || (b.minY == a.minY && b.minX > a.minX))
        }
        #expect(model.selected == Set(0..<12))
    }

    @Test func storyRowsNeverReorderOrOverfill() {
        for count in 0...9 {
            let ids = Array(0..<count)
            let rows = CutPlan.rows(ids) { $0.isMultiple(of: 2) }
            #expect(rows.flatMap { $0 } == ids)
            #expect(rows.allSatisfy { row in row.reduce(0) { $0 + ($1.isMultiple(of: 2) ? 2 : 1) } <= 5 })
        }
    }

    @Test func artsyRecutShowsWhatChanged() {
        let model = CutModel()
        #expect(model.recut("Make it more artsy") == .applied)
        #expect(model.current == 1)
        #expect(model.round.look == .film)
        #expect(model.sort == .changes)
        #expect(model.selected == Set([3, 9, 23, 1, 19, 15, 12, 6]))
        #expect(model.added == Set([12, 15, 19, 23]))
        #expect(model.removed == Set([0, 2, 4, 5, 7, 8, 10, 11]))
        #expect(model.sections.map(\.title) == ["Added", "Left out", "Still in", "Not picked either time"])
        expectWholeSet(model)
    }

    @Test func changesStayPutWhileTheSelectionIsEdited() {
        let model = CutModel()
        model.recut("make it more artsy")
        let groups = model.sections
        model.toggle(0)
        model.toggle(12)
        #expect(model.sections == groups)
        #expect(model.selected.contains(0))
        #expect(!model.selected.contains(12))
    }

    @Test func handEditsSurviveARecut() {
        let model = CutModel()
        model.toggle(14)
        model.toggle(3)
        model.recut("make it more artsy")
        #expect(model.selected.contains(14))
        #expect(!model.selected.contains(3))
        // Changing your mind clears the override for the next cut.
        model.toggle(14)
        model.recut("just the people")
        #expect(!model.selected.contains(14))
    }

    @Test func aLookOnlyAskKeepsTheSelectionAndOffersNoEmptyChangesView() {
        let model = CutModel()
        model.toggle(0)
        let before = model.selected
        #expect(model.recut("Black and white") == .applied)
        #expect(model.round.look == .mono)
        #expect(model.selected == before)
        #expect(model.added.isEmpty && model.removed.isEmpty)
        #expect(model.sort == .score)
        #expect(model.sorts == [.score, .time])
    }

    @Test func tighterNarrowsTheCurrentPicksWithoutAddingAny() {
        let model = CutModel()
        model.recut("Tighter, top 6")
        #expect(model.selected == Set([0, 1, 2, 3, 4, 5]))
        #expect(model.added.isEmpty)
        #expect(model.removed == Set(6..<12))

        let larger = CutModel()
        larger.recut("top 14")
        #expect(larger.selected.count == 14)
        #expect(Set(0..<12).isSubset(of: larger.selected))

        let spelled = CutModel()
        spelled.recut("just the best three")
        #expect(spelled.selected == Set([0, 1, 2]))
    }

    @Test(arguments: ["sepia vibes please", "don't make it artsy", "less moody", "no dogs", "   "])
    func anAskItCannotHonorChangesNothing(_ ask: String) {
        let model = CutModel()
        model.toggle(12)
        let selected = model.selected
        #expect(model.recut(ask) == .unknown)
        #expect(model.rounds.count == 1)
        #expect(model.selected == selected)
        #expect(model.sort == .score)
    }

    @Test func repeatingTheSameAskAddsNoRound() {
        let model = CutModel()
        model.recut("make it more artsy")
        #expect(model.recut("make it more artsy") == .unchanged)
        #expect(model.rounds.count == 2)
    }

    @Test func noPeopleMeansScenery() {
        let model = CutModel()
        model.recut("no people please")
        #expect(model.selected == Set([1, 3, 9, 11, 8, 13, 18, 15]))
    }

    @Test func roundsKeepTheirOwnSelectionAndRecuttingAnEarlierOneReplacesWhatFollowed() {
        let model = CutModel()
        model.recut("make it more artsy")
        model.recut("just the people")
        let people = model.selected
        model.show(round: 0)
        #expect(model.selected == Set(0..<12))
        #expect(model.sort == .score)
        model.show(round: 2)
        #expect(model.selected == people)
        model.show(round: 9)
        #expect(model.current == 2)
        model.show(round: 0)
        model.recut("black and white")
        #expect(model.rounds.map(\.ask) == [nil, "black and white"])
    }

    @Test func longAsksAreShortenedOnTheRoundChip() {
        let model = CutModel()
        model.recut("please make the whole set feel much more artsy and calm")
        #expect(model.round.name.count <= 30)
        #expect(model.round.name.hasSuffix("…”"))
    }
}
