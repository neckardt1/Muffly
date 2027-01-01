import SwiftUI

/// Can the camera be unplugged? The top of the screen always answers this and nothing else.
struct PhotosCedarCable: Equatable {
    enum Lamp { case off, needed, busy, clear }
    let lamp: Lamp
    let title: String
    let text: String
}

/// What the user has to do. The bottom of the screen always answers this and nothing else.
struct PhotosCedarPrompt: Equatable {
    enum Action: Hashable {
        case review, check, change, close, pick(PhotosCedarFrame.Pick), retryEdits([Int]), retrySaves([Int])
        case requestEdit(Int), toggleSpared(Int), waitForHome(Bool), details, leave, delete
    }
    struct Choice: Equatable {
        let label: String
        var icon: String?
        let action: Action
    }
    var isYours = true
    var label = "Your turn"
    let title: String
    let text: String
    var progress: Double?
    var secondary: Choice?
    var primary: Choice?
    var offersSaved = false
    var offersAwake = false
}

/// Events outside the app that the prototype has to act out.
enum PhotosCedarEvent: String, CaseIterable, Identifiable {
    case plugIn = "Plug in camera", unplug = "Unplug", pull = "Pull cable", skip = "Skip", sleep = "Screen sleeps"
    case loseWifi = "Lose Wi-Fi", findWifi = "Back on Wi-Fi", goHome = "Arrive home", leaveHome = "Leave on vacation"
    case nextDay = "Next day", reopen = "Quit and reopen Muffly"
    case stranger = "Plug in a different camera", reset = "Start over"
    var id: Self { self }
}

@MainActor @Observable
final class PhotosCedarModel {
    enum Mode { case board, deciding, locking }
    enum Sort: String, CaseIterable, Identifiable {
        case shot = "Shot order", rank = "Dot's ranking", attention = "Needs attention", outcome = "Keeps first"
        var id: Self { self }
    }

    private static let ranking = [3, 1, 6, 4, 2, 5, 8, 10, 7, 12, 9, 11]

    private(set) var roll = PhotosCedarRoll()
    private(set) var mode = Mode.board
    private(set) var open: Int?
    private(set) var art: [UIImage] = []
    var keepsAwake: Bool { get { roll.keepsAwake } set { roll.setKeepsAwake(newValue) } }
    var sort = Sort.shot
    var showsOriginal = false
    var includesSaved = false
    /// How many photos the lock has passed on its way down, and whether letting go would lock.
    var sealed = 0
    var isLockDown = false
    @ObservationIgnored private var clock: Task<Void, Never>?

    func loadArt() async {
        if art.isEmpty { art = await PhotosCedarArt.load() }
    }

    // MARK: Board

    /// Dot can't rank what it hasn't seen.
    var sorts: [Sort] { Sort.allCases.filter { $0 != .rank || roll.isCurated } }

    var order: [Int] {
        let ids = roll.frames.map(\.id)
        switch sort {
        case .shot: return ids
        case .rank: return Self.ranking.filter(ids.contains)
        case .attention: return sorted(ids) { frame in
            if frame.edit == .stalled || frame.save == .failed || !frame.verified { return 0 }
            return frame.edit == .ready && frame.outcome == nil && frame.pick == nil ? 1 : 2
        }
        case .outcome: return sorted(ids) { frame in
            switch frame.outcome ?? frame.pick { case .keep: 0; case .reject: 2; case nil: frame.edit == .none ? 3 : 1 }
        }
        }
    }

    private func sorted(_ ids: [Int], by rank: (PhotosCedarFrame) -> Int) -> [Int] {
        ids.compactMap { roll[$0] }.sorted { (rank($0), $0.id) < (rank($1), $1.id) }.map(\.id)
    }

    /// The two sides of the next lock, then whatever it leaves alone.
    var sides: (keep: [Int], reject: [Int], left: [Int]) {
        let lockable = Set(roll.lockable.map(\.id))
        let keep = order.filter { lockable.contains($0) && roll[$0]?.pick == .keep }
        return (keep, order.filter { lockable.contains($0) && !keep.contains($0) }, order.filter { !lockable.contains($0) })
    }

