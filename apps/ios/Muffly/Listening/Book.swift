import Foundation

struct ListeningRates {
    var choices: [String: Int]
    let fallback: Int
    func speed(_ slug: String) -> Int {
        if let chosen = choices[slug] { return chosen }
        guard !choices.isEmpty else { return (50...300).contains(fallback) ? fallback : 100 }
        let mean = Double(choices.values.reduce(0,+)) / Double(choices.count)
        return Int((mean / 5).rounded()) * 5
    }
}

struct Book: Codable, Identifiable {
    struct Segment: Codable {
        let title: String
        let seconds: Double
        let paths: [String]
        var model: String?
    }
    struct Trial: Codable {
        let status: String
        let first, count, extra_cents, total_cents: Int
        let can_manage: Bool
    }
    struct Edition: Codable {
        let status: String
        let segments: [Segment]
        var estimated_seconds: Double?
        var trial: Trial?
    }

    let slug: String
    let title: String
    let owner_id: UUID
    let parts: Int
    let mime: String
    var edition: Edition?
    var household: Bool?
    var id: String { slug }
    var valid: Bool {
        slug.hasPrefix("audio-") && UUID(uuidString: String(slug.dropFirst(6))) != nil && (1...4096).contains(parts)
    }
    var count: Int { edition?.segments.count ?? 1 }
    var duration: Double { edition?.segments.reduce(0) { $0 + $1.seconds } ?? 0 }
    func atNarrationFrontier(_ position: Double) -> Bool {
        edition.map { $0.status != "complete" && position >= duration } ?? false
    }
    // Time until the first missing local file, not the sum of scattered downloads.
    func offlineAhead(at position: Double, cached: (Int) -> Bool) -> Double {
        guard edition != nil, position < duration else { return 0 }
        let first = locate(position)
        var end = start(first)
        for i in first..<count {
            guard cached(i) else { break }
            end += edition?.segments[i].seconds ?? 0
        }
        return max(0, end - position)
    }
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
    // Include only existing files that overlap this absolute playback interval.
    func files(from start: Double, to end: Double) -> Range<Int> {
        guard count > 0, start < end, start < duration else { return 0..<0 }
        let first = locate(start)
        var limit = first
        var cursor = self.start(first)
        while limit < count && cursor < end {
            cursor += edition?.segments[limit].seconds ?? 0
            limit += 1
        }
        return first..<limit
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
    var fileDuration: Double?
    var saved: [Moment] = []
    var pending: [Moment] = []
    var moments: [Moment] { (pending + saved).sorted { $0.at_ms > $1.at_ms } }

    func progress(_ book: Book, owner: UUID, speed: Int, current: Double? = nil) -> (text: String, recent: Int64?) {
        let mine = moments.filter { $0.listener == owner }
        let position = current ?? mine.first?.seconds ?? 0
        let total = book.edition == nil ? fileDuration ?? 0 : book.duration
        let partial = book.edition.map { $0.status != "complete" } ?? false
        let stamp = mine.first { $0.played != false && $0.seconds > 0 }?.at_ms
        func time(_ value: Double) -> String {
            let n = Int(ceil(value))
            return n >= 3600 ? String(format: "%dh %02dm", n/3600, n/60%60) : String(format: "%d:%02d", n/60, n%60)
        }
        guard total > 0 else { return (partial ? "Queued" : time(position) + " · Duration unknown", stamp) }
        let left = max(0, total-position)
        if partial, let estimate = book.edition?.estimated_seconds, estimate > max(position,total) {
            let minutes = max(5, Int(((estimate-position)/Double(speed)/3).rounded()) * 5)
            let duration = minutes >= 60 ? "\(minutes/60)h \(minutes%60)m" : "\(minutes)m"
            return ("≈\(duration) left in book" + String(format: " at %.2f×", Double(speed)/100)
                + " · " + time(left*100/Double(speed)) + " ready", stamp)
        }
        if left == 0 { return (partial ? "Caught up · More pending" : "100% · Finished", partial ? stamp : nil) }
        let start = partial ? time(position) + " in" : "\(min(99, Int(position/total*100)))%"
        let remaining = time(left*100/Double(speed)) + (partial ? " ready" : " left")
        return (start + " · " + remaining + String(format: " at %.2f×", Double(speed)/100), stamp)
    }

    func ahead(of owner: UUID, at position: Double) -> [Moment] {
        var seen: Set<UUID> = [owner]
        return moments.filter { seen.insert($0.listener).inserted && $0.seconds > position }
    }

    mutating func record(_ owner: UUID, seconds: Double, played: Bool, date: Date = .now) {
        let at = max(Int64(date.timeIntervalSince1970 * 1000), (pending.last?.at_ms ?? 0) + 1)
        pending.append(Moment(listener: owner, label: "You", at_ms: at, seconds: seconds, played: played))
    }

    mutating func acknowledge(_ batch: [Moment], with history: [Moment]) {
        let previous = moments
        let sent = Set(batch.map(\.at_ms))
        pending.removeAll { sent.contains($0.at_ms) }
        saved = history.map { row in
            var value = row
            value.played = previous.first { $0.listener == row.listener && $0.at_ms == row.at_ms }?.played ?? row.played
            return value
        }
    }
}

// A seek window is independent of both the cached file and the listener's
// absolute position. Mirror the web reader's chapter boundaries.
struct ListeningChapter: Identifiable {
    let part: String
    var title: String
    var start: Double
    var end: Double
    var section = 0
    var id: Double { start }
    var length: Double { end - start }
    var parent: String? {
        title.contains(" › ") ? title.components(separatedBy: " › ").first : nil
    }
    var label: String {
        let name = title.components(separatedBy: " › ").last ?? title
        return section == 0 ? name : name + String(format: " · %d:%02d:%02d", Int(start)/3600, Int(start)/60%60, Int(start)%60)
    }
    var heading: String { parent.map { $0 + " · " + label } ?? label }

    static func timeline(_ files: [Book.Segment]) -> [Self] {
        var headings = [Self]()
        var joins = [Double]()
        var part = ""
        var end = 0.0
        for file in files {
            let title = file.title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let start = end
            joins.append(start)
            end += file.seconds
            if headings.last?.title == title {
                headings[headings.count - 1].end = end
                continue
            }
            if title.lowercased().hasPrefix("part ") { part = title }
            if title.range(of: #"^(appendix|epilogue|final note|afterword)\b"#,
                           options: [.regularExpression, .caseInsensitive]) != nil { part = "" }
            if let last = headings.last, last.title == part, last.length < 120 {
                headings[headings.count - 1].title = title
                headings[headings.count - 1].end = end
            } else {
                headings.append(Self(part: part, title: title, start: start, end: end))
            }
        }
        var result = [Self]()
        for var chapter in headings {
            if let previous = result.last, chapter.length < 120,
               previous.part == chapter.part, chapter.end - previous.start <= 2700 {
                result[result.count - 1].title += " · " + chapter.title
                result[result.count - 1].end = chapter.end
                continue
            }
            while chapter.length > 2700 {
                let limit = min(chapter.start + 2700, chapter.end - 120)
                let split = joins.last { $0 <= limit && $0 >= chapter.start + 120 }
                    ?? chapter.start + chapter.length / ceil(chapter.length / 2700)
                chapter.section += 1
                var window = chapter
                window.end = split
                result.append(window)
                chapter.start = split
            }
            if chapter.section > 0 { chapter.section += 1 }
            result.append(chapter)
        }
        return result
    }
}
