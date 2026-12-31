import SwiftUI

// "The Cut": an independent review concept over the same 24 offline frames. Re-cuts are
// scripted on device; nothing is sent to an agent and no photo library is touched.

enum CutLook: String {
    case original = "Original colors"
    case film = "Film look"
    case mono = "Black & white"
    case warm = "Warmer"
}

struct CutRound {
    /// The words that produced this round; nil for the first proposal.
    let ask: String?
    let bands: [Int: CoastBand]
    let tenths: [Int: Int]
    let look: CutLook
    var selected: Set<Int>
    /// Frozen when the round is made, so Changes never reshuffles under a tap.
    var before: Set<Int> = []
    var started: Set<Int> = []

    var name: String {
        guard let ask else { return "First cut" }
        return "“\(ask.count > 28 ? ask.prefix(27) + "…" : ask[...])”"
    }
    var proposed: Set<Int> { Set(bands.filter { $0.value == .picks }.keys) }

    static var first: CutRound {
        let frames = (0..<24).map(CoastFrame.init)
        return CutRound(
            ask: nil,
            bands: Dictionary(uniqueKeysWithValues: frames.map { ($0.id, $0.band) }),
            tenths: Dictionary(uniqueKeysWithValues: frames.map { ($0.id, $0.verdict.scoreTenths ?? 0) }),
            look: .original,
            selected: Set(frames.filter { $0.band == .picks }.map(\.id)))
    }
}

/// Turns a short request into a new proposal. It knows a handful of phrases and says so otherwise.
enum CutDirector {
    static let suggestions = ["Make it more artsy", "Just the people", "Tighter, top 6", "Black and white"]

    private static let artsy = (picks: [3, 9, 23, 1, 19, 15, 12, 6], optional: [10, 21, 22, 20, 0, 16, 17, 13])
    private static let people = (picks: [0, 4, 7, 5, 10, 12], optional: [6, 19, 17, 22])
    private static let scenery = (picks: [1, 3, 9, 11, 8, 13, 18, 15], optional: [23, 20, 16, 21])
    private static let dog = (picks: [2, 14], optional: [Int]())

    static func round(for ask: String, after previous: CutRound) -> CutRound? {
        let words = ask.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "&" }.map(String.init)
        let text = " " + words.joined(separator: " ") + " "
        func has(_ phrases: String...) -> Bool { phrases.contains { text.contains(" \($0) ") } }

        let noPeople = has("no people", "without people", "fewer people", "less people")
        // A negation this script can't honor must not be read as its opposite.
        let negated = words.contains { ["no", "not", "less", "without", "dont", "don"].contains($0) }
        if negated && !noPeople && !has("no filter", "no edit", "no edits") { return nil }

        var subject: (picks: [Int], optional: [Int])?
        var look: CutLook?
        if noPeople || has("landscape", "landscapes", "scenery", "nature") {
            subject = scenery
        } else if has("artsy", "artistic", "art", "moody", "abstract", "cinematic") {
            subject = artsy
            look = .film
        } else if has("people", "friends", "faces", "portraits") {
            subject = people
        } else if has("dog", "dogs", "retriever") {
            subject = dog
        }
        if has("black and white", "black & white", "b&w", "mono", "monochrome") { look = .mono }
        if has("warm", "warmer") { look = .warm }
        if has("no filter", "no edit", "no edits", "original colors") { look = .original }

        var count: Int?
        if has("tighter", "tight", "fewer", "top", "best") && !noPeople {
            let spelled = ["three": 3, "four": 4, "five": 5, "six": 6, "eight": 8, "ten": 10]
            count = words.compactMap { Int($0) ?? spelled[$0] }.first ?? 6
        }
        guard subject != nil || look != nil || count != nil else { return nil }