    // MARK: Actions

    func perform(_ action: PhotosCedarPrompt.Action) {
        switch action {
        case .review: decide(roll.undecided.isEmpty ? nil : order.first { roll.undecided.contains($0) })
        case .check: show(.locking)
        case .change: decide(nil)
        case .close: mode == .deciding ? decide(nil) : show(.board)
        case .pick(let pick): choose(pick)
        case .retryEdits(let ids): roll.retryEdits(ids); resume()
        case .retrySaves(let ids): roll.retrySaves(ids); resume()
        case .requestEdit(let id): roll.requestEdit(id); resume()
        case .toggleSpared(let id): roll.toggleSpared(id)
        case .waitForHome(let waits): roll.setWaitsForHome(waits)
        case .leave: roll.declineCleanup()
        case .delete: roll.clearCamera(includingSaved: includesSaved); show(.board)
        case .details: break
        }
        run()
    }

    func perform(_ event: PhotosCedarEvent) {
        switch event {
        case .plugIn: roll.plugIn(); includesSaved = false; show(.board)
        case .stranger: roll.plugIn(stranger: true); show(.board)
        case .unplug, .pull: roll.unplug()
        case .skip: roll.skip()
        case .sleep: roll.sleep()
        case .loseWifi: roll.setNetwork(.cellular)
        case .findWifi: roll.rejoinWifi()
        case .goHome: roll.setNetwork(.home)
        case .leaveHome: roll.setNetwork(.vacation)
        case .nextDay: reopen(nextDay: true)
        case .reopen: reopen(nextDay: false)
        case .reset: roll = PhotosCedarRoll(); sort = .shot; includesSaved = false; show(.board)
        }
        run()
    }

    func setCellular(_ allowed: Bool) {
        roll.setCellular(allowed)
        run()
    }

    func wakeScreen() {
        roll.wakeScreen()
        run()
    }

    /// Tapping a strip opens it where it is. Tapping it again closes it.
    func tap(_ id: Int) {
        guard let frame = roll[id] else { return }
        showsOriginal = false
        if mode != .board {
            if mode == .deciding, open == id, roll.undecided.isEmpty { show(.locking); return }
            open = id
            mode = .deciding
        } else {
            open = open == id || !(frame.verified || frame.copied > 0) ? nil : id
        }
    }

    func lock() {
        guard mode == .locking, roll.lock() else { return }
        show(.board)
        run()
    }

    private func choose(_ pick: PhotosCedarFrame.Pick) {
        guard let id = open else { return }
        roll.choose(pick, for: id)
        showsOriginal = false
        let waiting = roll.undecided, line = order
        let after = line.drop { $0 != id }.first(where: waiting.contains)
        if let next = after ?? line.first(where: waiting.contains) { open = next } else { show(roll.leftOut.isEmpty ? .locking : .board) }
    }

    /// A retry in the middle of a review goes back to the next pick, not out of the review.
    private func resume() {
        if mode == .deciding, let next = order.first(where: roll.undecided.contains) { decide(next) } else { show(.board) }
    }

    private func decide(_ id: Int?) {
        let ready = Set(roll.candidates.map(\.id))
        guard let id = id ?? order.first(where: ready.contains) else { show(.board); return }
        showsOriginal = false
        mode = .deciding
        open = id
    }

    private func show(_ next: Mode) {
        mode = next == .locking && !roll.canLock ? .board : next
        open = nil
        showsOriginal = false
    }

    /// Writes the roll out, forgets everything in memory and reads it back, like a real relaunch.
    private func reopen(nextDay: Bool) {
        guard let data = try? JSONEncoder().encode(roll),
              let saved = try? JSONDecoder().decode(PhotosCedarRoll.self, from: data) else { return }
        clock?.cancel()
        clock = nil
        roll = saved
        roll.wake(nextDay: nextDay)
        show(.board)
    }

