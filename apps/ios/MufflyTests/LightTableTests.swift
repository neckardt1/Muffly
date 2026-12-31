import Testing

@testable import Muffly

@MainActor
struct LightTableTests {
    @Test func jumpAndSortKeepTheEditorialVerdictSeparateFromChecks() {
        var table = LightTableSession()
        #expect(table.ordered == CoastRoll().sorted)
        #expect(table.current.picks == Set(0..<12))
        #expect(table.ordered[5].id == 12)  // A high score need not be a sure pick.
        table.step(in: table.ordered.filter { $0.band == .maybe })
        #expect(table.focus == 12)
        table.toggle(table.focus)
        table.byTime = true
        #expect(table.ordered.map(\.minute) == table.frames.map(\.minute).sorted())
        #expect(table.focus == 12)
        #expect(table.review.count == 13)
        #expect(table.frames[12].band == .maybe)
        let low = table.ordered.filter { $0.band == .low }
        table.step(in: low)
        #expect(table.focus == 20)
        table.step(in: low, backward: true)
        #expect(table.focus == 23)
        table.step(in: low)
        #expect(table.focus == 20)
        #expect(table.changes.isEmpty)
    }

    @Test func newSelectionComparesAgainstActualChecksAndUndoRestoresThem() throws {
        var table = LightTableSession()
        table.byTime = true
        table.toggle(0)
        table.toggle(12)
        let manual = table.current
        let top = try #require(table.proposal("  Pick top 3! "))
        #expect(table.current == manual)
        table.apply(top)
        #expect(table.current.picks == Set([0, 1, 2]))
        #expect(table.focus == 0)
        #expect(table.change(0) == .added)
        #expect(table.change(12) == .removed)
        #expect(table.change(2) == nil)
        #expect(table.changes.count == 11)
        table.step(in: table.changes)
        #expect(table.change(table.focus) == .removed)
        table.toggle(12)
        #expect(table.changes.count == 10)
        table.undo()
        #expect(table.current == manual)
        #expect(table.previous.isEmpty)
    }

    @Test func wholeRollEditsAndSelectionsComposeWithoutMutatingPriorRounds() throws {
        var table = LightTableSession()
        table.toggle(15)
        let manual = table.current
        let art = try #require(table.proposal("Make it more artsy"))
        table.apply(art)
        #expect(table.current.look == .artsy)
        #expect(table.current.picks == manual.picks)
        #expect(table.changes.count == 24)
        #expect(table.change(23) == .edited)
        let top = try #require(table.proposal("top 6"))
        table.apply(top)
        #expect(table.review.map(\.id) == [0, 1, 2, 3, 4, 12])
        #expect(table.current.look == .artsy)
        #expect(table.change(12) == .added)
        #expect(table.change(0) == nil)
        table.undo()
        #expect(table.current == art)
        table.undo()
        #expect(table.current == manual)
        #expect(LightTableSession().current.picks.count == 12)
    }

    @Test func directionsAreBoundedAndUnknownPromptsNeverRun() {
        let table = LightTableSession()
        for text in ["", "Top 0", "Top -3", "Top 25", "top 3.5", "top 3 except portraits", "upload these"] {
            #expect(table.proposal(text) == nil)
        }
        #expect(table.proposal("Top 24")?.picks.count == 24)
        #expect(table.proposal("Include optional")?.picks == Set(0..<20))
        #expect(table.proposal("Sure picks")?.picks == table.current.picks)
        #expect(table.proposal("Black & white")?.look == .mono)
        #expect(table.proposal("Original color")?.look == .original)
    }

    @Test func removingReviewPrintsKeepsFocusValidThroughTheLastPick() throws {
        var table = LightTableSession()
        let top = try #require(table.proposal("Top 3"))
        table.apply(top)
        table.focus = 1
        table.removeFromReview()
        #expect(table.focus == 2)
        table.removeFromReview()
        #expect(table.focus == 0)
        table.removeFromReview()
        #expect(table.review.isEmpty)
        #expect(table.frames.indices.contains(table.focus))
        table.undo()
        #expect(table.review.count == 12)
    }
}
