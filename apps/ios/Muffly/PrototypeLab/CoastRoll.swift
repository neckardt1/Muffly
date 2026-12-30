import SwiftUI

// The two native studies use one immutable contact sheet. Each trial owns its selections.
enum CoastBand: String, CaseIterable {
    case picks = "Picks"
    case maybe = "Optional"
    case low = "Unlikely"
}
struct CoastFrame: Identifiable, Hashable {
    let id: Int
    var number: String { String(format: "DSC_%04d", 4018 + minute) }
    // Adjacent moments have neighboring timestamps, even when the score order differs.
    var minute: Int {
        [19, 25, 32, 34, 66, 73, 41, 48, 2, 5, 38, 59, 18, 26, 31, 35, 64, 72, 53, 49, 1, 4, 37, 58][id]
    }
    var time: String {
        let m = 60 * 6 + 3 + minute
        return String(format: "%d:%02d AM", m / 60, m % 60)
    }
    var subject: String {
        [
            "Portrait at sunrise", "Sea stacks", "Retriever in the surf", "Breaking wave", "Friends by the fire",
            "Guitar at camp", "Hikers on the ridge", "Portrait in a red scarf", "Camper van", "Light through pines",
            "Skipping stones", "Lighthouse", "Wind on the cliff", "Sea mist", "Dog shaking off water", "Foam",
            "Coffee by the fire", "Guitar strings", "Coastal road", "Scarf in motion", "Van at dusk",
            "Soft focus trees", "Footsteps", "Lighthouse in fog",
        ][id]
    }
    // Independent editorial decisions, including a high-scoring optional near-duplicate.
    var verdict: EditVerdict {
        let decision: EditVerdict.Decision
        switch id {
        case 0..<12: decision = .save
        case 12..<20: decision = .review
        default: decision = .reject
        }
        let sample = [98, 97, 95, 94, 93, 91, 90, 89, 88, 87, 85, 82, 92, 84, 81, 78, 76, 74, 70, 68, 56, 48, 42, 37]
        let tenths = sample[id]
        return EditVerdict(decision: decision, score: (tenths + 5) / 10, scoreTenths: tenths)
    }
    var score: String { verdict.scoreText }
    var band: CoastBand {
        switch verdict.decision {
        case .save: .picks
        case .review: .maybe
        case .reject: .low
        }
    }
}

@MainActor @Observable
final class CoastRoll {
    let frames = (0..<24).map(CoastFrame.init)
    var passes: [Set<Int>] = [Set(0..<12)]
    var round = 0
    var selected: Set<Int> { passes[round] }
    var byTime = false
    var sorted: [CoastFrame] {
        byTime ? frames.sorted { $0.minute < $1.minute } : frames.sorted { $0.verdict.rankScore > $1.verdict.rankScore }
    }
    var lastFrame: Int?
    var comparing: Int?
    func toggle(_ id: Int) {
        lastFrame = id
        if !passes[round].insert(id).inserted { passes[round].remove(id) }
    }
    func topThree(compare: Bool) {
        if passes.count == 1 {
            passes.append(Set(frames.sorted { $0.verdict.rankScore > $1.verdict.rankScore }.prefix(3).map(\.id)))
        }
        round = 1
        if compare { comparing = passes[0].symmetricDifference(selected).min() ?? 0 }
    }
}
