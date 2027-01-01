import CoreGraphics
import Foundation
import Testing
@testable import Muffly

private extension PhotosCedarRoll {
    /// Lets simulated time pass until the roll reaches a stage.
    mutating func run(to target: Stage) {
        var limit = 4000
        while stage != target, isBusy, limit > 0 {
            tick(0.05)
            limit -= 1
        }
    }

    /// Lets simulated time pass until nothing more happens by itself.
    mutating func settle() {
        var limit = 8000
        while isBusy, limit > 0 {
            tick(0.05)
            limit -= 1
        }
    }

    /// A roll with every edit ready and nothing picked yet.
    static func readyToChoose() -> PhotosCedarRoll {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .stalled)
        roll.retryEdits(roll.stalled)
        roll.run(to: .choosing)
        return roll
    }

    mutating func pick(keeping keeps: Set<Int>) {
        for frame in candidates { choose(keeps.contains(frame.id) ? .keep : .reject, for: frame.id) }
    }

    var ids: [Int] { frames.map(\.id) }
    /// Copies, previews, RAWs, edits and saves finished so far.
    var work: [Int] {
        let counts: [KeyPath<PhotosCedarFrame, Int>] = [\.copies, \.previews, \.raws, \.edits, \.saves]
        return counts.map { count in frames.reduce(0) { $0 + $1[keyPath: count] } }
    }
    var neverDuplicated: Bool { frames.allSatisfy { $0.copies <= 1 && $0.previews <= 1 && $0.raws <= 1 && $0.edits <= 1 && $0.saves <= 1 } }
}