    private func run() {
        guard clock == nil, roll.isBusy else { return }
        clock = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                var next = roll
                next.tick(min(0.1, (now - last) / .seconds(1)))
                last = now
                // Every change of state leaves a note. Those animate; plain progress just advances.
                if next.notes.count == roll.notes.count { roll = next } else { withAnimation(.smooth(duration: 0.35)) { self.roll = next } }
                if !roll.isBusy { clock = nil; return }
            }
        }
    }
}

// MARK: - What the screen says

/// One of the four places a photo can be, and its state there.
struct PhotosCedarPlace: Identifiable {
    let name: String
    let text: String
    var tone = PhotosCedarInk.text
    var id: String { name }
}

extension PhotosCedarModel {
    func places(_ frame: PhotosCedarFrame) -> [PhotosCedarPlace] {
        let camera: PhotosCedarPlace = switch frame.fate {
        case _ where !frame.verified: .init(name: "Camera", text: "Only copy is here", tone: PhotosCedarInk.risk)
        case .held: .init(name: "Camera", text: "Original kept")
        case .protected: .init(name: "Camera", text: "Original protected", tone: PhotosCedarInk.risk)
        case .marked: .init(name: "Camera", text: "Flagged for cleanup", tone: PhotosCedarInk.gone)
        case .released: .init(name: "Camera", text: "May be deleted", tone: PhotosCedarInk.good)
        case .spared: .init(name: "Camera", text: "Staying")
        case .removed: .init(name: "Camera", text: "Deleted (simulated)")
        }
        let dot = switch frame.edit {
        case .none where frame.wanted == false: "Preview only"
        case .none where frame.wanted == nil: frame.preview < 1 ? "Nothing yet" : "Has preview"
        case .none: frame.raw < 1 ? "Wants RAW" : "Compared"
        case .queued, .working: frame.raw < 1 ? "Needs RAW" : "Editing"
        case .stalled: "Edit stalled"
        case .ready: "Edit ready"
        }
        let photos: PhotosCedarPlace = switch (frame.outcome, frame.save) {
        case (.keep, .confirmed): .init(name: "Photos", text: "Saved, receipt \(frame.receipt ?? "")", tone: PhotosCedarInk.good)
        case (.keep, .failed): .init(name: "Photos", text: "Not confirmed", tone: PhotosCedarInk.risk)
        case (.keep, _): .init(name: "Photos", text: "Saving")
        case (.reject, _): .init(name: "Photos", text: "Not saved")
        case (nil, _): .init(name: "Photos", text: frame.pick == .keep ? "After you lock" : "Nothing yet")
        }
        return [camera, .init(name: "Muffly", text: frame.verified ? "RAW held" : "Copying"), .init(name: "Dot", text: dot), photos]
    }

    func summary(_ frame: PhotosCedarFrame) -> String {
        places(frame).map { "\($0.name): \($0.text)" }.joined(separator: ". ")
            + (frame.outcome.map { $0 == .keep ? ". Kept" : ". Rejected" } ?? frame.pick.map { ". Picked to \($0.rawValue)" } ?? "")
    }

    var cable: PhotosCedarCable {
        let total = roll.frames.count, missing = total - roll.verifiedCount
        switch roll.link {
        case .reading:
            return .init(lamp: .busy, title: "Keep it plugged in", text: "Reading the card.")
        case .copying:
            return .init(lamp: .busy, title: "Keep it plugged in",
                         text: "\(missing) \(missing == 1 ? "photo exists" : "photos exist") only on the camera.")
        case .clearing:
            return .init(lamp: .busy, title: "Keep it plugged in", text: "The card is being changed.")
        case .idle:
            let here = roll.onCard
            return .init(lamp: .clear, title: "Safe to unplug", text: here == 0 ? "None of these photos are on this camera."
                         : roll.lockedAt == nil ? "All \(total) originals are verified in Muffly."
                         : here == total ? "\(here) of \(total) match \(PhotosCedarRoll.weekday(0))'s roll."
                         : "\(here) \(here == 1 ? "original is" : "originals are") still on the camera.")
        case .away where total == 0:
            return .init(lamp: .off, title: "No camera connected", text: "Nothing is waiting to be copied.")
        case .away where missing > 0:
            return .init(lamp: .needed, title: "Plug it back in", text: "\(missing) \(missing == 1 ? "photo exists" : "photos exist") only on the camera.")
        case .away:
            let day = roll.day == 0 ? "" : "Day \(roll.day + 1) · "
            return .init(lamp: .off, title: "Camera not needed", text: day + (roll.marked.isEmpty
                         ? "All \(total) originals are verified in Muffly."
                         : "\(roll.marked.count) flagged for optional cleanup."))
        }
    }

