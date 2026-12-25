import Foundation

struct PracticeItem: Codable, Identifiable {
    let round_id, event_id, card_id, item_kind, front: String
    let opportunity_id, back, due_at, finished_at: String?
    let revision, position: Int
    let returning_card: Bool?
    let paired_action: Bool
    var answer: String?
    let answered_at: String?
    var id: String { event_id }
    var action: Bool { item_kind == "action" }

    static let grades = ["miss", "hard", "medium", "easy"]
    static let outcomes = ["yes", "no", "no_opportunity", "skip"]
}

struct PracticeRound: Codable {
    var items: [PracticeItem]
    let waiting, undo: String?
    let repeats: Int

    var id: String? { items.first?.round_id }
    var finished: Bool { items.first?.finished_at != nil }
    var memory: Bool { items.contains { !$0.action } }
    var total: Int { Set(items.map(\.card_id)).count }
    var attempts: Int { items.filter { PracticeItem.grades.contains($0.answer ?? "") }.count }
    var completed: Int { Set(items.filter { $0.answer != nil }.map(\.card_id)).count }

    func current(_ revealed: String?) -> PracticeItem? {
        guard !finished else { return nil }
        let remaining = items.filter { $0.answer == nil }
        let reviews = remaining.filter { !$0.action }
        return reviews.first { $0.id == revealed } ?? reviews.first { $0.returning_card == true }
            ?? reviews.first ?? remaining.first
    }

    static func read(_ data: Data, id: String) throws -> Self {
        var round = try JSONDecoder().decode(Self.self, from: data)
        round.items.sort { $0.position < $1.position }
        guard round.id == id, Set(round.items.map(\.id)).count == round.items.count,
              round.items.enumerated().allSatisfy({ index, row in
                  row.position == index && row.round_id == id && row.revision >= 0 &&
                  (row.action ? row.opportunity_id != nil : row.item_kind == "review" && row.back != nil)
              }) else { throw URLError(.badServerResponse) }
        return round
    }
}

struct PracticeAnswer: Codable {
    let item: PracticeItem
    let value, timestamp: String

    var graded: Bool { !item.action || (item.paired_action && ["yes", "no"].contains(value)) }
    var fields: [String: Any] {
        var fields: [String: Any] = ["card_id": item.card_id, "revision": item.revision]
        if let opportunity = item.opportunity_id {
            fields["opportunity_id"] = opportunity
            fields["action_id"] = item.id
            fields["outcome"] = value
            fields["answered_at"] = timestamp
        } else {
            fields["review_id"] = item.id
            fields["grade"] = value
            fields["reviewed_at"] = timestamp
        }
        return fields
    }

    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    func verified(_ data: Data) throws -> Bool {
        let json = try JSONSerialization.jsonObject(with: data)
        guard let row = (json as? [[String: Any]])?.first ?? json as? [String: Any],
              row["card_id"] as? String == item.card_id,
              row["revision"] as? Int == item.revision + (graded ? 1 : 0),
              let recorded = Self.date(timestamp) else { return false }
        if graded {
            guard let due = Self.date(row["due_at"] as? String) else { return false }
            return row["review_id"] as? String == item.id && due > recorded
        }
        return row["action_id"] as? String == item.id && row["outcome"] as? String == value &&
            row["opportunity_id"] as? String == item.opportunity_id &&
            Self.date(row["answered_at"] as? String) == recorded
    }
}

struct PracticeState: Codable {
    struct Feedback: Codable {
        let id, card, kind, note: String
    }
    var round: PracticeRound?
    var pending: [PracticeAnswer] = []
    var feedback: [Feedback] = []
    var revealed: String?
    var current: PracticeItem? { round?.current(revealed) }

    mutating func answer(_ id: String, _ value: String, at date: Date = .now) -> Bool {
        guard let item = current, item.id == id, let index = round?.items.firstIndex(where: { $0.id == id }),
              item.action ? PracticeItem.outcomes.contains(value) :
                (revealed == id && PracticeItem.grades.contains(value)) else { return false }
        let time = date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        pending.append(PracticeAnswer(item: item, value: value, timestamp: time))
        round?.items[index].answer = value
        revealed = nil
        return true
    }
}