struct PhotosCedarTests {
    @Test func earlyUnplugResumesWithoutDuplicates() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .copying)
        #expect(roll.stage == .copying)
        while roll.verifiedCount < 5 { roll.tick(0.05) }
        roll.tick(0.2)
        #expect(roll.frames[5].copied > 0)

        roll.unplug()
        #expect(roll.stage == .interrupted)
        #expect(roll.verifiedCount == 5)
        #expect(roll.frames[5].copied == 0)

        roll.plugIn()
        roll.run(to: .copying)
        #expect(roll.stage == .copying)
        #expect(roll.verifiedCount == 5)
        while roll.link == .copying { roll.tick(0.05) }
        #expect(roll.ids == Array(1...12))
        #expect(Set(roll.frames.map(\.fingerprint)).count == 12)
        #expect(roll.frames.allSatisfy { $0.verified && $0.copies == 1 })
    }

    @Test func cableIsFreeBeforePreviewsFinish() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        while roll.link != .idle { roll.tick(0.05) }
        #expect(roll.isVerified)
        #expect(roll.frames.contains { $0.preview < 1 })

        roll.unplug()
        #expect(roll.stage == .uploading)
        roll.setNetwork(.cellular)
        #expect(roll.stage == .offline)
        #expect(!roll.isBusy)
        let waiting = roll
        roll.tick(5)
        #expect(roll == waiting)

        roll.setCellular(true)
        roll.run(to: .curating)
        #expect(roll.stage == .curating)
        #expect(roll.frames.allSatisfy { $0.previews == 1 })
    }

    /// Dot asks for far more than it edits, and edits more than the owner keeps. None of that decides anything.
    @Test func askingForARawIsNotAKeep() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .sending)
        #expect(roll.stage == .sending)
        #expect(roll.work == [12, 12, 0, 0, 0])
        #expect(roll.wanted.map(\.id) == Array(1...10))
        #expect(roll.frames.filter { $0.wanted == false }.map(\.id) == [11, 12])
        #expect(roll.frames.allSatisfy { $0.pick == nil && $0.outcome == nil && $0.edit == .none })
        #expect(roll.lockable.isEmpty && !roll.canLock)

        roll.run(to: .comparing)
        #expect(roll.stage == .comparing)
        #expect(roll.lockable.isEmpty)
        roll.run(to: .stalled)
        #expect(roll.shortlist.map(\.id) == Array(1...6))
        roll.retryEdits(roll.stalled)
        roll.run(to: .choosing)
        #expect(roll.work == [12, 12, 10, 6, 0])
        #expect((7...10).allSatisfy { roll[$0]?.raw == 1 && roll[$0]?.edit == PhotosCedarFrame.Edit.none && roll[$0]?.twin != nil })
        #expect((11...12).allSatisfy { roll[$0]?.raw == 0 && roll[$0]?.edit == PhotosCedarFrame.Edit.none })
        #expect(roll.frames.allSatisfy { $0.pick == nil && $0.fate == .held })
    }

    @Test(arguments: [PhotosCedarRoll.Stage.uploading, .curating, .sending, .comparing, .editing, .stalled, .choosing])
    func nothingCanBeDeletedBeforeTheLock(stage: PhotosCedarRoll.Stage) {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        if stage == .choosing { roll = .readyToChoose() } else { roll.run(to: stage) }
        #expect(roll.stage == stage)
        if stage == .choosing { roll.pick(keeping: [1, 3]) }
        for nextDay in [false, true] {
            roll.unplug()
            roll.wake(nextDay: nextDay)
            roll.plugIn()
            while roll.link == .reading { roll.tick(0.05) }
            #expect(roll.matched == Set(1...12))
            #expect(!roll.offersCleanup)
            #expect(roll.removable(includingSaved: true).isEmpty)
            roll.clearCamera(includingSaved: true)
            #expect(roll.link == .idle)
            #expect(roll.frames.allSatisfy { $0.onCamera && $0.fate == .held && $0.outcome == nil })
        }
        #expect(roll.neverDuplicated)
    }

    /// The representative day: 12 held, 10 RAWs asked for, 6 edited, 2 kept.
    @Test func twoKeepsOutOfTenRequested() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [1, 3])
        #expect(roll.lockable.count == 12 && roll.leftOut.isEmpty)
        roll.lock()
        #expect(roll.isSettled)
        #expect(roll.kept.map(\.id) == [1, 3])
        #expect(roll.marked == [2, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        roll.run(to: .unsaved)
        #expect(roll.unsaved == [3])
        #expect(roll[3]?.fate == .protected)

        roll.wake(nextDay: true)
        roll.plugIn()
        roll.run(to: .cleanup)
        #expect(roll.stage == .cleanup)
        #expect(roll.removable(includingSaved: true) == [1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        roll.declineCleanup()
        roll.retrySaves([3])
        roll.settle()
        #expect(roll.released == [1, 3])

        roll.unplug()
        roll.plugIn()
        roll.run(to: .cleanup)
        roll.clearCamera(includingSaved: false)
        roll.run(to: .finished)
        #expect(roll.stage == .finished)
        #expect(roll.frames.filter(\.onCamera).map(\.id) == [1, 3])
        #expect(roll.work == [12, 12, 10, 6, 2])
        #expect(roll.neverDuplicated)
    }

    @Test func rawsPickUpWhereTheyStopped() throws {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .sending)
        while roll.pendingRaws.count > 7 { roll.tick(0.05) }
        roll.tick(0.3)
        let partial = try #require(roll[4]?.raw)
        #expect(partial > 0 && partial < 1)

        roll.setNetwork(.cellular)
        #expect(roll.stage == .offline && !roll.isBusy)
        roll.wake(nextDay: true)
        #expect(roll[4]?.raw == partial)
        roll.rejoinWifi()
        #expect(roll.network == .vacation)
        roll.run(to: .comparing)
        #expect(roll.stage == .comparing)
        #expect(roll.work == [12, 12, 10, 0, 0])
        #expect(roll.neverDuplicated)
    }

    @Test func timeLeftFollowsTheNetwork() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .sending)
        #expect((240...260).contains(roll.megabytesLeft))
        #expect((96...104).contains(roll.secondsLeft(on: .vacation)))
        #expect(roll.secondsLeft(on: .home) * 25 == roll.secondsLeft(on: .vacation))
        func timeToSend(on network: PhotosCedarRoll.Network) -> Int {
            var copy = roll, ticks = 0
            copy.setNetwork(network)
            while copy.stage == .sending { copy.tick(0.05); ticks += 1 }
            return ticks
        }
        #expect(timeToSend(on: .home) * 4 < timeToSend(on: .vacation))
        #expect([3, 10, 54, 55, 70, 100, 240].map(PhotosCedarRoll.duration)
                == ["a few seconds", "about 10 sec", "about 50 sec", "about 1 min", "about 1 min", "about 2 min", "about 4 min"])
        for seconds in 8...600 {
            let words = PhotosCedarRoll.duration(Double(seconds)).split(separator: " ")
            let shown = (Int(words[1]) ?? 0) * (words[2] == "min" ? 60 : 1)
            #expect(abs(shown - seconds) * 3 <= seconds, "The time left is never more than a third off")
        }
    }

    @Test func holdingRawsForHomeNeverHoldsPreviews() {
        var roll = PhotosCedarRoll()
        roll.setWaitsForHome(true)
        roll.plugIn()
        roll.run(to: .waiting)
        #expect(roll.stage == .waiting && !roll.isBusy)
        #expect(roll.work == [12, 12, 0, 0, 0])
        roll.setNetwork(.home)
        #expect(roll.stage == .sending)
        roll.run(to: .stalled)
        #expect(roll.work == [12, 12, 10, 4, 0])
    }

    @Test func darkScreenPausesOnlyTheCopying() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .copying)
        while roll.verifiedCount < 6 { roll.tick(0.05) }
        roll.sleep()
        #expect(roll.isAsleep)
        roll.settle()
        #expect(roll.verifiedCount == 6)
        #expect(roll.frames.count { $0.preview >= 1 } == 6)

        roll.wakeScreen()
        roll.setKeepsAwake(true)
        roll.sleep()
        #expect(!roll.isAsleep)
        while roll.link == .copying { roll.tick(0.05) }
        #expect(roll.frames.allSatisfy { $0.copies == 1 })
    }

    /// Asking for one more edit must not keep the other photos from being locked, nor put this one at risk.
    @Test func lateRequestStaysOutOfTheLock() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.setWaitsForHome(true)
        roll.requestEdit(11)
        #expect(roll.pendingRaws.map(\.id) == [11])
        #expect(roll.stage == .choosing)
        roll.pick(keeping: [1])
        #expect(roll.stage == .picked)
        #expect(roll.leftOut == [11])
        roll.lock()
        roll.settle()
        roll.retrySaves(roll.unsaved)
        roll.settle()
        #expect(roll.stage == .waiting)
        #expect(roll[11]?.fate == .held)
        #expect(!roll.marked.contains(11))

        roll.setNetwork(.home)
        roll.run(to: .choosing)
        #expect(roll.undecided == [11])
        #expect(roll.neverDuplicated)
    }

    @Test func stallsKeepProgressAndRetryInParts() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .stalled)
        #expect(roll.stage == .stalled)
        #expect(roll.stalled == [2, 5])
        #expect(roll.stalled.allSatisfy { roll[$0]?.steps == 3 })
        #expect(roll.candidates.map(\.id) == [1, 3, 4, 6])

        roll.retryEdits([2])
        #expect(roll[2]?.steps == 3)
        roll.run(to: .stalled)
        roll.settle()
        #expect(roll.stalled == [5])
        #expect(roll[2]?.edit == .ready)

        roll.retryEdits(roll.stalled)
        roll.run(to: .choosing)
        #expect(roll.stage == .choosing)
        #expect(roll.shortlist.allSatisfy { $0.edits == 1 })
    }

    @Test func lockNeedsEveryPickAndSettlesAllTwelve() {
        var roll = PhotosCedarRoll.readyToChoose()
        for id in 1...5 { roll.choose(.keep, for: id) }
        #expect(!roll.canLock)
        #expect(roll.frames.allSatisfy { $0.outcome == nil && $0.fate == .held })

        roll.pick(keeping: [1, 3, 4, 6])
        #expect(roll.lockable.count == 12)
        let isLocked = roll.lock()
        #expect(isLocked)
        #expect(roll.kept.map(\.id) == [1, 3, 4, 6])
        #expect(roll.marked == [2, 5, 7, 8, 9, 10, 11, 12])

        roll.choose(.reject, for: 1)
        #expect(roll[1]?.outcome == .keep)
    }

    @Test func failedSaveProtectsItsOriginalUntilTheReceipt() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [1, 3, 4])
        roll.lock()
        roll.run(to: .unsaved)
        #expect(roll.stage == .unsaved)
        #expect(roll.unsaved == [3])
        #expect(roll[3]?.fate == .protected)
        #expect(roll.released == [1, 4])

        // Plugging in now offers everything except the unconfirmed photo.
        roll.unplug()
        roll.plugIn()
        roll.run(to: .cleanup)
        #expect(roll.stage == .cleanup)
        #expect(!roll.removable(includingSaved: true).contains(3))

        roll.retrySaves([3])
        roll.settle()
        #expect(roll[3]?.receipt != nil)
        #expect(roll.removable(includingSaved: true).contains(3))
        #expect(roll.kept.allSatisfy { $0.saves == 1 })
        #expect(Set(roll.kept.compactMap(\.receipt)).count == 3)
    }

    @Test func cleanupTouchesOnlyWhatWasDecided() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [1, 6])
        roll.lock()
        roll.run(to: .unsaved)
        #expect(roll.removable(includingSaved: true).isEmpty == false)
        #expect(roll.stage == .unsaved, "No cleanup until the camera is plugged in again")

        roll.wake(nextDay: true)
        roll.plugIn()
        roll.run(to: .cleanup)
        #expect(roll.stage == .cleanup)
        roll.toggleSpared(12)
        roll.clearCamera(includingSaved: false)
        while roll.link == .clearing { roll.tick(0.05) }
        #expect(roll.frames.filter { !$0.onCamera }.map(\.id) == [2, 3, 4, 5, 7, 8, 9, 10, 11])
        #expect(roll[6]?.fate == .protected)
        #expect(roll[12]?.fate == .spared)
    }

    @Test func cleanupInterruptedByUnpluggingCanContinue() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [])
        roll.lock()
        roll.unplug()
        roll.plugIn()
        roll.run(to: .cleanup)
        #expect(roll.stage == .cleanup)
        roll.clearCamera(includingSaved: false)
        while roll.clearing.count > 9 { roll.tick(0.05) }
        roll.unplug()
        #expect(roll.marked.count == 9)
        roll.plugIn()
        roll.run(to: .cleanup)
        #expect(roll.stage == .cleanup)
        #expect(roll.matched.count == 9)
        roll.clearCamera(includingSaved: false)
        roll.run(to: .finished)
        #expect(roll.stage == .finished)
    }

    @Test func differentCameraCanNeverBeCleared() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [1])
        roll.lock()
        roll.settle()
        roll.unplug()
        roll.plugIn(stranger: true)
        roll.settle()
        #expect(roll.onCard == 0)
        #expect(!roll.offersCleanup)
        roll.clearCamera(includingSaved: true)
        #expect(roll.frames.allSatisfy { $0.onCamera })
    }

    @Test func unfinishedEditsStayOutOfTheLock() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .stalled)
        roll.pick(keeping: [4])
        #expect(roll.leftOut == [2, 5])
        #expect(roll.lockable.count == 10)
        roll.lock()
        #expect(!roll.isSettled)
        #expect(roll[2]?.fate == .held)
        #expect(roll[5]?.outcome == nil)
        #expect(!roll.removable(includingSaved: true).contains(2))

        roll.settle()
        roll.retrySaves(roll.unsaved)
        roll.retryEdits([2, 5])
        roll.run(to: .choosing)
        #expect(roll.stage == .choosing)
        roll.pick(keeping: [2])
        roll.lock()
        #expect(roll.isSettled)
        roll.settle()
        #expect(roll.neverDuplicated)
    }

    @Test func editFinishingDuringTheLockIsLeftAlone() {
        var roll = PhotosCedarRoll()
        roll.plugIn()
        roll.run(to: .stalled)
        roll.pick(keeping: [1, 4])
        roll.retryEdits([2])
        roll.settle()
        #expect(roll.undecided == [2])
        #expect(!roll.canLock)

        roll.lock()
        #expect(roll.leftOut == [2, 5])
        #expect(roll[2]?.fate == .held && roll[5]?.fate == .held)
        #expect(roll.kept.map(\.id) == [1, 4])
    }

    @Test func emptiedCameraHasNothingLeftToDelete() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [])
        roll.lock()
        roll.wake(nextDay: true)
        roll.plugIn()
        roll.run(to: .cleanup)
        #expect(roll.onCard == 12)
        roll.clearCamera(includingSaved: false)
        roll.run(to: .finished)
        #expect(roll.onCard == 0)
        roll.unplug()
        roll.plugIn()
        roll.settle()
        #expect(roll.stage == .finished)
        #expect(roll.removable(includingSaved: true).isEmpty)
    }

    @Test func mainLogStaysQuiet() {
        var roll = PhotosCedarRoll.readyToChoose()
        roll.pick(keeping: [1, 3, 4, 6])
        roll.lock()
        roll.settle()
        #expect(roll.notes.filter(\.isKey).count <= 20)
        #expect(roll.notes.count > 45)
    }

    /// Plays at random and checks after every move that no photo can be lost or worked on twice.
    @Test(arguments: 0..<8) func randomPlayNeverBreaksTheRules(group: Int) {
        for seed in 0..<20 {
            var random = UInt64(group * 100 + seed + 1)
            func next(_ limit: Int) -> Int {
                random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((random >> 33) % UInt64(limit))
            }
            var roll = PhotosCedarRoll()
            for _ in 0..<160 {
                let before = roll, id = next(12) + 1
                switch next(23) {
                case 0...5: for _ in 0..<next(40) { roll.tick(0.05) }
                case 6, 7: roll.plugIn()
                case 8: roll.unplug()
                case 9: roll.skip()
                case 10: roll.setNetwork([.vacation, .home, .cellular][next(3)])
                case 11: roll.setCellular(next(2) == 0)
                case 12: roll.retryEdits(next(2) == 0 ? [id] : roll.stalled)
                case 13, 14: for frame in roll.candidates { roll.choose(next(2) == 0 ? .keep : .reject, for: frame.id) }
                case 15: if next(2) == 0 { roll.lock() }
                case 16: roll.retrySaves(roll.unsaved)
                case 17: next(3) == 0 ? roll.requestEdit(id) : roll.toggleSpared(id)
                case 18: roll.clearCamera(includingSaved: next(2) == 0)
                case 19: next(2) == 0 ? roll.setWaitsForHome(next(2) == 0) : roll.setKeepsAwake(next(3) == 0)
                case 20: roll.sleep()
                case 21: roll.wakeScreen()
                default: next(4) == 0 ? roll.plugIn(stranger: true) : roll.wake(nextDay: next(2) == 0)
                }
                #expect(roll.neverDuplicated)
                #expect(roll.frames.isEmpty || roll.ids == Array(1...12))
                for frame in roll.frames {
                    #expect(frame.onCamera || frame.outcome == .reject || frame.receipt != nil, "Only a decided or saved photo may leave the camera")
                    #expect(frame.onCamera || frame.verified)
                    guard let old = before[frame.id] else { continue }
                    #expect(!old.verified || frame.verified)
                    #expect(old.outcome == nil || old.outcome == frame.outcome)
                    #expect(old.receipt == nil || old.receipt == frame.receipt)
                    #expect(frame.steps >= old.steps && frame.raw >= old.raw)
                }
                #expect(roll.lockedAt != nil || roll.removable(includingSaved: true).isEmpty && roll.frames.allSatisfy { $0.onCamera && $0.outcome == nil })
                for id in roll.removable(includingSaved: true) {
                    #expect(roll.matched.contains(id) && (roll[id]?.outcome == .reject || roll[id]?.receipt != nil))
                }
            }
        }
    }
}