        var bands = previous.bands
        var tenths = previous.tenths
        if let subject {
            let rest = (0..<24).filter { !subject.picks.contains($0) && !subject.optional.contains($0) }
            for (rank, id) in subject.picks.enumerated() { (bands[id], tenths[id]) = (.picks, 97 - rank * 2) }
            for (rank, id) in subject.optional.enumerated() { (bands[id], tenths[id]) = (.maybe, 79 - rank * 2) }
            for (rank, id) in rest.enumerated() { (bands[id], tenths[id]) = (.low, 62 - rank) }
        }
        if let count {
            // Tighter narrows the current picks first, so a high-scoring optional frame can't slip in.
            let ranked = (0..<24).sorted { (tenths[$0]!, $1) > (tenths[$1]!, $0) }
            let pool = subject?.picks
                ?? ranked.filter { bands[$0] == .picks } + ranked.filter { bands[$0] != .picks }
            let keep = Set(pool.prefix(max(1, min(24, count))))
            for id in 0..<24 {
                if keep.contains(id) { bands[id] = .picks } else if bands[id] == .picks { bands[id] = .maybe }
            }
        }
        let title = ask.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = CutRound(ask: title, bands: bands, tenths: tenths, look: look ?? previous.look, selected: [])
        next.selected = subject == nil && count == nil ? previous.selected : next.proposed
        return next
    }
}

enum CutOutcome {
    case applied, unchanged, unknown
}

enum CutSort: String {
    case score = "Score"
    case time = "Time"
    case changes = "Changes"
}

struct CutSection: Identifiable, Equatable {
    enum Style: Equatable {
        case columns(Int)
        /// Chronological rows in which picks are twice as wide.
        case story
    }
    let id: String
    let title: String
    let detail: String
    /// Short name under the index strip.
    let short: String
    let ids: [Int]
    let style: Style
}

@MainActor @Observable
final class CutModel {
    static let moments: [(name: String, ids: [Int])] = [
        ("First light at camp", [20, 8, 21, 9]),
        ("Out on the cliff", [12, 0, 1, 13]),
        ("In the surf", [14, 2, 3, 15, 22, 10, 6]),
        ("Wind and the lighthouse", [7, 19, 18, 23, 11]),
        ("Around the fire", [16, 4, 17, 5]),
    ]

    let frames = (0..<24).map(CoastFrame.init)
    private(set) var rounds = [CutRound.first]
    private(set) var current = 0
    var sort = CutSort.score
    /// Photos the person added or removed by hand. A re-cut must not silently undo them.
    private(set) var kept: Set<Int> = []
    private(set) var dropped: Set<Int> = []

    var round: CutRound { rounds[current] }
    var selected: Set<Int> { round.selected }
    var added: Set<Int> { round.started.subtracting(round.before) }
    var removed: Set<Int> { round.before.subtracting(round.started) }
    var sorts: [CutSort] { added.isEmpty && removed.isEmpty ? [.score, .time] : [.score, .time, .changes] }

    func score(_ id: Int) -> String { String(format: "%.1f", Double(round.tenths[id] ?? 0) / 10) }
    func band(_ id: Int) -> CoastBand { round.bands[id] ?? .low }

    func toggle(_ id: Int) {
        if rounds[current].selected.remove(id) != nil {
            kept.remove(id)
            if round.proposed.contains(id) { dropped.insert(id) }
        } else {
            rounds[current].selected.insert(id)
            dropped.remove(id)
            if !round.proposed.contains(id) { kept.insert(id) }
        }
    }

    /// Anything but `.applied` leaves every round, the selection and the view as they were.
    @discardableResult
    func recut(_ ask: String) -> CutOutcome {
        guard var next = CutDirector.round(for: ask, after: round) else { return .unknown }
        guard next.bands != round.bands || next.look != round.look else { return .unchanged }
        if next.proposed != round.proposed { next.selected = next.selected.union(kept).subtracting(dropped) }
        next.before = selected
        next.started = next.selected
        // A re-cut from an earlier round replaces what came after it, so history stays one straight line.
        rounds = Array(rounds.prefix(current + 1)) + [next]
        current += 1
        if !added.isEmpty || !removed.isEmpty { sort = .changes } else if sort == .changes { sort = .score }
        return .applied
    }

    func show(round index: Int) {
        guard rounds.indices.contains(index) else { return }
        current = index
        if !sorts.contains(sort) { sort = .score }
    }

    private func ranked(_ ids: [Int]) -> [Int] {
        ids.sorted { (round.tenths[$0]!, $1) > (round.tenths[$1]!, $0) }
    }

