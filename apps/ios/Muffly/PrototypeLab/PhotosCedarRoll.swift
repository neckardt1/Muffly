import Foundation

/// One camera photo and everything that has happened to it.
struct PhotosCedarFrame: Codable, Equatable, Identifiable {
    enum Edit: String, Codable { case none, queued, working, stalled, ready }
    enum Pick: String, Codable { case keep, reject }
    enum Save: String, Codable { case none, running, failed, confirmed }
    /// What may happen to the original that is still on the camera.
    enum Fate: String, Codable { case held, protected, marked, released, spared, removed }

    private static let names = ["Sunset", "Kayak", "Farmhouse", "Sail", "Lake", "Hills",
                                "Low sun", "Summit", "Gold field", "Glitter", "Treeline", "Poppies"]

    let id: Int
    /// Share of the RAW on this phone. It counts for nothing until `verified`.
    var copied = 0.0
    var verified = false
    /// Share of the small preview Dot has.
    var preview = 0.0
    /// Dot asked for the RAW to look closer. True isn't a keep and false isn't a reject. Nil until Dot has seen every preview.
    var wanted: Bool?
    /// Share of that RAW Dot has. It survives a lost connection and a restart.
    var raw = 0.0
    var steps = 0.0
    var edit = Edit.none
    /// The pending choice. It can change until the roll is locked.
    var pick: Pick?
    /// The locked choice. It never changes.
    var outcome: Pick?
    var save = Save.none
    var saved = 0.0
    var receipt: String?
    var spared = false
    var onCamera = true

    /// Finished work. More than one of anything means work was duplicated.
    var copies = 0, previews = 0, raws = 0, edits = 0, saves = 0

    var label: String { id < 10 ? "0\(id)" : "\(id)" }
    var name: String { Self.names[id - 1] }
    var file: String { "DSC042\(label).ARW" }
    /// File name, capture time and size. A reconnect has to match all three.
    var fingerprint: String { "\(file)/09:\(10 + id * 3)/\(24_310 + id * 137) KB" }
    var megabytes: Double { Double(24_310 + id * 137) / 1000 }
    /// The edited photo this one could stand in for.
    var twin: Int? { [7: 1, 8: 5, 9: 6, 10: 4][id] }
    var editProgress: Double { steps / PhotosCedarRoll.editSteps }

    var fate: Fate {
        if !onCamera { return .removed }
        switch outcome {
        case nil: return .held
        case _ where spared: return .spared
        case .reject: return .marked
        case .keep: return receipt == nil ? .protected : .released
        }
    }
}

struct PhotosCedarNote: Codable, Equatable, Identifiable {
    let id: Int
    let day: Int
    let second: Int
    let text: String
    let isKey: Bool
}

/// Strata's simulated pipeline. Plain values and rules: no timers, files, camera or network.
struct PhotosCedarRoll: Codable, Equatable {
    enum Link: String, Codable { case away, reading, copying, idle, clearing }
    enum Network: String, Codable {
        case vacation, home, cellular
        /// Megabits per second.
        var speed: Double { switch self { case .vacation: 20; case .home: 500; case .cellular: 12 } }
    }
    enum Stage: String {
        case empty, reading, copying, interrupted, uploading, offline, curating, sending, waiting, comparing, editing, stalled
        case choosing, picked, saving, unsaved, done, cleanup, clearing, finished
    }

    static let size = 12
    static let editSteps = 5.0
    static let previewMegabytes = 1.5
    /// What the simulated Dot does: ask widely, then edit fewer.
    private static let closerLook = 1...10
    private static let firstPass = 1...6
    private static let stumbles: Set<Int> = [2, 5]
    /// Simulated seconds per real second.
    private static let rush = 10.0
    private enum Pace {
        static let read = 1.0, copy = 0.5, curate = 2.4, compare = 2.5, step = 0.24, save = 0.8, clear = 0.24
    }