@MainActor
struct PhotosCedarModelTests {
    private func model(at stage: PhotosCedarRoll.Stage) -> PhotosCedarModel {
        let model = PhotosCedarModel()
        model.perform(.plugIn)
        for _ in 0..<40 where model.roll.stage != stage {
            if model.roll.stage == .stalled { model.perform(.retryEdits(model.roll.stalled)) } else { model.perform(.skip) }
        }
        #expect(model.roll.stage == stage)
        return model
    }

    @Test func lampIsGreenOnlyOnceEveryOriginalIsSafe() {
        let model = PhotosCedarModel()
        #expect(model.prompt.title == "Plug in your camera")
        model.perform(.plugIn)
        #expect(model.cable.lamp == .busy)
        model.perform(.skip)
        #expect(model.roll.stage == .copying)
        #expect(model.cable.title == "Keep it plugged in")
        model.perform(.pull)
        #expect(model.cable.lamp == .needed)
        model.perform(.plugIn)
        model.perform(.skip)
        model.perform(.skip)
        #expect(model.cable.lamp == .clear)
        #expect(model.roll.isVerified)
    }

    @Test func picksSurviveARestartUnlocked() {
        let model = model(at: .choosing)
        model.perform(.review)
        #expect(model.open == 1)
        model.perform(.pick(.keep))
        model.perform(.pick(.reject))
        #expect(model.open == 3)
        let before = model.roll.frames

        model.perform(.nextDay)
        #expect(model.mode == .board)
        #expect(model.roll.frames == before)
        #expect(model.roll.day == 1)
        #expect(model.roll.lockedAt == nil)
        #expect(model.prompt.title == "4 edits left to review")
    }