    /// Changes when the screen asks for something else, not when a number in it moves.
    var topic: String { "\(mode) \(roll.stage) \(open ?? 0)" }

    var prompt: PhotosCedarPrompt {
        switch mode {
        case .deciding: return open.flatMap { roll[$0] }.map(decision) ?? standing
        case .locking: return lockPrompt
        case .board: return open.flatMap { roll[$0] }.map(record) ?? standing
        }
    }

    private var lockPrompt: PhotosCedarPrompt {
        let left = roll.leftOut, all = roll.lockable.count
        return .init(title: isLockDown ? "Let go to lock \(PhotosCedarRoll.count(all))" : sealed > 0 ? "\(sealed) of \(all), keep going" : "Drag the lock down the line",
                     text: left.isEmpty
                     ? "You decide separately what to delete when this camera reconnects."
                     : "\(PhotosCedarRoll.list(left)) \(left.count == 1 ? "stays" : "stay") protected. Deletion needs separate approval.",
                     secondary: .init(label: "Change picks", action: .change))
    }

    private func decision(_ frame: PhotosCedarFrame) -> PhotosCedarPrompt {
        let ready = roll.candidates
        guard ready.contains(frame) else {
            var prompt = record(frame)
            prompt.secondary = .init(label: "Back to picks", action: .close)
            return prompt
        }
        let now = frame.pick.map { "picked to \($0.rawValue)" } ?? "pick \(ready.count - roll.undecided.count + 1) of \(ready.count)"
        return .init(label: "Your turn · \(now)", title: "Keep \(frame.label) \(frame.name)?",
                     text: "Keep downloads the edit at lock. Reject flags its RAW for optional cleanup.",
                     secondary: .init(label: "Reject", icon: "xmark", action: .pick(.reject)),
                     primary: .init(label: "Keep", icon: "checkmark", action: .pick(.keep)))
    }

    /// The story of one opened photo.
    private func record(_ frame: PhotosCedarFrame) -> PhotosCedarPrompt {
        func make(_ title: String, _ text: String, _ primary: PhotosCedarPrompt.Choice? = nil) -> PhotosCedarPrompt {
            .init(isYours: true, label: "\(frame.label) \(frame.name) · \(frame.file)", title: title, text: text,
                  secondary: .init(label: "Close", action: .close), primary: primary)
        }
        let spare = PhotosCedarPrompt.Choice(label: frame.spared ? "Allow deleting" : "Leave on camera", action: .toggleSpared(frame.id))
        switch (frame.outcome, frame.edit) {
        case _ where !frame.verified:
            return make("Not copied yet", "The only complete copy is on the camera.")
        case (.keep, _) where frame.save == .failed:
            return make("Not saved to Photos", "Photos never confirmed the file, so the original stays protected.",
                        .init(label: "Retry \(frame.label)", action: .retrySaves([frame.id])))
        case (.keep, _) where frame.receipt != nil:
            return make("Kept and saved", frame.onCamera
                        ? "Receipt \(frame.receipt ?? "") matched. Its original may be deleted from the camera."
                        : "Receipt \(frame.receipt ?? "") matched. Its original is off the camera.", frame.onCamera ? spare : nil)
        case (.keep, _):
            return make("Kept, saving", "The original stays protected until Photos confirms the file.")
        case (.reject, _):
            return make(frame.onCamera ? frame.spared ? "Rejected, staying on camera" : "Rejected" : "Rejected and deleted", frame.onCamera
                        ? frame.spared ? "You chose to leave this original on the camera."
                            : "You can choose whether to delete this RAW when the camera reconnects."
                        : "Removed from the camera (simulated). Muffly still has the RAW.", frame.onCamera ? spare : nil)
        case (nil, .stalled):
            return make("Edit stalled", "3 of 5 steps are kept and the RAW is safe. Retry picks up at step 4.",
                        .init(label: "Retry \(frame.label)", action: .retryEdits([frame.id])))
        case (nil, .ready):
            return make("Edit ready", "Waiting for your pick. Nothing happens to it until you lock.",
                        .init(label: "Review edits", action: .review))
        case (nil, .queued), (nil, .working):
            return make("Being edited", "The RAW is safe whatever happens to the edit.")
        case (nil, .none):
            let ask = roll.hasCompared ? PhotosCedarPrompt.Choice(label: "Ask for an edit", action: .requestEdit(frame.id)) : nil
            if frame.wanted == nil { return make("RAW verified", "Muffly has the original. Dot hasn't looked at it yet.") }
            if frame.wanted == false { return make("Preview only", "Dot didn't ask for the RAW. That isn't a reject: only your lock decides.", ask) }
            if !roll.hasCompared {
                return make("Dot asked for the RAW", (frame.twin.map { "It's close to 0\($0) and the preview can't settle it." } ?? "The preview left doubt.")
                            + " That isn't a keep: only your lock decides.")
            }
            return make(frame.twin.map { "Possible alternative to 0\($0)" } ?? "Possible alternative",
                        "Dot looked closer and left it unedited. It's rejected only if you lock it that way.", ask)
        }
    }