    private(set) var frames: [PhotosCedarFrame] = []
    private(set) var link = Link.away
    private(set) var network = Network.vacation
    private(set) var allowsCellular = false
    /// Holds RAWs, never previews, until the phone is on the home network.
    private(set) var waitsForHome = false
    /// Keeps the simulated screen on while copying. Nothing touches the phone's own setting.
    private(set) var keepsAwake = false
    private(set) var isAsleep = false
    private(set) var day = 0
    private(set) var notes: [PhotosCedarNote] = []
    private(set) var lockedAt: Int?
    /// Photos on the connected card that are proven to be from this roll. Empty while unplugged.
    private(set) var matched: Set<Int> = []
    private(set) var offersCleanup = false
    private(set) var reading = 0.0
    private(set) var curation = 0.0
    private(set) var comparison = 0.0
    private(set) var clearing: [Int] = []
    private(set) var clearTotal = 0
    private var clock = 10.0 * 3600 + 5 * 60
    private var card: [String] = []
    private var clearStep = 0.0
    private var stumbled: Set<Int> = []
    private var saveTrouble: Int?
    private var hadSaveTrouble = false
    private var lastWifi = Network.vacation

    // MARK: Reading the state

    subscript(id: Int) -> PhotosCedarFrame? { frames.first { $0.id == id } }
    var verifiedCount: Int { frames.count(where: \.verified) }
    var isVerified: Bool { !frames.isEmpty && frames.allSatisfy(\.verified) }
    /// Dot has seen every preview and asked for the RAWs it wants.
    var isCurated: Bool { frames.contains { $0.wanted != nil } }
    /// Dot has compared those RAWs and chosen what to edit.
    var hasCompared: Bool { comparison >= 1 }
    /// Every photo has a locked outcome.
    var isSettled: Bool { !frames.isEmpty && frames.allSatisfy { $0.outcome != nil } }
    var canTransfer: Bool { network != .cellular || allowsCellular }
    var canSendRaws: Bool { canTransfer && (!waitsForHome || network == .home) }
    /// Every RAW Dot asked to see. Far more than anyone will keep.
    var wanted: [PhotosCedarFrame] { frames.filter { $0.wanted == true } }
    var pendingRaws: [PhotosCedarFrame] { wanted.filter { $0.raw < 1 } }
    /// The few Dot chose to edit.
    var shortlist: [PhotosCedarFrame] { frames.filter { $0.edit != .none } }
    var megabytesLeft: Double {
        frames.reduce(0) { $0 + (1 - $1.preview) * Self.previewMegabytes } + pendingRaws.reduce(0) { $0 + (1 - $1.raw) * $1.megabytes }
    }
    func secondsLeft(on network: Network) -> Double { megabytesLeft * 8 / network.speed }
    /// The photo Dot is looking at right now.
    var underDot: Int? {
        let line = stage == .curating ? frames : stage == .comparing ? wanted : []
        let done = stage == .curating ? curation : comparison
        return line.isEmpty ? nil : line[min(line.count - 1, Int(done * Double(line.count)))].id
    }
    var stalled: [Int] { frames.filter { $0.edit == .stalled }.map(\.id) }
    var unsaved: [Int] { frames.filter { $0.save == .failed }.map(\.id) }
    var kept: [PhotosCedarFrame] { frames.filter { $0.outcome == .keep } }
    var marked: [Int] { frames.filter { $0.fate == .marked }.map(\.id) }
    var released: [Int] { frames.filter { $0.fate == .released }.map(\.id) }
    /// How many of this roll's originals are on the connected camera.
    var onCard: Int { frames.count { $0.onCamera && matched.contains($0.id) } }

    /// Finished edits you can judge now.
    var candidates: [PhotosCedarFrame] { frames.filter { $0.outcome == nil && $0.edit == .ready } }
    var undecided: [Int] { candidates.filter { $0.pick == nil }.map(\.id) }
    /// Photos the next lock settles: picked edits and photos that never got one. Anything undecided stays out of it.
    var lockable: [PhotosCedarFrame] { frames.filter { $0.outcome == nil && ($0.pick != nil || hasCompared && $0.edit == .none) } }
    /// Locking is offered only when no finished edit is still waiting for a pick.
    var canLock: Bool { !lockable.isEmpty && undecided.isEmpty }
    /// Unsettled photos the next lock leaves alone.
    var leftOut: [Int] { frames.filter { $0.outcome == nil }.map(\.id).filter { id in !lockable.contains { $0.id == id } } }