    @Test func unresolvedPhotoIsStillProtectedNextDay() {
        let model = model(at: .choosing)
        model.perform(.review)
        for _ in 0..<6 { model.perform(.pick(.keep)) }
        #expect(model.mode == .locking)
        #expect(model.sides.keep.count == 6 && model.sides.reject.count == 6 && model.sides.left.isEmpty)
        model.lock()
        model.perform(.skip)
        #expect(model.roll.unsaved == [2])

        model.perform(.nextDay)
        #expect(model.prompt.primary?.action == .retrySaves([2]))
        #expect(model.events.contains(.plugIn))
        model.perform(.plugIn)
        model.perform(.skip)
        #expect(model.prompt.title == "Delete 6 rejected from the camera?")
        #expect(model.prompt.text.contains("02"))
        #expect(model.places(model.roll.frames[1]).first?.text == "Original protected")
    }

    @Test func wordsKeepRequestsAndKeepsApart() {
        let model = model(at: .sending)
        #expect(model.prompt.title == "Dot wants a closer look at 10")
        #expect(model.prompt.text.contains("20 Mbps") && model.prompt.text.contains("You still choose what to keep."))
        model.tap(7)
        #expect(model.prompt.title == "Dot asked for the RAW" && model.prompt.text.contains("01"))
        model.tap(11)
        #expect(model.prompt.title == "Preview only" && model.prompt.text.contains("isn't a reject"))
        #expect(model.prompt.primary == nil, "No edit can be asked for before Dot has compared")
        model.tap(11)

        model.perform(.waitForHome(true))
        #expect(model.roll.stage == .waiting)
        #expect(model.prompt.text.contains("At home: a few seconds. Here: about 2 min."))
        model.perform(.goHome)
        #expect(model.prompt.text.contains("500 Mbps"))
        for _ in 0..<4 where model.roll.stage != .stalled { model.perform(.skip) }
        model.tap(7)
        #expect(model.prompt.title == "Possible alternative to 01")
        #expect(model.sorts.contains(.rank) && !PhotosCedarModel().sorts.contains(.rank), "Dot ranks only what it has seen")
        #expect(model.prompt.primary?.action == .requestEdit(7))
    }