    var sections: [CutSection] {
        let all = Array(0..<24)
        var result: [CutSection]
        switch sort {
        case .score:
            let tiers: [(CoastBand, String, Int)] = [
                (.picks, current == 0 ? "Sure about these" : "Best for this ask", 2),
                (.maybe, "Worth a look", 4), (.low, "Probably not", 4),
            ]
            result = tiers.map { band, detail, columns in
                let ids = ranked(all.filter { self.band($0) == band })
                return CutSection(id: band.rawValue, title: band.rawValue, detail: "\(ids.count) · \(detail)",
                                  short: band.rawValue, ids: ids, style: .columns(columns))
            }
        case .time:
            result = Self.moments.map { moment in
                let first = frames[moment.ids.first!].clock
                let last = frames[moment.ids.last!].clock
                return CutSection(id: moment.name, title: moment.name, detail: "\(first) – \(last)", short: first,
                                  ids: moment.ids, style: .story)
            }
        case .changes:
            let stayed = round.started.intersection(round.before)
            let never = Set(all).subtracting(round.started).subtracting(round.before)
            let groups: [(String, String, Set<Int>, Int)] = [
                ("Added", "Added", added, 2), ("Left out", "Out", removed, 4), ("Still in", "Kept", stayed, 4),
                ("Not picked either time", "Other", never, 6),
            ]
            result = groups.map { title, short, ids, columns in
                CutSection(id: title, title: title, detail: "\(ids.count)", short: short, ids: ranked(Array(ids)),
                           style: .columns(columns))
            }
        }
        return result.filter { !$0.ids.isEmpty }
    }

    var order: [Int] { sections.flatMap(\.ids) }
}

extension CoastFrame {
    var clock: String { String(time.dropLast(3)) }
}

/// Every frame's position, computed up front so jumps are exact and re-sorting can animate in place.
struct CutPlan: Equatable {
    struct Header: Identifiable, Equatable {
        let section: CutSection
        let y: CGFloat
        var id: String { section.id }
    }
    var tiles: [Int: CGRect] = [:]
    var headers: [Header] = []
    var height: CGFloat = 0

    static let gap: CGFloat = 2
    static let headerHeight: CGFloat = 46

    init(sections: [CutSection], width: CGFloat, isPick: (Int) -> Bool) {
        var y: CGFloat = 0
        for section in sections {
            headers.append(Header(section: section, y: y))
            y += Self.headerHeight
            switch section.style {
            case .columns(let count):
                let side = (width - Self.gap * CGFloat(count - 1)) / CGFloat(count)
                for (index, id) in section.ids.enumerated() {
                    tiles[id] = CGRect(x: CGFloat(index % count) * (side + Self.gap),
                                       y: y + CGFloat(index / count) * (side + Self.gap), width: side, height: side)
                }
                y += CGFloat((section.ids.count + count - 1) / count) * (side + Self.gap)
            case .story:
                for row in Self.rows(section.ids, isPick: isPick) {
                    let units = row.reduce(0) { $0 + (isPick($1) ? 2 : 1) }
                    let spaces = Self.gap * CGFloat(row.count - 1)
                    // A lone pick or two small frames keep a normal size instead of stretching across.
                    let unit = (width - spaces) / CGFloat(units < 3 ? 4 : units)
                    let picks = row.filter(isPick).count
                    let height: CGFloat =
                        picks == row.count ? min(unit * 2, width / 2)
                        : picks > 0 ? min(unit * 2, units < 4 ? 196 : 170) : min(unit, 150)
                    var x: CGFloat = 0
                    for id in row {
                        let w = unit * (isPick(id) ? 2 : 1)
                        tiles[id] = CGRect(x: x, y: y, width: w, height: height)
                        x += w + Self.gap
                    }
                    y += height + Self.gap
                }
            }
            y += 8
        }
        height = y
    }

    /// Splits a moment into chronological rows of about four units, without reordering.
    static func rows(_ ids: [Int], isPick: (Int) -> Bool) -> [[Int]] {
        var best: [(cost: Int, rows: [[Int]])] = [(0, [])]
        for end in 1...max(1, ids.count) where !ids.isEmpty {
            var choice = (cost: Int.max, rows: [[Int]]())
            for start in 0..<end {
                let row = Array(ids[start..<end])
                let units = row.reduce(0) { $0 + (isPick($1) ? 2 : 1) }
                guard units <= 5 else { continue }
                let cost = best[start].cost + (units < 3 ? 20 : (units - 4) * (units - 4))
                if cost < choice.cost { choice = (cost, best[start].rows + [row]) }
            }
            best.append(choice)
        }
        return best.last!.rows
    }
}