    var isBusy: Bool {
        if link == .clearing || (link == .reading || link == .copying) && !isAsleep { return true }
        if frames.isEmpty { return false }
        if canTransfer, frames.contains(where: { ($0.verified && $0.preview < 1) || $0.save == .running }) { return true }
        if !isCurated { return frames.allSatisfy { $0.preview >= 1 } }
        if pendingRaws.isEmpty ? !hasCompared : canSendRaws { return true }
        return frames.contains { $0.edit == .working || $0.edit == .queued && $0.raw >= 1 }
    }

    /// The one thing worth telling the user about, most important first.
    var stage: Stage {
        switch link {
        case .reading: return .reading
        case .copying: return .copying
        case .clearing: return .clearing
        case .away, .idle: break
        }
        if frames.isEmpty { return .empty }
        if !isVerified { return .interrupted }
        if offersCleanup { return .cleanup }
        if frames.contains(where: { $0.save == .running }) { return canTransfer ? .saving : .offline }
        if !unsaved.isEmpty { return .unsaved }
        if frames.contains(where: { $0.preview < 1 }) { return canTransfer ? .uploading : .offline }
        if !isCurated { return .curating }
        if !pendingRaws.isEmpty, canSendRaws { return .sending }
        let onHold = pendingRaws.isEmpty ? nil : canTransfer ? Stage.waiting : .offline
        if !hasCompared { return onHold ?? .comparing }
        // A RAW on hold for one more edit never keeps the other photos from being reviewed and locked.
        if frames.contains(where: { $0.edit == .working || $0.edit == .queued && $0.raw >= 1 }) { return .editing }
        if !stalled.isEmpty { return .stalled }
        if !undecided.isEmpty { return .choosing }
        if canLock { return .picked }
        return onHold ?? (marked.isEmpty ? .finished : .done)
    }

    // MARK: What the user does

    mutating func plugIn(stranger: Bool = false) {
        guard link == .away else { return }
        clock += 20
        link = .reading
        reading = 0
        let originals = frames.isEmpty ? (1...Self.size).map { PhotosCedarFrame(id: $0) } : frames.filter(\.onCamera)
        card = stranger ? (1...Self.size).map { "DSC091\($0).ARW/16:20/19 MB" } : originals.map(\.fingerprint)
    }

    mutating func unplug() {
        guard link != .away else { return }
        let was = link
        clock += 10
        disconnect()
        switch was {
        case .reading: note("Unplugged before the card was read. Nothing was copied.")
        case .copying: note("Cable pulled at \(verifiedCount) of \(frames.count). \(Self.count(frames.count - verifiedCount)) still only on the camera.")
        case .clearing: note("Cable pulled while deleting. \(Self.count(marked.count)) still marked.")
        case .idle, .away: note("Camera unplugged.")
        }
    }

    mutating func setNetwork(_ value: Network) {
        guard network != value else { return }
        let partial = pendingRaws.first { $0.raw > 0 }.map { " \($0.label) picks up at \(Int($0.raw * 100)) percent." } ?? ""
        network = value
        if value != .cellular { lastWifi = value }
        switch value {
        case .vacation: note("Vacation Wi-Fi, 20 Mbps." + partial)
        case .home: note("Home network, 500 Mbps." + partial)
        case .cellular: note(canTransfer ? "Left Wi-Fi. Transfers continue on cellular." : "Left Wi-Fi. Transfers wait.")
        }
    }

    mutating func rejoinWifi() { setNetwork(lastWifi) }

    mutating func setWaitsForHome(_ waits: Bool) {
        guard waitsForHome != waits else { return }
        waitsForHome = waits
        note(waits ? "RAWs wait for the home network. Previews don't." : "RAWs go out on any allowed network.")
    }

    mutating func setKeepsAwake(_ on: Bool) {
        guard keepsAwake != on else { return }
        keepsAwake = on
        note(on ? "Screen stays awake while copying." : "Screen may sleep while copying.")
    }

    /// The screen goes dark by itself. Copying needs Muffly open, so it pauses. Uploads don't.
    mutating func sleep() {
        guard link == .reading || link == .copying, !keepsAwake, !isAsleep else { return }
        isAsleep = true
        for index in frames.indices where !frames[index].verified { frames[index].copied = 0 }
        note(link == .reading ? "Screen went dark. Reading the card paused." : "Screen went dark. Copying paused at \(verifiedCount) of \(Self.size).")
    }

    mutating func wakeScreen() {
        guard isAsleep else { return }
        isAsleep = false
        note(link == .reading ? "Screen back on." : "Screen back on. Copying picks up at \(Self.list([verifiedCount + 1])).")
    }