    /// Longer means further along, never kept: a requested RAW, an edit and a preview each stop at their own place before the line.
    @Test func stripsStopWhereTheirPhotoIs() {
        let roll = PhotosCedarRoll.readyToChoose(), lane: CGFloat = 384
        let reach = roll.frames.map { PhotosCedarStrip(frame: $0, art: nil, height: 36, lane: lane, line: 284).reach }
        #expect(reach[0..<6].allSatisfy { $0 == 280 })
        #expect(reach[6..<10].allSatisfy { $0 == PhotosCedarPlan.seen(in: lane) })
        #expect(reach[10..<12].allSatisfy { $0 == PhotosCedarPlan.held(in: lane) })
        #expect(PhotosCedarPlan.held(in: lane) < PhotosCedarPlan.seen(in: lane) && PhotosCedarPlan.seen(in: lane) < 280)
    }

    /// The Photos side of a lane fills only with photos that Photos has confirmed.
    @Test func nothingCrossesTheLineBeforeItIsSaved() {
        var roll = PhotosCedarRoll.readyToChoose()
        func crossed() -> [Int] {
            roll.frames.filter { PhotosCedarStrip(frame: $0, art: nil, height: 36, lane: 384, line: 284).reach > 284 }.map(\.id)
        }
        roll.pick(keeping: [1, 3])
        #expect(crossed().isEmpty)
        roll.lock()
        #expect(crossed().isEmpty)
        roll.settle()
        #expect(crossed() == [1], "03 failed to save, so it is still waiting at the line")
    }

