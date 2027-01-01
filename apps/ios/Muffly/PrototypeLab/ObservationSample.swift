import Foundation

/// This sample lives only in the presented view. No account, persistence or notification APIs.
struct ObservationSample {
    enum Medicine: String, CaseIterable {
        case a = "Sample A", b = "Sample B", c = "Sample C"
    }
    enum Symptom: String, CaseIterable {
        case drowsy = "Drowsiness", restless = "Restlessness", foggy = "Brain fog"
    }
    struct Prompt: Identifiable {
        let id = UUID()
        let title: String
        let time: Date
    }
    enum Kind {
        case dose(Medicine, Int, [Prompt])
        case feeling(Symptom, Int, Prompt?)
    }
    struct Event: Identifiable {
        let id = UUID()
        let time: Date
        let kind: Kind
        var context: [String] = []
        var note = ""

        var title: String {
            switch kind {
            case .dose(let medicine, let count, _):
                "\(medicine.rawValue) · \(count) \(count == 1 ? "unit" : "units")"
            case .feeling(let symptom, let rating, _):
                "\(symptom.rawValue) · \(rating)/4"
            }
        }
    }

    var events: [Event] = []

    static func prompts(at dose: Date, hours: Set<Int>, morning: Date?, calendar: Calendar = .current) -> [Prompt] {
        var result = hours.sorted().map {
            Prompt(title: "+\($0)h", time: dose.addingTimeInterval(Double($0) * 3600))
        }
        if let morning, let tomorrow = calendar.date(byAdding: .day, value: 1, to: dose),
           let time = calendar.date(bySettingHour: calendar.component(.hour, from: morning),
                                    minute: calendar.component(.minute, from: morning), second: 0, of: tomorrow) {
            result.append(Prompt(title: "Next morning", time: time))
        }
        return result
    }

    static func example(now: Date = .now, calendar: Calendar = .current) -> Self {
        let today = calendar.startOfDay(for: now)
        let day = calendar.date(byAdding: .day, value: calendar.component(.hour, from: now) < 8 ? -2 : -1, to: today)!
        func at(_ h: Int, _ m: Int) -> Date {
            calendar.date(bySettingHour: h, minute: m, second: 0, of: day)!
        }
        let a = prompts(at: at(14, 10), hours: [1, 2], morning: nil, calendar: calendar)
        let b = prompts(at: at(20, 20), hours: [], morning: at(7, 30), calendar: calendar)
        return Self(events: [
            Event(time: at(13, 55), kind: .feeling(.drowsy, 0, nil), context: ["Coffee"], note: "Baseline · Wide awake before lunch."),
            Event(time: at(14, 10), kind: .dose(.a, 1, a), context: ["With food"]),
            Event(time: at(16, 10), kind: .feeling(.drowsy, 4, a[1]), note: "Very drowsy. Hard to keep my eyes open."),
            Event(time: at(19, 5), kind: .feeling(.drowsy, 1, nil), note: "Feeling better again."),
            Event(time: at(20, 20), kind: .dose(.b, 1, b)),
            Event(time: b[0].time.addingTimeInterval(720), kind: .feeling(.drowsy, 2, b[0]),
                  context: ["Short sleep"], note: "Still groggy this morning.")
        ])
    }

    var outstanding: [(source: Event, prompt: Prompt)] {
        let answered = Set(events.compactMap {
            if case .feeling(_, _, let p) = $0.kind { return p?.id }
            return nil
        })
        return events.flatMap { event -> [(Event, Prompt)] in
            guard case .dose(_, _, let prompts) = event.kind else { return [] }
            return prompts.filter { !answered.contains($0.id) }.map { (event, $0) }
        }.sorted { $0.1.time < $1.1.time }
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
    }

    func context(at event: Event) -> String {
        guard case .feeling = event.kind else { return "" }
        return Medicine.allCases.compactMap { medicine -> String? in
            let latest = events.filter {
                guard $0.time <= event.time, case .dose(let m, _, _) = $0.kind else { return false }
                return m == medicine
            }.map(\.time).max()
            guard let latest else { return nil }
            return "\(medicine.rawValue) \(Self.elapsed(event.time.timeIntervalSince(latest))) ago"
        }.joined(separator: "  ·  ")
    }

    static func promptStatus(_ prompt: Prompt, now: Date) -> String {
        let delay = now.timeIntervalSince(prompt.time)
        return delay < 0 ? "Upcoming" : delay < 3600 ? "Due" : "Missed"
    }

    static func response(_ event: Event) -> String? {
        guard case .feeling(_, _, let prompt?) = event.kind else { return nil }
        let delay = event.time.timeIntervalSince(prompt.time)
        return "\(prompt.title) · " + (delay < 60 ? "on time" : "\(elapsed(delay)) late")
    }

    func report(includeNotes: Bool, now: Date) -> String {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = .current
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
        func line(_ event: Event) -> String {
            var parts = [stamp.string(from: event.time), event.title]
            parts += event.context
            if includeNotes && !event.note.isEmpty { parts.append(event.note) }
            var lines = [parts.joined(separator: " · ")]
            if case .feeling(_, _, let prompt?) = event.kind, let response = Self.response(event) {
                lines.append("  \(response) · planned \(stamp.string(from: prompt.time))")
            }
            if case .dose(_, _, let prompts) = event.kind {
                lines += prompts.map { "  \($0.title) planned \(stamp.string(from: $0.time))" }
            }
            return lines.joined(separator: "\n")
        }
        let pending = outstanding.map { source, prompt in
            "\(Self.promptStatus(prompt, now: now)) · \(stamp.string(from: prompt.time)) · \(prompt.title) for \(source.title) at \(stamp.string(from: source.time))"
        }
        return ([
            "FICTIONAL SAMPLE · Appointment observations",
            "As of \(stamp.string(from: now)) · \(TimeZone.current.identifier)",
            "Severity 0 (none) to 4 (very strong). Times show sequence only. No cause inferred.",
            includeNotes ? "Notes included." : "Free notes omitted."
        ] + events.sorted { $0.time < $1.time }.map(line)
           + ["Unanswered prompts · marked missed after 60 min"] + (pending.isEmpty ? ["None"] : pending))
            .joined(separator: "\n\n")
    }
}