    /// What to say when no photo is open.
    private var standing: PhotosCedarPrompt {
        let total = roll.frames.count
        func busy(_ title: String, _ text: String, _ progress: Double, dot: Bool = false) -> PhotosCedarPrompt {
            .init(isYours: false, label: dot ? "Dot's turn" : "Muffly's turn", title: title, text: text, progress: progress)
        }
        func share(_ value: KeyPath<PhotosCedarFrame, Double>, of frames: [PhotosCedarFrame]) -> Double {
            frames.isEmpty ? 0 : frames.reduce(0) { $0 + $1[keyPath: value] } / Double(frames.count)
        }
        switch roll.stage {
        case .empty:
            return .init(title: "Plug in your camera",
                         text: "Muffly copies every RAW first. Nothing is deleted from the camera until you decide.")
        case .reading:
            return busy("Reading the card", total == 0 ? "Looking for new photos." : "Matching it against the photos already here.", roll.reading)
        case .copying:
            var prompt = busy("Copying originals", "\(roll.verifiedCount) of \(total) read back and matched to the card.", share(\.copied, of: roll.frames))
            prompt.offersAwake = true
            return prompt
        case .interrupted:
            let next = roll.frames.first { !$0.verified }?.label ?? ""
            return .init(title: "Plug the camera back in", text: roll.verifiedCount == 0 ? "Nothing was copied yet, so nothing is lost."
                         : "Copying picks up at \(next). The \(roll.verifiedCount) finished won't be copied again.")
        case .uploading:
            return busy("Sending previews to Dot", "\(roll.frames.count { $0.preview >= 1 }) of \(total) sent, \(pace).\nNo camera needed.",
                        share(\.preview, of: roll.frames))
        case .offline:
            let saving = roll.frames.count { $0.save == .running }, left = roll.frames.count { $0.preview < 1 }
            return .init(isYours: false, label: "On hold", title: "Waiting for Wi-Fi",
                         text: saving > 0 ? "\(PhotosCedarRoll.count(saving)) left to download. Their originals stay protected."
                            : left > 0 ? "\(left) \(left == 1 ? "preview" : "previews") left to send.\nAll \(total) originals are safe on this phone." : rawsLeft,
                         secondary: .init(label: "Transfer settings", action: .details))
        case .curating:
            return busy("Looking at the previews", "Where a preview leaves doubt, Dot asks for the RAW. Nothing is kept or rejected.", roll.curation, dot: true)
        case .sending:
            let wanted = roll.wanted, sent = wanted.count { $0.raw >= 1 }
            var prompt = roll.hasCompared
                ? busy("Sending \(PhotosCedarRoll.list(roll.pendingRaws.map(\.id))) to Dot", "For the edit you asked for, \(pace).", share(\.raw, of: roll.pendingRaws))
                : busy("Dot wants a closer look at \(wanted.count)", "\(sent) of \(wanted.count) RAWs sent, \(pace).\nOnly for comparing. You still choose what to keep.",
                       share(\.raw, of: wanted))
            if !roll.undecided.isEmpty { prompt.secondary = .init(label: "Review \(roll.undecided.count) ready", action: .review) }
            else if roll.network != .home { prompt.secondary = .init(label: "Wait for home Wi-Fi", action: .waitForHome(true)) }
            return prompt
        case .waiting:
            return .init(isYours: false, label: "On hold", title: "Waiting for home Wi-Fi",
                         text: "\(rawsLeft)\nAt home: \(PhotosCedarRoll.duration(roll.secondsLeft(on: .home))). Here: \(PhotosCedarRoll.duration(roll.secondsLeft(on: roll.network))).",
                         secondary: .init(label: "Send now", action: .waitForHome(false)))
        case .comparing:
            return busy("Comparing \(roll.wanted.count) RAWs", "Dot decides what to edit. Only you decide what to keep.", roll.comparison, dot: true)
        case .editing:
            var prompt = busy("Editing \(roll.shortlist.count)", "\(roll.shortlist.count { $0.edit == .ready }) of \(roll.shortlist.count) edits ready.",
                              share(\.editProgress, of: roll.shortlist), dot: true)
            if !roll.undecided.isEmpty { prompt.secondary = .init(label: "Review \(roll.undecided.count) ready", action: .review) }
            return prompt
        case .stalled:
            let ids = roll.stalled, one = ids.count == 1, ready = roll.undecided.count
            return .init(title: one ? "1 edit stalled" : "\(ids.count) edits stalled",
                         text: "\(PhotosCedarRoll.list(ids)) kept \(one ? "its" : "their") finished steps. \(one ? "Its RAW is" : "RAWs are") safe.",
                         secondary: ready > 0 ? .init(label: "Review \(ready) ready", action: .review)
                            : roll.canLock ? .init(label: "Lock the other \(roll.lockable.count)", action: .check) : nil,
                         primary: .init(label: one ? "Retry \(PhotosCedarRoll.list(ids))" : ids.count == 2 ? "Retry both" : "Retry all", action: .retryEdits(ids)))
        case .choosing:
            let left = roll.undecided.count, started = left < roll.candidates.count
            return .init(title: "\(left) \(left == 1 ? "edit" : "edits") \(started ? "left " : "")to review",
                         text: "Dot looked closer at \(roll.frames.count { $0.raw >= 1 }) and edited \(roll.frames.count { $0.edit == .ready }).\nKeep any number. Nothing happens until you lock.",
                         primary: .init(label: started ? "Keep reviewing" : "Review edits", action: .review))
        case .picked:
            return .init(title: "Picked, not locked", text: "\(sides.keep.count) to keep, \(sides.reject.count) to reject. You can still change them.",
                         secondary: roll.candidates.isEmpty ? nil : .init(label: "Change picks", action: .change),
                         primary: .init(label: "Check and lock", action: .check))
        case .saving:
            let kept = roll.kept
            return busy("Saving to Photos", "\(kept.count { $0.receipt != nil }) of \(kept.count) confirmed by Photos.", share(\.saved, of: kept))
        case .unsaved:
            let ids = roll.unsaved
            return .init(title: "\(PhotosCedarRoll.list(ids)) didn't save",
                         text: "Photos never confirmed the file. Its original is protected until it does.",
                         primary: .init(label: "Retry \(PhotosCedarRoll.list(ids))", action: .retrySaves(ids)))
        case .cleanup: return cleanup
        case .clearing:
            let done = roll.clearTotal - roll.clearing.count
            return busy("Deleting from the camera", "\(done) of \(roll.clearTotal) done. Simulated, no real files.", Double(done) / Double(max(1, roll.clearTotal)))
        case .done:
            return .init(isYours: false, label: "Nothing to do", title: "\(PhotosCedarRoll.weekday(0))'s roll is locked",
                         text: "\(savedLine) Next time this camera is plugged in, you can delete the \(roll.marked.count) rejected.")
        case .finished:
            let gone = roll.frames.count { !$0.onCamera }
            return .init(isYours: false, label: "Nothing to do", title: "\(PhotosCedarRoll.weekday(0))'s roll is finished",
                         text: "\(savedLine) \(gone) deleted from the camera. Simulated, no real files.")
        }
    }

