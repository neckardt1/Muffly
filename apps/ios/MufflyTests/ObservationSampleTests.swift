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
        #expect(sample.context(at: sample.events[2]) == "Sample A · 1 unit 2h 0m ago")
        #expect(sample.context(at: morning).contains("Sample B"))
        #expect(sample.context(at: morning).contains("Sample A"))
        #expect(Sample.response(morning) == "Next morning · 12m late")
        sample.events.append(.init(time: morning.time.addingTimeInterval(-900), kind: .dose(.a, 2, [])))
        #expect(sample.context(at: morning).contains("Sample A · 2 units 15m ago"))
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

    @Test func favoriteSnapshotAndTimeCorrection() throws {
        var sample = Sample.example()
        let first = try #require(sample.favorites.first)
        let second = try #require(sample.favorites.last)
        #expect(first.name == second.name && first.amount != second.amount)
        let logged = Date.now
        let id = sample.log(first, now: logged)
        let taken = logged.addingTimeInterval(-7200)
        sample.favorites[0].name = "Different sample"
        #expect(sample.events.last?.title == first.label)
        sample.correct(id, to: second, time: taken, now: logged)
        sample.correct(id, to: first, time: logged.addingTimeInterval(60), now: logged)
        let event = try #require(sample.events.last)
        #expect(event.title == second.label)
        #expect(event.recordedAt == logged)
        #expect(event.time == taken)
        #expect(sample.report(includeNotes: false, now: logged).contains("recorded "))
    }

    @Test func explicitOptInAndAccountIsolation() throws {
        var session = JournalScope()
        let a = UUID(), b = UUID()
        let favorite = DoseFavorite(name: "Fictional Z", amount: "0.5", unit: "units", form: "Liquid", route: "Oral")
        session.start(for: a, signedIn: nil)
        #expect(session.owner == nil)
        session.start(for: a, signedIn: b)
        #expect(session.owner == nil)
        session.start(for: a, signedIn: a)
        #expect(session.owner == a && session.sample.events.isEmpty && session.sample.favorites.isEmpty)
        session.sample.favorites.append(favorite)
        session.sample.log(favorite)
        session.sample.events.append(.init(time: .now, kind: .entryNote, note: "Demo A"))
        session.reconcile(signedIn: b)
        #expect(session.owner == nil && !session.sample.favorites.contains(favorite))
        #expect(!session.sample.events.contains { $0.note == "Demo A" })
        session.start(for: b, signedIn: b)
        #expect(session.sample.events.isEmpty && session.sample.favorites.isEmpty)
        session.sample.log(favorite)
        session.reconcile(signedIn: nil)
        #expect(session.owner == nil && !session.sample.events.contains { $0.title == favorite.label })
        session.start(for: a, signedIn: a)
        #expect(session.sample.events.isEmpty && session.sample.favorites.isEmpty)
    }

    @Test func favoriteValidationAndVoiceTextStaySeparate() {
        var favorite = DoseFavorite(name: "Demo", amount: "0,5", unit: "units", form: "Liquid", route: "Oral")
        #expect(favorite.validated != nil)
        for invalid in ["", "-1", "0", "12.3.4", "1x"] {
            favorite.amount = invalid
            #expect(favorite.validated == nil)
        }
        let voice = LabVoice()
        voice.words = "Fictional Z, 2 units"
        #expect(voice.reply(for: .inspection) == nil)
        let event = Sample.Event(time: .now, kind: .entryNote, note: voice.words)
        voice.discard()
        #expect(voice.words.isEmpty && voice.localAudio == nil)
        let sample = Sample(events: [event])
        #expect(sample.outstanding.isEmpty)
        #expect(!sample.report(includeNotes: false, now: .now).contains(event.note))
        #expect(sample.report(includeNotes: true, now: .now).contains(event.note))
    }

    @Test func reviewedImportRequiresExactUnitsAndRejectsDuplicates() throws {
        let rows = """
        Sample A | 2 units | Tablet | Oral
        Sample A | 3 units | Tablet | Oral
        Sample B | 1 unit | Gel
        Sample C | 0.5 units | Liquid
        Sample D | 8 Units | Tablet
        """
        let batch = FavoriteBatch(rows, existing: [])
        #expect(batch.error == nil && batch.rows.count == 5)
        #expect(batch.rows.last?.unit == "Units")
        #expect(batch.rows[3].amount == "0.5")
        #expect(batch.rows[2].route.isEmpty)
        #expect(FavoriteBatch(rows, existing: batch.rows).error != nil)
        for invalid in ["Sample | 3 | Gel", "Sample | 1unit | Gel", "Sample | 0 units | Gel", "Sample | 3 units | "] {
            #expect(FavoriteBatch(rows + "\n" + invalid, existing: []).error != nil)
        }
    }

    @Test func protectedJournalReopensForOwnerAndPurgesIndependently() throws {
        let a = UUID(), b = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = DeviceJournal(owner: a, root: root), second = DeviceJournal(owner: b, root: root)
        defer {
            try? first.delete(signedIn: a)
            try? second.delete(signedIn: b)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(try first.read(signedIn: a) == nil)
        #expect(throws: DeviceJournal.Failure.self) { try first.write(.init(), signedIn: nil, create: true) }
        try first.write(.init(), signedIn: a, create: true)
        var sample = ObservationSample()
        let item = DoseFavorite(name: "Fictional XYZ", amount: "2", unit: "units", form: "Tablet", route: "Oral")
        sample.favorites.append(item)
        let now = Date.now
        let id = sample.log(item, now: now)
        let earlier = now.addingTimeInterval(-7200)
        sample.correct(id, to: item, time: earlier, now: now)
        sample.events.append(.init(time: now, kind: .entryNote, note: "Synthetic note"))
        try first.write(sample, signedIn: a)
        #expect(throws: DeviceJournal.Failure.self) { try first.write(.init(), signedIn: a, create: true) }
        #expect(throws: DeviceJournal.Failure.self) { try first.read(signedIn: b) }
        #expect(throws: DeviceJournal.Failure.self) { try first.write(.init(), signedIn: b) }
        #expect(throws: DeviceJournal.Failure.self) { try first.delete(signedIn: nil) }
        let saved = try #require(try DeviceJournal(owner: a, root: root).read(signedIn: a))
        #expect(saved.events.first?.id == id && saved.favorites == [item])
        #expect(saved.events.first?.time == earlier && saved.events.first?.recordedAt == now)
        #expect(saved.events.last?.note == "Synthetic note")
        let sealed = try Data(contentsOf: first.file)
        #expect(sealed.range(of: Data(item.name.utf8)) == nil)
        #expect(sealed.range(of: Data("Synthetic note".utf8)) == nil)
        #expect(try first.file.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try second.write(.init(), signedIn: b, create: true)
        #expect(try second.read(signedIn: b)?.events.isEmpty == true)
        try sealed.write(to: second.file)
        #expect(throws: (any Error).self) { try second.read(signedIn: b) }
        try second.delete(signedIn: b)
        #expect(try first.read(signedIn: a)?.events.count == 2)
        try first.delete(signedIn: a)
        #expect(try first.read(signedIn: a) == nil)
        try sealed.write(to: first.file)
        #expect(throws: (any Error).self) { try first.read(signedIn: a) }
    }

    @Test func latestContextKeepsStrengthAndFormAtObservationTime() {
        var sample = Sample()
        let at = Date.now
        let a = DoseFavorite(name: "Demo A", amount: "1", unit: "unit", form: "Tablet", route: "Oral")
        let b = DoseFavorite(name: "Demo A", amount: "2", unit: "units", form: "Liquid", route: "Oral")
        sample.log(a, now: at.addingTimeInterval(-10800))
        sample.log(a, now: at.addingTimeInterval(-7200))
        sample.log(b, now: at.addingTimeInterval(-3600))
        sample.log(b, now: at.addingTimeInterval(60))
        let recorded = at.addingTimeInterval(120)
        let prompt = Sample.Prompt(title: "Demo", time: at)
        for kind in [Sample.Kind.feeling(.drowsy, 1, nil), .feeling(.drowsy, 1, prompt), .entryNote] {
            let event = Sample.Event(time: at, kind: kind, recordedAt: recorded)
            #expect(event.time == at && event.recordedAt == recorded)
            #expect(sample.context(at: event) == "\(a.label) 2h 0m ago\n\(b.label) 1h 0m ago")
        }
    }

    @Test func retryPublishesOnlyDurableChanges() throws {
        var journal = JournalScope()
        let owner = UUID()
        journal.start(for: owner, signedIn: owner)
        let token = journal.id
        let item = DoseFavorite(name: "Demo", amount: "1", unit: "unit", form: "Tablet", route: "Oral")
        let log: (inout Sample) -> Void = { sample in sample.log(item) }
        let fail: (UUID, Sample) throws -> Void = { _, _ in throw DeviceJournal.Failure.unavailable }
        var saved = Sample()
        let store: (UUID, Sample) -> Void = { _, value in saved = value }
        let rejected = journal.commit(token, log, persist: fail)
        #expect(!rejected && journal.sample.events.isEmpty)
        let retried = journal.commit(token, log, persist: store)
        let event = try #require(saved.events.first)
        #expect(retried && saved.events.count == 1 && journal.sample.events.first?.id == event.id)
        let undo: (inout Sample) -> Void = { $0.events.removeAll { $0.id == event.id } }
        let failedUndo = journal.commit(token, undo, persist: fail)
        #expect(!failedUndo && journal.sample.events.first?.id == event.id)
        let undone = journal.commit(token, undo, persist: store)
        #expect(undone && saved.events.isEmpty && journal.sample.events.isEmpty)
        journal.reset()
        let stale = journal.commit(token, log, persist: store)
        #expect(!stale && saved.events.isEmpty)
    }
}
