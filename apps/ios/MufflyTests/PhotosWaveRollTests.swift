import Testing
@testable import Muffly

struct PhotosWaveRollTests {
    private func stalled() -> PhotosWaveRoll {
        var roll = PhotosWaveRoll()
        roll.connect()
        roll.advanceCopy()
        roll.advanceCopy()
        roll.finishPreviews()
        roll.finishRAWs()
        return roll
    }

    @Test func interruptedCopyResumesOnlyUnverifiedRAWsOnTheSameCard() {
        var roll = PhotosWaveRoll()
        #expect(roll.source == nil && roll.frames.isEmpty && !roll.allVerified)
        roll.connect()
        #expect(roll.frames.map(\.id) == Array(1...12))
        #expect(roll.copyingAllowed)
        roll.advanceCopy()
        let partial = roll.frames
        #expect(roll.verifiedCount == 4 && !roll.allVerified)
        roll.disconnect()
        roll.advanceCopy()
        roll.finishPreviews()
        roll.lock()
        #expect(roll.frames == partial)
        roll.connect(.init(card: "B2"))
        roll.advanceCopy()
        #expect(roll.differentCard && roll.frames == partial)
        roll.nextDay()
        roll.connect()
        roll.advanceCopy()
        #expect(roll.allVerified && !roll.copyingAllowed && roll.previewCount == 4)
        #expect(roll.history.contains { $0.contains("verified 8 new RAWs") })
        let verified = roll.frames
        roll.disconnect()
        roll.connect()
        roll.advanceCopy()
        #expect(roll.frames == verified && Set(roll.frames.map(\.id)).count == 12)
    }

    @Test func networkGatesBothUploadQueuesAndDoesNotLoseProgress() {
        var roll = PhotosWaveRoll()
        #expect(roll.wifi && !roll.cellular)
        roll.setNetwork(wifi: false, cellular: false)
        roll.connect()
        roll.advanceCopy()
        roll.advanceCopy()
        roll.disconnect()
        roll.finishPreviews()
        #expect(roll.allVerified && roll.stage == .previews && roll.previewCount == 0)
        #expect(roll.requested.isEmpty && roll.secondsLeft == nil)
        roll.setNetwork(wifi: true, cellular: false)
        #expect(roll.previewCount == 4 && roll.secondsLeft == 2)
        roll.setNetwork(wifi: false, cellular: false)
        let count = roll.history.count
        roll.setNetwork(wifi: false, cellular: false)
        roll.finishPreviews()
        #expect(roll.previewCount == 4 && roll.history.count == count)
        roll.setNetwork(wifi: false, cellular: true)
        roll.keepAwake = true
        roll.finishPreviews()
        #expect(roll.stage == .raws && roll.previewCount == 12 && roll.source == nil)
        #expect(roll.mbps == 12 && roll.secondsLeft == 267)
        let partial = roll.frames
        roll.setNetwork(wifi: false, cellular: false)
        roll.finishRAWs()
        roll.finishPreviews()
        #expect(roll.secondsLeft == nil && !roll.transferring && roll.frames == partial)
        roll.setNetwork(wifi: true, cellular: false)
        #expect(roll.rawSentCount == 2 && roll.secondsLeft == 160 && roll.keepAwake)
        roll.wifiPace = .home
        #expect(roll.mbps == 400 && roll.secondsLeft == 8 && roll.frames == partial)
        roll.finishRAWs()
        #expect(roll.stage == .edit && roll.secondsLeft == nil && !roll.transferring && !roll.keepAwake)
        #expect(roll.previewCount == 12 && roll.rawSentCount == 10)
    }

    @Test func tenRequestedByDotSixEditedTwoKeptOnlyAtOwnerLock() {
        var roll = PhotosWaveRoll()
        roll.connect()
        roll.advanceCopy()
        roll.advanceCopy()
        #expect(roll.verifiedCount == 12 && roll.requested.isEmpty)
        roll.disconnect()
        roll.finishPreviews()
        #expect(roll.previewCount == 12 && roll.rawSentCount == 2)
        #expect(roll.requested.map(\.id) == Array(1...10))
        #expect(roll.frames.filter { $0.consideration == .alternative }.map(\.id) == Array(7...10))
        #expect(roll.frames.filter { $0.consideration == .previewOnly }.map(\.id) == [11, 12])
        roll.toggle(1)
        roll.lock()
        let partial = roll.frames
        roll.nextDay()
        roll.connect()
        #expect(roll.frames == partial && roll.picks.isEmpty && roll.cameraPlan.isEmpty)
        roll.finishRAWs()
        let sent = roll.frames
        roll.finishRAWs()
        #expect(roll.frames == sent && roll.frames.filter(\.rawSent).map(\.id) == Array(1...10))
        #expect(roll.frames.filter { $0.work == .noEdit }.map(\.id) == Array(7...12))
        roll.retryEdits([2, 5])
        #expect(roll.frames.filter { $0.work == .edited }.map(\.id) == Array(1...6))
        for id in [2, 5, 7, 11] { roll.toggle(id) }
        roll.disconnect()
        roll.connect()
        #expect(roll.picks == [2, 5] && roll.cameraPlan.isEmpty)
        #expect(roll.frames.allSatisfy { $0.outcome == .pending && !$0.eligibleOnMatch })
        roll.lock()
        #expect(roll.cameraPlan.isEmpty && roll.requested.count == 10)
        #expect(roll.frames.filter { $0.outcome == .rejected }.map(\.id) == [1, 3, 4, 6, 7, 8, 9, 10, 11, 12])
        roll.nextDay()
        roll.connect()
        #expect(roll.savedCount == 1 && roll.cameraPlan.count == 11 && !roll.cameraPlan.contains(5))
        roll.retrySave(5)
        #expect(!roll.cameraPlan.contains(5))
        roll.verifySave(5)
        #expect(roll.savedCount == 2 && roll.cameraPlan.count == 12 && roll.verifiedCount == 12)
    }

