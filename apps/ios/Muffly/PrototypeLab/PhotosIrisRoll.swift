import Foundation

/// A single in-memory sample. Advancing work is explicit so any interruption can be replayed.
struct PhotosIrisRoll {
    enum Phase { case start, scan, copy, upload, rawUpload, editing, stalled, choose, locked }
    enum Decision { case keep, reject }
    static let originals = Array(1...12)
    static let requests = Array(1...10)
    static let shortlist = Array(1...6)

    struct Card: Equatable {
        var id = "A"
        var frames = Dictionary(uniqueKeysWithValues: originals.map { ($0, "sample-content-\($0)") })
    }

    private(set) var phase: Phase = .start
    private(set) var day = 1
    private(set) var connected: Card?
    private(set) var verified: Set<Int> = []
    private(set) var uploaded: Set<Int> = []
    private(set) var rawSent: Set<Int> = []
    private(set) var edited: Set<Int> = []
    private(set) var decisions: [Int: Decision] = [:]
    private(set) var receipts: [Int: String] = [:]
    private(set) var log: [String] = []
    private(set) var checkedAfterLock = false
    var wifi = true
    var cellular = false
    var keepAwake = false
    var fastWiFi = false

    var mbps: Int { fastWiFi && wifi ? 200 : 20 }
    var rawSecondsLeft: Int? {
        guard phase == .rawUpload && online else { return nil }
        let megabits = (Self.requests.count - rawSent.count) * 40 * 8 // Simulated 40 MB per RAW
        return (megabits + mbps - 1) / mbps
    }

    var online: Bool { wifi || cellular }
    var needsCable: Bool { verified.count < Self.originals.count }
    var wrongCard: Bool { connected != nil && connected != Card() }
    var failures: [Int] { phase == .stalled ? Self.shortlist.filter { !edited.contains($0) } : [] }
    var undecided: [Int] { Self.shortlist.filter { decisions[$0] == nil } }
    var keeps: [Int] { Self.shortlist.filter { decisions[$0] == .keep } }
    var rejects: [Int] { Self.originals.filter { !keeps.contains($0) } }
    var missing: [Int] { phase == .locked ? keeps.filter { receipts[$0] == nil } : [] }
    var ready: Bool { phase == .choose && undecided.isEmpty }
    var confirmedCard: Bool { checkedAfterLock && connected == Card() }

    /// Eligibility is informational. There is no path from this sample to a camera or Photos.
    func eligible(_ id: Int) -> Bool {
        phase == .locked && confirmedCard && verified.contains(id) &&
        (rejects.contains(id) || receipts[id] != nil)
    }

    mutating func connect(_ card: Card = Card()) {
        connected = card
        checkedAfterLock = false
        guard !wrongCard else {
            record("Card or file mismatch. All originals held.")
            return
        }
        if phase == .start { phase = .scan }
        checkedAfterLock = phase == .locked
        record("Sony A matched • 12 files checked")
    }

    mutating func unplug() {
        guard connected != nil else { return }
        connected = nil
        checkedAfterLock = false
        record(needsCable ? "Copy paused • \(verified.count) verified" : "Camera unplugged • 12 RAWs in Muffly")
    }

    mutating func nextDay() {
        unplug()
        day += 1
        record("Sample reopened • progress restored")
    }

    mutating func advance() {
        switch phase {
        case .scan, .copy:
            guard connected == Card() else { return }
            let copying = phase == .scan ? Array(Self.originals.prefix(4)) : Self.originals
            let added = Set(copying).subtracting(verified)
            verified.formUnion(added)
            record("\(added.count) new RAWs verified • \(verified.count) total")
            phase = needsCable ? .copy : .upload
            if !needsCable && online {
                uploaded = Set(Self.originals.prefix(4))
                record("4 previews uploaded in background")
            }
        case .upload where online:
            uploaded = Set(Self.originals)
            rawSent = Set(Self.requests.prefix(2))
            phase = .rawUpload
            record("Dot reviewed 12 previews and requested 10 RAWs for a closer look")
        case .rawUpload where online:
            rawSent = Set(Self.requests)
            phase = .editing
            record("Dot reviewed 10 RAWs • 6 to edit, 4 alternatives")
        case .editing where online:
            edited = [1, 3, 4, 6]
            phase = .stalled
            record("4 edits ready • 02 and 05 stalled")
        default: break
        }
    }

    mutating func retryEdits(_ ids: [Int]) {
        guard online else { return }
        let outstanding = failures.filter(ids.contains)
        guard !outstanding.isEmpty else { return }
        edited.formUnion(outstanding)
        record("Edits recovered • " + Self.list(outstanding))
        if failures.isEmpty { phase = .choose }
    }

    mutating func mark(_ id: Int, _ decision: Decision?) {
        guard phase == .choose, edited.contains(id) else { return }
        decisions[id] = decision
    }

    mutating func lock() {
        guard ready, online else { return }
        phase = .locked
        checkedAfterLock = false
        record("Locked • \(keeps.count) keeps, \(rejects.count) rejects")
        // One Photos write fails after the edited copies download.
        for id in keeps.dropLast() { acknowledge(id) }
        if let id = missing.first { record("Photos save failed • \(Self.number(id)) held") }
    }

    mutating func retrySave(_ id: Int) {
        guard missing.contains(id) else { return }
        acknowledge(id)
    }

    private mutating func acknowledge(_ id: Int) {
        let receipt = "A-\(Self.number(id)) • Day \(day)"
        receipts[id] = receipt
        record("Photos receipt \(receipt)")
    }

    private mutating func record(_ text: String) { log.append("Day \(day)  ·  \(text)") }

    static func number(_ id: Int) -> String { String(format: "%02d", id) }
    static func list(_ ids: [Int]) -> String { ids.map(number).joined(separator: ", ") }
}
