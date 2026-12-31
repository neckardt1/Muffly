import Foundation

/// A local proof, not an import. The original editorial verdict never depends on a check or a look.
struct LightTableSession {
    enum Look: String {
        case original = "Original"
        case artsy = "Artsy"
        case mono = "Black & white"
    }

    struct Round: Equatable {
        var picks: Set<Int>
        var look: Look = .original
        var direction = "Sure picks"
    }

    enum Change: String {
        case added = "Added"
        case removed = "Removed"
        case edited = "Edited"
    }

    let frames = (0..<24).map(CoastFrame.init)
    var byTime = false
    var focus = 0
    private(set) var previous: [Round] = []
    private(set) var current: Round

    init() {
        current = Round(picks: Set(frames.filter { $0.band == .picks }.map(\.id)))
    }

    private var ranked: [CoastFrame] { frames.sorted { $0.verdict.rankScore > $1.verdict.rankScore } }
    var ordered: [CoastFrame] { byTime ? frames.sorted { $0.minute < $1.minute } : ranked }
    var review: [CoastFrame] { ordered.filter { current.picks.contains($0.id) } }
    var changes: [CoastFrame] { ordered.filter { change($0.id) != nil } }

    func change(_ id: Int) -> Change? {
        guard let last = previous.last else { return nil }
        if last.picks.contains(id) != current.picks.contains(id) {
            return current.picks.contains(id) ? .added : .removed
        }
        return last.look == current.look ? nil : .edited
    }

    mutating func toggle(_ id: Int) {
        if !current.picks.insert(id).inserted { current.picks.remove(id) }
    }

    // Keep the next print under the loupe when the current one leaves the review.
    mutating func removeFromReview() {
        let index = review.firstIndex { $0.id == focus } ?? 0
        current.picks.remove(focus)
        let remaining = review
        if !remaining.isEmpty { focus = remaining[min(index, remaining.count - 1)].id }
    }

    // A jump walks just the matching prints, in the current sort order.
    mutating func step(in candidates: [CoastFrame], backward: Bool = false) {
        guard let first = candidates.first, let last = candidates.last else { return }
        guard let index = candidates.firstIndex(where: { $0.id == focus }) else {
            focus = backward ? last.id : first.id
            return
        }
        let count = candidates.count
        focus = candidates[(index + (backward ? count - 1 : 1)) % count].id
    }

    /// Only the displayed sample directions are implemented. Never pretend to send free text to Dot.
    func proposal(_ input: String) -> Round? {
        let direction = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = direction.lowercased().trimmingCharacters(in: .punctuationCharacters)
            .split { $0.isWhitespace || $0 == "&" }.map(String.init)
        var next = current
        next.direction = direction
        switch words {
        case ["sure", "picks"]:
            next.picks = Set(frames.filter { $0.band == .picks }.map(\.id))
        case ["include", "optional"]:
            next.picks.formUnion(frames.filter { $0.band == .maybe }.map(\.id))
        case ["artsy"], ["more", "artsy"], ["make", "it", "more", "artsy"]:
            next.look = .artsy
        case ["black", "white"], ["black", "and", "white"], ["mono"]:
            next.look = .mono
        case ["original", "color"]:
            next.look = .original
        default:
            let countWords = words.first == "pick" ? words.dropFirst() : words[...]
            guard countWords.count == 2, countWords.first == "top", let value = countWords.last,
                let count = Int(value), (1...frames.count).contains(count)
            else { return nil }
            next.picks = Set(ranked.prefix(count).map(\.id))
        }
        return next
    }

    mutating func apply(_ next: Round) {
        previous.append(current)
        current = next
        if next.look == previous.last?.look {
            let changed = changes
            focus = changed.first(where: { next.picks.contains($0.id) })?.id ?? changed.first?.id ?? focus
        }
    }

    mutating func undo() {
        if let last = previous.popLast() { current = last }
    }
}
