import Testing
@testable import Muffly

struct PhotosIrisTests {
    private typealias Roll = PhotosIrisRoll

    private func sampleToStall() -> Roll {
        var roll = Roll()
        roll.connect()
        for _ in 0..<5 { roll.advance() }
        return roll
    }

    @Test func cableAndSourceGuards() {
        var roll = Roll()
        roll.advance()
        #expect(roll.verified.isEmpty)
        roll.connect()
        #expect(roll.needsCable)
        roll.advance()
        #expect(roll.verified == [1, 2, 3, 4])
        roll.unplug()
        roll.advance()
        roll.nextDay()
        roll.connect(Roll.Card(id: "B"))
        roll.advance()
        #expect(roll.wrongCard)
        #expect(roll.verified.count == 4)
        var altered = Roll.Card()
        altered.frames[1] = "other-content"
        roll.connect(altered)
        roll.advance()
        #expect(roll.verified.count == 4)
        roll.connect()
        roll.advance()
        #expect(!roll.needsCable)
        #expect(roll.verified == Set(Roll.originals))
        #expect(roll.uploaded.count == 4)
        roll.unplug()
        roll.advance()
        #expect(roll.uploaded == Set(Roll.originals))
        #expect(roll.phase == .rawUpload)
    }

    @Test func wifiAndRawRequestsAreIndependentOfChoices() {
        var roll = Roll()
        roll.wifi = false
        roll.connect()
        roll.advance()
        roll.advance()
        roll.advance()
        #expect(roll.phase == .upload)
        #expect(roll.uploaded.isEmpty)
        roll.cellular = true
        roll.advance()
        #expect(roll.rawSecondsLeft == 128)
        roll.cellular = false
        roll.advance()
        #expect(roll.rawSecondsLeft == nil)
        #expect(roll.rawSent == [1, 2])
        roll.wifi = true
        roll.fastWiFi = true
        roll.keepAwake = true
        #expect(roll.rawSecondsLeft == 13)
        roll.advance()
        #expect(roll.rawSent == Set(1...10))
        #expect(roll.uploaded == Set(1...12))
        #expect(roll.keeps.isEmpty)
        #expect(!Roll.originals.contains(where: roll.eligible))
    }

    @Test func recoveryIsTargetedAndLockRequiresAllSixDecisions() {
        var roll = sampleToStall()
        #expect(roll.failures == [2, 5])
        let before = roll.log
        roll.retryEdits([1, 6, 12])
        #expect(roll.log == before)
        roll.retryEdits([2, 2, 1])
        #expect(roll.failures == [5])
        roll.nextDay()
        roll.retryEdits(Roll.originals)
        #expect(roll.edited == Set(1...6))
        roll.mark(7, .keep)
        roll.mark(2, .keep)
        roll.mark(2, nil)
        for id in [1, 3, 4, 5, 6] { roll.mark(id, .reject) }
        roll.lock()
        #expect(roll.phase == .choose)
        #expect(roll.undecided == [2])
        #expect(roll.keeps.isEmpty)
        #expect(roll.receipts.isEmpty)
    }

    @Test func twoKeepsOneMissingSaveAndRematchedCard() {
        var roll = sampleToStall()
        roll.retryEdits(roll.failures)
        for id in Roll.shortlist { roll.mark(id, [1, 3].contains(id) ? .keep : .reject) }
        #expect(roll.ready)
        #expect(roll.rawSent.count == 10)
        #expect(!Roll.originals.contains(where: roll.eligible))
        roll.lock()
        roll.mark(1, .reject)
        roll.mark(7, .keep)
        #expect(roll.keeps == [1, 3])
        #expect(roll.rejects.count == 10)
        #expect(roll.receipts.keys.sorted() == [1])
        #expect(!Roll.originals.contains(where: roll.eligible))
        let receipt = roll.receipts[1]
        roll.nextDay()
        #expect(roll.missing == [3])
        var changed = Roll.Card()
        changed.frames[12] = "changed"
        roll.connect(changed)
        #expect(!Roll.originals.contains(where: roll.eligible))
        roll.connect()
        #expect(Roll.originals.filter(roll.eligible).count == 11)
        #expect(!roll.eligible(3))
        roll.retrySave(3)
        #expect(roll.receipts[1] == receipt)
        #expect(roll.receipts[3] == "A-03 • Day 2")
        #expect(roll.missing.isEmpty)
        #expect(Roll.originals.allSatisfy(roll.eligible))
        let final = roll.log
        roll.retrySave(3)
        roll.retrySave(8)
        roll.retryEdits([2, 5])
        roll.lock()
        #expect(roll.log == final)
        roll.unplug()
        #expect(!Roll.originals.contains(where: roll.eligible))
        #expect(roll.verified.count == 12)
    }

    @Test func interruptedEditsAndOfflineConfirmationCanResume() {
        var roll = sampleToStall()
        roll.wifi = false
        roll.retryEdits(roll.failures)
        #expect(roll.failures == [2, 5])
        roll.wifi = true
        roll.retryEdits(roll.failures)
        for id in Roll.shortlist { roll.mark(id, id == 5 ? .keep : .reject) }
        roll.wifi = false
        roll.lock()
        #expect(roll.ready)
        #expect(roll.receipts.isEmpty)
        roll.nextDay()
        roll.mark(2, .keep)
        #expect(roll.keeps == [2, 5])
        roll.mark(2, .reject)
        #expect(roll.keeps == [5])
        roll.wifi = true
        roll.lock()
        #expect(roll.missing == [5])
        roll.wifi = false
        roll.retrySave(5) // This edit already downloaded.
        #expect(roll.receipts.keys.sorted() == [5])
        #expect(!roll.eligible(5))
    }

    @Test func everySelectionHasExactlyTwelveOutcomes() {
        for mask in 0..<64 {
            var roll = sampleToStall()
            roll.retryEdits(roll.failures)
            for id in Roll.shortlist {
                roll.mark(id, (mask & (1 << (id - 1))) == 0 ? .reject : .keep)
            }
            roll.lock()
            roll.connect()
            #expect(roll.keeps.count == mask.nonzeroBitCount)
            #expect((roll.keeps + roll.rejects).sorted() == Roll.originals)
            #expect(roll.missing.count == (mask == 0 ? 0 : 1))
            #expect(Roll.originals.filter(roll.eligible).count == 12 - roll.missing.count)
            if let missing = roll.missing.first { roll.retrySave(missing) }
            #expect(Set(roll.receipts.keys) == Set(roll.keeps))
            #expect(roll.verified.count == 12)
        }
    }
}