    /// Muffly goes straight to the lock only when nothing would be left out of it.
    @Test func partialLockIsNeverTheDefault() {
        let model = model(at: .stalled)
        model.lock()
        #expect(model.roll.lockedAt == nil)
        model.perform(.review)
        for _ in 0..<4 { model.perform(.pick(.keep)) }
        #expect(model.mode == .board)
        #expect(model.prompt.primary?.action == .retryEdits([2, 5]))
        model.perform(model.prompt.secondary?.action ?? .close)
        #expect(model.mode == .locking)
        #expect(model.sides.left == [2, 5])
        model.lock()
        #expect(model.roll.leftOut == [2, 5])

        model.perform(.retryEdits([2]))
        #expect(model.prompt.secondary == nil)
        model.perform(.skip)
        #expect(model.roll.undecided == [2])
    }

    @Test func retryingDuringAReviewKeepsYourPlace() {
        let model = model(at: .stalled)
        model.perform(.review)
        model.perform(.pick(.keep))
        model.tap(2)
        #expect(model.prompt.primary?.action == .retryEdits([2]))
        model.perform(.retryEdits([2]))
        #expect(model.mode == .deciding)
        #expect(model.open == 3)
        #expect(model.roll.stalled == [5])
    }

    @Test func sortingNeverLosesAPhoto() {
        let model = model(at: .stalled)
        for sort in PhotosCedarModel.Sort.allCases {
            model.sort = sort
            #expect(Set(model.order) == Set(1...12) && model.order.count == 12)
        }
        model.sort = .attention
        #expect(model.order.prefix(2) == [2, 5])
    }
}