    mutating func setCellular(_ allowed: Bool) {
        guard allowsCellular != allowed else { return }
        allowsCellular = allowed
        note(allowed ? "Cellular transfers turned on." : "Cellular transfers turned off.")
    }

    /// Picks an edit up at the step where it stopped.
    mutating func retryEdits(_ ids: [Int]) {
        let ids = ids.filter { self[$0]?.edit == .stalled }
        guard !ids.isEmpty else { return }
        for id in ids { change(id) { $0.edit = .queued } }
        note("Retrying \(Self.list(ids)) from step 4 of 5.")
    }

    /// The owner can always ask for more than Dot chose. A photo Dot saw only as a preview sends its RAW first.
    mutating func requestEdit(_ id: Int) {
        guard hasCompared, let frame = self[id], frame.edit == .none, frame.outcome == nil else { return }
        change(id) { $0.wanted = true; $0.edit = .queued }
        note("You asked Dot to edit \(frame.label).\(frame.raw < 1 ? " Its RAW goes first." : "")")
    }

    mutating func choose(_ pick: PhotosCedarFrame.Pick, for id: Int) {
        guard candidates.contains(where: { $0.id == id }) else { return }
        change(id) { $0.pick = pick }
    }

    /// Settles every lockable photo at once. Kept photos start saving; rejected originals are only marked.
    @discardableResult
    mutating func lock() -> Bool {
        let ids = lockable.map(\.id)
        guard !ids.isEmpty else { return false }
        for id in ids {
            change(id) {
                $0.outcome = $0.pick ?? .reject
                if $0.outcome == .keep { $0.save = .running }
            }
        }
        clock += 30
        lockedAt = Int(clock)
        let keeps = ids.filter { self[$0]?.outcome == .keep }
        if !hadSaveTrouble, !keeps.isEmpty {
            hadSaveTrouble = true
            saveTrouble = keeps.count > 1 ? keeps[1] : keeps[0]
        }
        note("You locked \(Self.count(ids.count)): \(keeps.count) kept, \(ids.count - keeps.count) rejected.")
        return true
    }

    mutating func retrySaves(_ ids: [Int]) {
        let ids = ids.filter { self[$0]?.save == .failed }
        guard !ids.isEmpty else { return }
        for id in ids { change(id) { $0.save = .running; $0.saved = 0 } }
        note("Saving \(Self.list(ids)) again.")
    }

    /// Leaves a settled original on the camera, or allows it to be deleted again.
    mutating func toggleSpared(_ id: Int) {
        guard let frame = self[id], frame.outcome != nil, frame.onCamera else { return }
        change(id) { $0.spared.toggle() }
        note(frame.spared ? "\(frame.label) can be deleted from the camera again." : "\(frame.label) stays on the camera.")
    }

    func removable(includingSaved: Bool) -> [Int] {
        guard link == .idle else { return [] }
        return (marked + (includingSaved ? released : [])).filter(matched.contains).sorted()
    }

    mutating func clearCamera(includingSaved: Bool) {
        let ids = removable(includingSaved: includingSaved)
        guard !ids.isEmpty else { return }
        clearing = ids
        clearTotal = ids.count
        clearStep = 0
        link = .clearing
        offersCleanup = false
    }

    mutating func declineCleanup() {
        guard offersCleanup else { return }
        offersCleanup = false
        note("You left the originals on the camera. They stay marked.")
    }

    /// The app starts again from its saved state. Unfinished work restarts; finished work is untouched.
    mutating func wake(nextDay: Bool) {
        let wasConnected = link != .away
        disconnect()
        if nextDay {
            day += 1
            clock = 8 * 3600 + 10 * 60
        } else {
            clock += 60
        }
        for index in frames.indices {
            if frames[index].edit == .working { frames[index].edit = .queued }
            if frames[index].save == .running { frames[index].saved = 0 }
            if frames[index].preview < 1 { frames[index].preview = 0 }
        }
        note(frames.isEmpty ? "Muffly reopened." : "Muffly reopened with all \(Self.count(frames.count)) where you left them.")
        if wasConnected, !nextDay { plugIn() }
    }

    // MARK: Time