    /// Time left and speed, in one breath.
    private var pace: String {
        "\(PhotosCedarRoll.duration(roll.secondsLeft(on: roll.network))) left at \(Int(roll.network.speed)) Mbps"
    }

    private var rawsLeft: String {
        let left = roll.pendingRaws, size = Int(roll.megabytesLeft.rounded())
        let partial = left.first { $0.raw > 0 }.map { "\($0.label) picks up where it stopped." } ?? "All \(roll.frames.count) are safe on this phone."
        return "\(left.count) \(left.count == 1 ? "RAW" : "RAWs") left, \(size) MB. \(partial)"
    }

    private var savedLine: String { roll.kept.isEmpty ? "None kept." : "\(roll.kept.count) saved to Photos." }

    private var cleanup: PhotosCedarPrompt {
        let ids = roll.removable(includingSaved: includesSaved), rejected = roll.removable(includingSaved: false).count
        let saved = roll.removable(includingSaved: true).count - rejected
        let held = roll.frames.filter { $0.fate == .protected || $0.fate == .held }.map(\.id)
        return .init(title: rejected > 0 ? "Delete \(rejected) rejected from the camera?" : "Delete saved originals?",
                     text: held.isEmpty ? "Simulated. Everything you kept is saved to Photos."
                        : "Simulated. \(PhotosCedarRoll.list(held)) \(held.count == 1 ? "isn't settled, so it stays" : "aren't settled, so they stay").",
                     secondary: ids.isEmpty ? nil : .init(label: "Delete \(ids.count)", icon: "trash", action: .delete),
                     primary: .init(label: "Leave them", action: .leave), offersSaved: saved > 0)
    }