struct PhotosCedarPlanTests {
    /// The board on a 16 Pro Max, a 14 Pro Max and with a taller shared header.
    private static let sizes = [CGSize(width: 408, height: 505), CGSize(width: 398, height: 480), CGSize(width: 408, height: 440)]

    private func check(_ plan: PhotosCedarPlan, in size: CGSize) {
        let rows = plan.slots.values.sorted { $0.y < $1.y }
        #expect(rows.count == 12)
        for (upper, lower) in zip(rows, rows.dropFirst()) { #expect(upper.y + upper.height <= lower.y) }
        #expect((rows.first?.y ?? -1) >= 0)
        #expect((rows.last.map { $0.y + $0.height } ?? .infinity) <= size.height + 0.5)
        #expect(rows.allSatisfy { $0.height >= 7 })
    }

    @Test(arguments: sizes) func everyStripAlwaysFits(size: CGSize) {
        let all = Array(1...12)
        check(PhotosCedarPlan(order: all, size: size), in: size)
        for id in all {
            check(PhotosCedarPlan(order: all, open: id, hasFacts: true, size: size), in: size)
            check(PhotosCedarPlan(order: all, open: id, slim: Set(7...12), size: size), in: size)
        }
    }

    @Test(arguments: sizes) func lockPassesEveryPhotoItSettles(size: CGSize) {
        for keeps in 0...6 {
            for left in [[], [11, 12]] {
                let keep = Array(1...12).prefix(keeps), reject = Array(1...12).dropFirst(keeps).filter { !left.contains($0) }
                let plan = PhotosCedarPlan(keep: Array(keep), reject: reject, left: left, size: size)
                check(plan, in: size)
                #expect((keep + reject).allSatisfy { plan.isPassed($0, at: plan.travel) })
                #expect(!left.contains { plan.isPassed($0, at: plan.travel) })
                #expect(!(1...12).contains { plan.isPassed($0, at: 0) })
            }
        }
    }
}