    mutating func tick(_ seconds: Double) {
        guard isBusy else { return }
        clock += seconds * Self.rush
        if !isAsleep { runCamera(seconds) }
        runPreviews(seconds)
        runCuration(seconds)
        runRaws(seconds)
        runComparison(seconds)
        runEdits(seconds)
        runSaves(seconds)
    }

    /// Finishes what is happening now, and any short look by Dot after it. Never skips a decision.
    mutating func skip() {
        let start = stage
        var limit = 2000
        while isBusy, [start, .curating, .comparing].contains(stage), limit > 0 {
            tick(0.05)
            limit -= 1
        }
    }

    private mutating func runCamera(_ seconds: Double) {
        switch link {
        case .away, .idle: break
        case .reading:
            reading = min(1, reading + seconds / Pace.read)
            if reading >= 1 { finishReading() }
        case .copying:
            guard let index = frames.firstIndex(where: { !$0.verified }) else { return }
            frames[index].copied = min(1, frames[index].copied + seconds / Pace.copy)
            guard frames[index].copied >= 1 else { return }
            frames[index].verified = true
            frames[index].copies += 1
            note("\(frames[index].label) copied, read back and matched.", key: false)
            if isVerified {
                link = .idle
                note("All \(frames.count) originals verified. Safe to unplug.\(keepsAwake ? " The screen can sleep again." : "")")
            }
        case .clearing:
            clearStep += seconds / Pace.clear
            guard clearStep >= 1, let id = clearing.first else { return }
            clearStep = 0
            clearing.removeFirst()
            change(id) { $0.onCamera = false }
            note("\(Self.list([id])) deleted from the camera (simulated).", key: false)
            if clearing.isEmpty {
                link = .idle
                note("\(Self.count(clearTotal)) deleted from the camera (simulated).")
            }
        }
    }

    private mutating func finishReading() {
        if frames.isEmpty {
            frames = (1...Self.size).map { PhotosCedarFrame(id: $0) }
            note("Sony camera connected. \(frames.count) new photos.")
        }
        matched = Set(frames.filter { $0.onCamera && card.contains($0.fingerprint) }.map(\.id))
        if matched.isEmpty {
            link = .idle
            note("Camera connected. None of these photos are on it, so nothing can be deleted.")
        } else if !isVerified {
            link = .copying
            if verifiedCount > 0 {
                note("Camera back. \(verifiedCount) already here, \(frames.count - verifiedCount) to copy.")
            }
        } else {
            link = .idle
            offersCleanup = !removable(includingSaved: true).isEmpty
            note("Camera back. \(matched.count) of \(frames.count) match this roll. "
                 + (lockedAt == nil ? "Nothing can be deleted before you lock." : "Nothing copied twice."))
        }
    }

    private mutating func runPreviews(_ seconds: Double) {
        guard canTransfer, let index = frames.firstIndex(where: { $0.verified && $0.preview < 1 }) else { return }
        frames[index].preview = min(1, frames[index].preview + seconds / (network == .home ? 0.3 : 0.8))
        guard frames[index].preview >= 1 else { return }
        frames[index].previews += 1
        note("\(frames[index].label) preview sent.", key: false)
        if frames.allSatisfy({ $0.preview >= 1 }) { note("All \(frames.count) previews sent to Dot.") }
    }

    /// Dot looks at the previews. They only show where a closer look is needed. Nothing is rejected here.
    private mutating func runCuration(_ seconds: Double) {
        guard !frames.isEmpty, !isCurated, frames.allSatisfy({ $0.preview >= 1 }) else { return }
        curation = min(1, curation + seconds / Pace.curate)
        guard curation >= 1 else { return }
        for index in frames.indices { frames[index].wanted = Self.closerLook.contains(frames[index].id) }
        note("Dot asked for \(wanted.count) RAWs to look closer, 07 to 10 as possible alternatives. Nothing is kept or rejected.")
    }

    private mutating func runRaws(_ seconds: Double) {
        guard canSendRaws, let index = frames.firstIndex(where: { $0.wanted == true && $0.raw < 1 }) else { return }
        let simulated = frames[index].megabytes * 8 / network.speed
        frames[index].raw = min(1, frames[index].raw + seconds / max(0.2, simulated / Self.rush)) // Slow enough to see.
        guard frames[index].raw >= 1 else { return }
        frames[index].raws += 1
        note("\(frames[index].label) RAW sent, \(Int(frames[index].megabytes.rounded())) MB.", key: false)
        if pendingRaws.isEmpty, !hasCompared { note("All \(wanted.count) RAWs sent.") }
    }

