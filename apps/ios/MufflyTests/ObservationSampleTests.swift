import Foundation
import Testing
@testable import Muffly

@MainActor
struct ObservationSampleTests {
    typealias Sample = ObservationSample

    @Test func sortedContextAcrossMidnightAndBackdatedEvents() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var sample = Sample.example(now: now)
        let morning = try #require(sample.events.last)
        #expect(!Calendar.current.isDate(morning.time, inSameDayAs: sample.events[4].time))
        #expect(sample.context(at: sample.events[0]).isEmpty)
        #expect(sample.context(at: sample.events[2]) == "Sample A 2h 0m ago")
        #expect(sample.context(at: morning).contains("Sample B"))
        #expect(sample.context(at: morning).contains("Sample A"))
        #expect(Sample.response(morning) == "Next morning · 12m late")
        sample.events.append(.init(time: morning.time.addingTimeInterval(-900), kind: .dose(.a, 2, [])))
        #expect(sample.context(at: morning).contains("Sample A 15m ago"))
        #expect(!sample.context(at: sample.events[2]).contains("Sample B"))
        let report = sample.report(includeNotes: false, now: now)
        #expect(report.contains("Missed") && report.contains("12m late") && report.contains("Short sleep"))
        #expect(!report.contains(morning.note))
        #expect(sample.report(includeNotes: true, now: now).contains(morning.note))
    }

    @Test func checkInDoesNotRequireOrAutomaticallyAnswerADose() throws {
        let now = Date.now
        var sample = Sample()
        let feeling = Sample.Event(time: now, kind: .feeling(.foggy, 0, nil))
        sample.events.append(feeling)
        #expect(sample.context(at: feeling).isEmpty)
        let start = now.addingTimeInterval(-7200)
        let prompts = Sample.prompts(at: start, hours: [1, 2, 3], morning: nil)
        sample.events.append(.init(time: start, kind: .dose(.c, 1, prompts)))
        #expect(sample.outstanding.map { Sample.promptStatus($0.prompt, now: now) } == ["Missed", "Due", "Upcoming"])
        sample.events.append(.init(time: now, kind: .feeling(.restless, 3, prompts[0])))
        #expect(sample.outstanding.count == 2)
        #expect(sample.report(includeNotes: false, now: now).contains("1h 0m late"))
        #expect(Sample.prompts(at: now, hours: [], morning: nil).isEmpty)
    }

    @Test func nextMorningFollowsLocalCalendarAcrossSpringForward() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let dose = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 21)))
        let morning = try #require(calendar.date(bySettingHour: 8, minute: 15, second: 0, of: dose))
        let plan = Sample.prompts(at: dose, hours: [2], morning: morning, calendar: calendar)
        #expect(calendar.component(.day, from: plan[1].time) == 8)
        #expect(calendar.component(.hour, from: plan[1].time) == 8)
        #expect(plan[1].time.timeIntervalSince(dose) == 10 * 3600 + 900)
    }
}
