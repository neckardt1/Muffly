import Foundation

/// One simulated card manifest. Day changes drop the cable, not the roll or its receipts.
struct PhotosWaveRoll {
    enum Stage: Int, CaseIterable { case copy, previews, raws, edit, choose, save }
    enum Pace: Int, CaseIterable { case travel = 20, home = 400 }

    struct Source: Equatable {
        var camera = "Sony-A"
        var card = "A1"
        var manifest = "roll-01" // Stand-in for a fingerprint of the card's 12 RAWs.
    }

    struct Frame: Identifiable, Equatable {
        enum Work { case onCard, verified, previewSent, stalled, edited, noEdit }
        enum Consideration { case awaitingDot, firstPass, alternative, previewOnly }
        enum Outcome: Hashable { case pending, rejected, failed, downloaded, saved(receipt: String) }

        let id: Int
        var work: Work = .onCard
        var consideration: Consideration = .awaitingDot
        var rawSent = false
        var outcome: Outcome = .pending

        var number: String { String(format: "%02d", id) }
        var verified: Bool { work != .onCard }
        var previewSent: Bool { verified && work != .verified }
        var rawRequested: Bool { consideration == .firstPass || consideration == .alternative }
        var needsSave: Bool { outcome == .failed || outcome == .downloaded }
        var receipt: String? {
            if case .saved(let code) = outcome { return code }
            return nil
        }
        var eligibleOnMatch: Bool { verified && (outcome == .rejected || receipt != nil) }
    }

    private let original = Source()
    private(set) var source: Source?
    private(set) var matchedAfterLock = false
    private(set) var completedCheckDay: Int?
    private(set) var frames: [Frame] = []
    private(set) var picks: Set<Int> = []
    private(set) var day = 1
    private(set) var wifi = true
    private(set) var cellular = false
    var wifiPace = Pace.travel
    var keepAwake = false // Simulation only. Never alters the idle timer.
    private(set) var history: [String] = []

    var differentCard: Bool { source != nil && source != original }
    var copyingAllowed: Bool { source == original && !allVerified }
    var canUpload: Bool { wifi || cellular }
    var verifiedCount: Int { frames.filter(\.verified).count }
    var allVerified: Bool { !frames.isEmpty && verifiedCount == frames.count }
    var previewCount: Int { frames.filter(\.previewSent).count }
    var requested: [Frame] { frames.filter(\.rawRequested) }
    var rawSentCount: Int { frames.filter(\.rawSent).count }
    var stalled: [Frame] { frames.filter { $0.work == .stalled } }
    var outstanding: Frame? { frames.first(where: \.needsSave) }
    var savedCount: Int { frames.filter { $0.receipt != nil }.count }
    var locked: Bool { frames.contains { $0.outcome != .pending } }
    var stage: Stage {
        if !allVerified { return .copy }
        if previewCount < frames.count { return .previews }
        if rawSentCount < requested.count { return .raws }
        if !stalled.isEmpty { return .edit }
        return locked ? .save : .choose
    }

    // The estimate covers only the current queue: 0.5 MB per preview, 50 MB per RAW.
    // It depends on unsent frames, so a pause or pace change never restarts a transfer.
    var mbps: Int { wifi ? wifiPace.rawValue : cellular ? 12 : 0 }
    var megabitsLeft: Int {
        switch stage {
        case .previews: (frames.count - previewCount) * 4
        case .raws: (requested.count - rawSentCount) * 400
        default: 0
        }
    }
    var secondsLeft: Int? {
        guard canUpload, megabitsLeft > 0 else { return nil }
        return (megabitsLeft + mbps - 1) / mbps
    }
    var transferring: Bool { copyingAllowed || secondsLeft != nil }

    /// Only a fresh connection to the exact manifest can produce a camera plan.
    var cameraPlan: [Int] { matchedAfterLock ? frames.filter(\.eligibleOnMatch).map(\.id) : [] }

    mutating func connect(_ card: Source = Source()) {
        guard source == nil else { return }
        source = card
        guard card == original else {
            log("Different card. No originals matched or marked.")
            return
        }
        if frames.isEmpty {
            frames = (1...12).map { Frame(id: $0) }
            log("Sony · Card A1 scanned. Found 12 distinct RAWs.")
        } else {
            matchedAfterLock = locked
            if locked {
                log("Card A1 matched. \(cameraPlan.count) eligible for camera deletion, \(frames.count - cameraPlan.count) protected.")
            } else {
                log("Sony · Card A1 matched. Skipped \(verifiedCount) verified RAWs.")
            }
        }
    }