    /// The likely next outside events. Everything else is in the menu.
    var events: [PhotosCedarEvent] {
        var list: [PhotosCedarEvent] = []
        switch roll.link {
        case .reading, .copying, .clearing: list = [.pull]
        case .idle: list = [.unplug]
        case .away: if mode == .board, roll.stage == .empty || roll.stage == .interrupted || !roll.marked.isEmpty { list = [.plugIn] }
        }
        if roll.isBusy, roll.stage != .interrupted { list.append(.skip) }
        if [.reading, .copying].contains(roll.link), !roll.keepsAwake { list.append(.sleep) }
        if roll.stage == .offline { list.append(.findWifi) }
        if roll.link == .away, [.uploading, .sending].contains(roll.stage), roll.network != .cellular { list.append(.loseWifi) }
        if [.sending, .waiting].contains(roll.stage), roll.network != .home { list.append(.goHome) } // Last, so nothing else moves.
        if roll.link == .away, !roll.isBusy, !roll.frames.isEmpty, ![.offline, .waiting, .finished].contains(roll.stage) { list.append(.nextDay) }
        if roll.stage == .finished { list.append(.reset) }
        return list
    }

    var moreEvents: [PhotosCedarEvent] {
        PhotosCedarEvent.allCases.filter { event in
            switch event {
            case .plugIn: roll.link == .away
            case .stranger: roll.link == .away && !roll.frames.isEmpty
            case .unplug, .pull, .skip, .sleep: false
            case .loseWifi: roll.network != .cellular
            case .findWifi: roll.network == .cellular
            case .goHome: roll.network != .home
            case .leaveHome: roll.network == .home
            case .nextDay, .reopen, .reset: !roll.frames.isEmpty
            }
        }
    }
}