    private mutating func runComparison(_ seconds: Double) {
        guard isCurated, !hasCompared, pendingRaws.isEmpty else { return }
        comparison = min(1, comparison + seconds / Pace.compare)
        guard hasCompared else { return }
        for index in frames.indices where Self.firstPass.contains(frames[index].id) { frames[index].edit = .queued }
        note("Dot is editing 01 to 06. 07 to 10 stay as possible alternatives.")
    }

    private mutating func runEdits(_ seconds: Double) {
        for index in frames.indices where frames[index].edit == .queued && frames[index].raw >= 1
            && frames.count(where: { $0.edit == .working }) < 2 {
            frames[index].edit = .working
        }
        for index in frames.indices where frames[index].edit == .working {
            let id = frames[index].id, label = frames[index].label
            frames[index].steps += seconds / Pace.step
            if Self.stumbles.contains(id), !stumbled.contains(id), frames[index].steps >= 3 {
                stumbled.insert(id)
                frames[index].steps = 3
                frames[index].edit = .stalled
                note("\(label) edit stalled. 3 of 5 steps kept.")
            } else if frames[index].steps >= Self.editSteps {
                frames[index].steps = Self.editSteps
                frames[index].edit = .ready
                frames[index].edits += 1
                note("\(label) edit ready.", key: false)
            }
        }
    }

    private mutating func runSaves(_ seconds: Double) {
        guard canTransfer, let index = frames.firstIndex(where: { $0.save == .running }) else { return }
        let id = frames[index].id, label = frames[index].label
        frames[index].saved += seconds / Pace.save
        if saveTrouble == id, frames[index].saved >= 0.6 {
            saveTrouble = nil
            frames[index].save = .failed
            frames[index].saved = 0
            note("\(label) didn't save. Its original is protected.")
        } else if frames[index].saved >= 1 {
            let receipt = String(format: "%04X", (id * 7919 + 24_593) & 0xFFFF)
            frames[index].saved = 1
            frames[index].save = .confirmed
            frames[index].receipt = receipt
            frames[index].saves += 1
            note("\(label) saved to Photos. Receipt \(receipt).")
        }
    }

    // MARK: Helpers

    private mutating func disconnect() {
        link = .away
        isAsleep = false
        matched = []
        card = []
        clearing = []
        offersCleanup = false
        for index in frames.indices where !frames[index].verified { frames[index].copied = 0 }
    }

    private mutating func change(_ id: Int, _ body: (inout PhotosCedarFrame) -> Void) {
        guard let index = frames.firstIndex(where: { $0.id == id }) else { return }
        body(&frames[index])
    }

    private mutating func note(_ text: String, key: Bool = true) {
        notes.append(PhotosCedarNote(id: notes.count, day: day, second: Int(clock), text: text, isKey: key))
    }

    static func count(_ number: Int) -> String { number == 1 ? "1 photo" : "\(number) photos" }

    /// "02", "02 and 05", "01, 03 and 04". Longer lists become a count.
    static func list(_ ids: [Int]) -> String {
        let labels = ids.sorted().map { $0 < 10 ? "0\($0)" : "\($0)" }
        guard labels.count > 1, let last = labels.last else { return labels.first ?? "" }
        return labels.count > 4 ? count(labels.count) : labels.dropLast().joined(separator: ", ") + " and " + last
    }

    /// "a few seconds", "about 40 sec", "about 2 min", whichever is nearest.
    static func duration(_ seconds: Double) -> String {
        switch seconds {
        case ..<8: "a few seconds"
        case ..<55: "about \(Int((seconds / 10).rounded()) * 10) sec"
        default: "about \(Int((seconds / 60).rounded())) min"
        }
    }

    static func weekday(_ day: Int) -> String {
        ["Friday", "Saturday", "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday"][day % 7]
    }

    static func time(_ second: Int) -> String {
        let hour = second / 3600 % 24, minute = second / 60 % 60
        return "\(hour % 12 == 0 ? 12 : hour % 12):\(minute < 10 ? "0" : "")\(minute) \(hour < 12 ? "AM" : "PM")"
    }
}
