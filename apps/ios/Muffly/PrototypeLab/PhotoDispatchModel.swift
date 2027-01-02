import Foundation

/// A deliberately small, entirely fictional batch. No file, network, Photos or camera APIs.
struct PhotoDispatchModel {
    enum Step: String { case idle, copy, preview, shortlist, edit, choose, download, save, done }
    enum Delivery: String { case pending, downloadFailed, downloaded, saveFailed, saved }

    private(set) var step = Step.idle
    private(set) var connected = false
    private(set) var verified = 0
    private(set) var previews = 0
    private(set) var rawUploads = 0
    private(set) var edits = Set<Int>()
    private(set) var failedEdits = Set<Int>()
    private(set) var picks = Set<Int>()
    private(set) var locked = false
    private(set) var deliveries = [Int: Delivery]()
    private(set) var matchedCard = false
    private(set) var wrongCard = false
    private(set) var wifiOnly = true
    private(set) var awake = true

    let total = 12
    let shortlist = Set(1...8)
    let contenders = Set(1...6)
    var safeToUnplug: Bool { connected && (verified == total || wrongCard) }
    var saved: Int { deliveries.values.filter { $0 == .saved }.count }
    var downloaded: Int { deliveries.values.filter { [.downloaded, .saveFailed, .saved].contains($0) }.count }
    var rejected: Set<Int> { locked ? Set(1...total).subtracting(picks) : [] }
    var eligible: Set<Int> { locked && saved == picks.count && matchedCard ? rejected : [] }

    mutating func connect(matching: Bool = true) {
        guard !connected else { return }
        if step == .idle { step = .copy; connected = true; return }
        connected = true
        wrongCard = !matching
        matchedCard = matching && step == .done
    }
    mutating func disconnect() {
        connected = false
        wrongCard = false
        matchedCard = false
    }
    mutating func advance() {
        switch step {
        case .idle: connect()
        case .copy:
            guard connected && !wrongCard else { return }
            verified = verified == 0 ? 7 : total
            if verified == total { step = .preview }
        case .preview:
            previews = total
            step = .shortlist
        case .shortlist:
            rawUploads = shortlist.count
            edits = Set(1...4)
            failedEdits = [5, 6]
            step = .edit
        case .edit:
            guard failedEdits.isEmpty else { return }
            step = .choose
        case .choose: break
        case .download:
            for id in picks where deliveries[id] == .pending {
                deliveries[id] = id == picks.min() ? .downloadFailed : .downloaded
            }
            if downloaded == picks.count { step = .save }
        case .save:
            for id in picks where deliveries[id] == .downloaded {
                deliveries[id] = id == picks.max() ? .saveFailed : .saved
            }
            if saved == picks.count { step = .done }
        case .done: break
        }
    }
    mutating func retryEdit(_ id: Int) {
        guard step == .edit, failedEdits.remove(id) != nil else { return }
        edits.insert(id)
    }
    mutating func select(_ id: Int) {
        guard step == .choose && edits.contains(id) && !locked else { return }
        if !picks.insert(id).inserted { picks.remove(id) }
    }
    mutating func selectRecommended() {
        guard step == .choose && !locked else { return }
        picks = [1, 2, 4]
    }
    mutating func lock() {
        guard step == .choose, !locked, !picks.isEmpty else { return }
        locked = true
        deliveries = Dictionary(uniqueKeysWithValues: picks.map { ($0, .pending) })
        step = .download
    }
    mutating func retryDelivery(_ id: Int) {
        if step == .download && deliveries[id] == .downloadFailed {
            deliveries[id] = .downloaded
            if downloaded == picks.count { step = .save }
        } else if step == .save && deliveries[id] == .saveFailed {
            deliveries[id] = .saved
            if saved == picks.count { step = .done }
        }
    }
    mutating func toggleWiFi() { wifiOnly.toggle() }
    mutating func toggleAwake() { awake.toggle() }
}