    @Test func repairsTouchOnlyStalledEditsAndDraftSurvivesReopening() {
        var roll = stalled()
        #expect(roll.stalled.map(\.id) == [2, 5])
        let original = roll.frames
        roll.toggle(1)
        roll.lock()
        roll.verifySave(1)
        #expect(!roll.locked && roll.picks.isEmpty && roll.frames == original)
        roll.retryEdits([1, 2, 8, 99])
        #expect(roll.stalled.map(\.id) == [5])
        let count = roll.history.count
        roll.retryEdits([2])
        roll.finishPreviews()
        #expect(roll.history.count == count)
        roll.retryEdits([2, 5])
        #expect(roll.stage == .choose)
        #expect(roll.frames.filter { $0.work == .edited }.map(\.id) == Array(1...6))
        #expect(roll.frames.filter { ![2, 5].contains($0.id) } == original.filter { ![2, 5].contains($0.id) })
        roll.toggle(3)
        roll.toggle(5)
        roll.toggle(3)
        roll.toggle(7)
        roll.nextDay()
        roll.connect()
        #expect(roll.day == 2 && roll.picks == [5] && roll.cameraPlan.isEmpty)
        #expect(roll.frames.allSatisfy { $0.outcome == .pending && !$0.eligibleOnMatch })
    }

    @Test func everyDraftLocksOnceAndEachKeepRequiresItsOwnReceipt() throws {
        for mask in 0..<64 {
            var roll = stalled()
            roll.retryEdits([2, 5])
            let chosen = (1...6).filter { mask & (1 << ($0 - 1)) != 0 }
            for id in chosen { roll.toggle(id) }
            roll.lock()
            let locked = roll.frames
            roll.toggle(1)
            roll.lock()
            roll.connect()
            #expect(roll.stage == .save && roll.frames == locked && roll.cameraPlan.isEmpty)
            #expect(roll.picks == Set(chosen))
            #expect(roll.frames.filter { $0.outcome == .rejected }.map(\.id) == (1...12).filter { !chosen.contains($0) })
            roll.nextDay()
            #expect(roll.frames == locked)
            roll.connect()
            if let failure = chosen.max() {
                let frame = try #require(roll.outstanding)
                #expect(frame.id == failure && frame.outcome == .failed)
                #expect(!frame.eligibleOnMatch && roll.cameraPlan.count == 11)
                roll.verifySave(failure) // A missing download cannot yield a receipt.
                #expect(roll.frames == locked)
                roll.retrySave(failure)
                roll.retrySave(failure)
                roll.verifySave(12)
                #expect(roll.outstanding?.outcome == .downloaded && !roll.cameraPlan.contains(failure))
                roll.nextDay()
                #expect(roll.completedCheckDay == nil && roll.cameraPlan.isEmpty)
                roll.connect()
                #expect(!roll.cameraPlan.contains(failure))
                roll.verifySave(failure)
                #expect(roll.frames.filter { $0.id != failure } == locked.filter { $0.id != failure })
            }
            #expect(roll.outstanding == nil && roll.cameraPlan == Array(1...12))
            #expect(Set(roll.frames.compactMap(\.receipt)).count == chosen.count)
            #expect(roll.frames.filter { $0.receipt != nil }.map(\.id) == chosen)
            roll.disconnect()
            #expect(roll.completedCheckDay == roll.day && roll.cameraPlan.isEmpty && roll.verifiedCount == 12)
        }
    }

    @Test func sameNumbersOnAnotherSourceDoNotInheritDecisions() {
        var roll = stalled()
        roll.retryEdits([2, 5])
        roll.toggle(1)
        roll.toggle(6)
        roll.lock()
        let previous = roll.frames
        for wrong in [PhotosWaveRoll.Source(camera: "Sony-B"), .init(card: "B2"), .init(manifest: "roll-02")] {
            roll.disconnect()
            roll.connect(wrong)
            #expect(roll.differentCard && roll.cameraPlan.isEmpty && roll.frames == previous)
        }
        roll.nextDay()
        roll.connect()
        #expect(roll.cameraPlan == Array(1...5) + Array(7...12))
    }
}
