import Foundation

struct Book: Codable, Identifiable {
    struct Segment: Codable {
        let title: String
        let seconds: Double
        let paths: [String]
    }
    struct Edition: Codable {
        let status: String
        let segments: [Segment]
    }

    let slug: String
    let title: String
    let owner_id: UUID
    let parts: Int
    let mime: String
    var edition: Edition?
    var id: String { slug }
    var valid: Bool {
        slug.hasPrefix("audio-") && UUID(uuidString: String(slug.dropFirst(6))) != nil && (1...4096).contains(parts)
    }
    var count: Int { edition?.segments.count ?? 1 }
    var duration: Double { edition?.segments.reduce(0) { $0 + $1.seconds } ?? 0 }
    func start(_ index: Int) -> Double {
        edition?.segments.prefix(index).reduce(0) { $0 + $1.seconds } ?? 0
    }
    func locate(_ seconds: Double) -> Int {
        guard let edition else { return 0 }
        var end = 0.0
        for (i, part) in edition.segments.enumerated() {
            end += part.seconds
            if seconds < end { return i }
        }
        return max(0, count - 1)
    }
    func offlineRange(from seconds: Double) -> Range<Int> {
        let first = locate(seconds)
        var stop = first
        while stop < count && start(stop) < seconds + 7200 { stop += 1 }
        return first..<stop
    }

    func paths(_ index: Int) throws -> [String] {
        guard valid, (0..<count).contains(index) else { throw URLError(.badURL) }
        let prefix = owner_id.uuidString.lowercased() + "/" + slug + "/"
        guard let edition else { return (0..<parts).map { prefix + String($0) } }
        let paths = edition.segments[index].paths
        guard !paths.isEmpty, paths.allSatisfy({ path in
            path.hasPrefix(prefix) && String(path.dropFirst(prefix.count)).range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
        }) else { throw URLError(.badURL) }
        return paths
    }
}

struct ListeningLog: Codable {
    struct Moment: Codable {
        let listener: UUID
        let label: String
        let at_ms: Int64
        let seconds: Double
        var played: Bool?
    }
    var saved: [Moment] = []
    var pending: [Moment] = []
    var moments: [Moment] { (pending + saved).sorted { $0.at_ms > $1.at_ms } }

    mutating func record(_ owner: UUID, seconds: Double, played: Bool, date: Date = .now) {
        let at = max(Int64(date.timeIntervalSince1970 * 1000), (pending.last?.at_ms ?? 0) + 1)
        pending.append(Moment(listener: owner, label: "You", at_ms: at, seconds: seconds, played: played))
    }

    mutating func acknowledge(_ batch: [Moment], with history: [Moment]) {
        let sent = Set(batch.map(\.at_ms))
        pending.removeAll { sent.contains($0.at_ms) }
        saved = history
    }
}