    mutating func disconnect() {
        guard source != nil else { return }
        if matchedAfterLock && cameraPlan.count == frames.count {
            completedCheckDay = day
            log("Camera check complete. Unplugged without deleting any originals.")
        } else {
            log(copyingAllowed ? "Copy paused. \(verifiedCount) RAWs secured in Muffly." : "Camera disconnected.")
        }
        source = nil
        matchedAfterLock = false
    }

    mutating func nextDay() {
        disconnect()
        day += 1
        keepAwake = false
        log("Reopened · RAW records: \(frames.count) · Save receipts: \(savedCount).")
    }

    mutating func advanceCopy() {
        guard copyingAllowed else { return }
        let remaining = frames.indices.filter { !frames[$0].verified }
        let batch = remaining.prefix(verifiedCount == 0 ? 4 : remaining.count)
        for i in batch { frames[i].work = .verified }
        log("Copied and verified \(batch.count) new RAWs. \(verifiedCount)/12 held locally.")
        startPreviews()
    }

    mutating func setNetwork(wifi: Bool, cellular: Bool) {
        guard self.wifi != wifi || self.cellular != cellular else { return }
        self.wifi = wifi
        self.cellular = cellular
        log("Wi-Fi \(wifi ? "available" : "offline") · Cellular uploads \(cellular ? "allowed" : "off").")
        startPreviews()
    }

    private mutating func startPreviews() {
        guard stage == .previews, previewCount == 0, canUpload else { return }
        for i in frames.indices.prefix(4) { frames[i].work = .previewSent }
        log("4 previews sent over \(wifi ? "Wi-Fi" : "cellular"). Camera no longer needed.")
    }

    mutating func finishPreviews() {
        guard stage == .previews, canUpload else { return }
        for i in frames.indices where !frames[i].previewSent { frames[i].work = .previewSent }
        // Scripted decisions by Dot, not local ranking or owner approval. Keep this
        // provenance on every frame after editing, including the ones with no edit.
        for i in frames.indices {
            switch frames[i].id {
            case 1...6: frames[i].consideration = .firstPass
            case 7...10: frames[i].consideration = .alternative
            default: frames[i].consideration = .previewOnly
            }
        }
        for i in frames.indices.prefix(2) { frames[i].rawSent = true }
        log("12 previews delivered. Dot requested 01–06, then added 07–10 for a closer look. 2 of 10 RAWs sent.")
    }

    mutating func finishRAWs() {
        guard stage == .raws, canUpload else { return }
        for i in frames.indices where frames[i].rawRequested && !frames[i].rawSent { frames[i].rawSent = true }
        keepAwake = false
        for i in frames.indices {
            if frames[i].consideration == .firstPass {
                frames[i].work = [2, 5].contains(frames[i].id) ? .stalled : .edited
            } else {
                frames[i].work = .noEdit
            }
        }
        log("10 RAWs delivered. Dot chose 6 for edits; 02 and 05 timed out. No originals rejected.")
    }

    mutating func retryEdits(_ ids: Set<Int>) {
        let retry = frames.indices.filter { frames[$0].work == .stalled && ids.contains(frames[$0].id) }
        guard !retry.isEmpty else { return }
        for i in retry { frames[i].work = .edited }
        log("Recovered edits \(retry.map { frames[$0].number }.joined(separator: ", ")). Other work unchanged.")
    }

    mutating func toggle(_ id: Int) {
        guard stage == .choose, frames.contains(where: { $0.id == id && $0.work == .edited }) else { return }
        if !picks.insert(id).inserted { picks.remove(id) }
    }

    /// The only decision boundary. A single chosen download fails on the first attempt.
    mutating func lock() {
        guard stage == .choose else { return }
        let failure = picks.max()
        for i in frames.indices {
            let id = frames[i].id
            if !picks.contains(id) { frames[i].outcome = .rejected }
            else if id == failure { frames[i].outcome = .failed }
            else { frames[i].outcome = .downloaded }
        }
        log("Locked \(picks.count) keeps and \(frames.count - picks.count) rejects. No files removed.")
        for id in picks.sorted() where id != failure { verifySave(id) }
        if let frame = outstanding { log("\(frame.number) download failed. Both RAW copies protected.") }
    }

    mutating func retrySave(_ id: Int) {
        guard let i = frames.firstIndex(where: { $0.id == id && $0.outcome == .failed }) else { return }
        frames[i].outcome = .downloaded
        log("\(frames[i].number) downloaded. Waiting for a Photos receipt.")
    }

    mutating func verifySave(_ id: Int) {
        guard let i = frames.firstIndex(where: { $0.id == id && $0.outcome == .downloaded }) else { return }
        let receipt = "A1-\(frames[i].number)-JPG"
        frames[i].outcome = .saved(receipt: receipt)
        log("Photos verified the edited copy · \(receipt).")
    }

    private mutating func log(_ message: String) {
        history.append("Day \(day) · \(message)")
    }
}
