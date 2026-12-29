import Foundation
import Testing
@testable import Muffly

struct WakeTests {
    private let eight = Date(timeIntervalSince1970: 8 * 3600)

    @Test func alarmOnlyAndSunrise() {
        var plan = WakePlan(time: eight)
        #expect(plan.steps.isEmpty)
        #expect(plan.problem(at: eight) != nil)
        #expect(plan.problem(at: eight - 1) == nil)
        plan.sunrise = true
        #expect(plan.problem(at: eight - 3600) != nil)
        plan.home = UUID()
        plan.lights = [UUID()]
        #expect(plan.problem(at: eight - 3600) == nil)
        #expect(plan.steps.map(\.date) == [eight - 1200, eight - 600, eight])
        #expect(plan.steps.map(\.brightness) == [10, 50, 100])
        #expect(plan.problem(at: eight - 1200) != nil)
        plan.time += 3600
        plan.medium = 5
        #expect(plan.steps.map(\.date) == [eight + 2400, eight + 3300, eight + 3600])
        plan.dim = 5
        #expect(plan.problem(at: eight) != nil)
    }

    @Test func nextWakeAndMidnight() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        #expect(WakePlan.nextMorning(after: eight, calendar: calendar).time == eight + 86400)
        let midnight = WakePlan(time: Date(timeIntervalSince1970: 300), sunrise: true)
        #expect(midnight.steps.first?.date == Date(timeIntervalSince1970: -900))
    }

    @Test func wakePickerCorrectsPastTimeAcrossSpringForward() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let morning = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 8, minute: 15)))
        let afternoon = morning + 8 * 3600
        var draft = WakePlan(time: morning + 30)
        #expect(!draft.hasFutureMinute(at: morning, calendar: calendar))
        #expect(!draft.hasFutureMinute(at: afternoon, calendar: calendar))
        draft.time = try #require(draft.timeTomorrow(after: afternoon, calendar: calendar))
        #expect(draft.time == morning + 23 * 3600)
        #expect(draft.hasFutureMinute(at: afternoon, calendar: calendar))
    }

    @Test func countdownUsesScheduledMinuteAndElapsedTime() throws {
        let wake = WakePlan(time: eight + 50)
        #expect(wake.minutesUntilWake(at: eight - 1) == 1)
        #expect(wake.minutesUntilWake(at: eight + 1) == 0)
        #expect(wake.minutesUntilWake(at: eight + 60) == -1)
        #expect(wake.minutesUntilWake(at: eight - 25 * 3600) == 1500)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let before = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 1, minute: 55)))
        let after = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 3, minute: 10)))
        #expect(WakePlan(time: after).minutesUntilWake(at: before, calendar: calendar) == 15)
    }

    @Test func cleanupSurvivesRelaunchAndRename() throws {
        var receipt = WakeReceipt(plan: WakePlan(time: eight))
        let id = UUID()
        receipt.scenes = [.init(name: "Muffly fixture", trigger: id)]
        let saved = try JSONDecoder().decode(WakeReceipt.self, from: JSONEncoder().encode(receipt))
        #expect(saved.alarm == receipt.alarm)
        #expect(saved.plan == receipt.plan)
        let scene = try #require(saved.scenes.first)
        #expect(scene.matches(scene.trigger, candidate: id, named: "Renamed"))
        #expect(!scene.matches(scene.trigger, candidate: UUID(), named: scene.name))
        #expect(scene.matches(nil, candidate: UUID(), named: scene.name))
        #expect(!scene.matches(nil, candidate: UUID(), named: "Unrelated"))
    }
}

#if canImport(AlarmKit)
@Suite(.serialized)
@MainActor
struct WakeDeviceTests {
    private enum Failed: Error { case schedule, cancel, list }

    @available(iOS 26.0, *)
    @MainActor private final class Phone {
        var alarms: [WakeSound]
        var scheduled = [UUID]()
        var canceled = [UUID]()
        var failSchedule = false
        var failCancel = false
        var failList = false

        init(_ alarms: [WakeSound]) { self.alarms = alarms }

        var access: WakeSoundAccess {
            WakeSoundAccess(list: {
                if self.failList { throw Failed.list }
                return self.alarms
            }, authorize: { true }, schedule: { id, date in
                if self.failSchedule { throw Failed.schedule }
                self.scheduled.append(id)
                self.alarms.append(WakeSound(id: id, date: date))
            }, cancel: { id in
                if self.failCancel { throw Failed.cancel }
                self.canceled.append(id)
                self.alarms.removeAll { $0.id == id }
            })
        }
    }

    private func fixture() -> (UserDefaults, String) {
        let name = "Muffly.WakeDeviceTests." + UUID().uuidString
        return (UserDefaults(suiteName: name)!, name)
    }

    private func alarm() -> WakeSound { WakeSound(id: UUID(), date: Date.now.addingTimeInterval(7200)) }

    @available(iOS 26.0, *)
    private func clock(_ owner: UUID?, _ phone: Phone, _ defaults: UserDefaults) -> WakeClock {
        WakeClock(owner: owner, defaults: defaults, sound: phone.access, makeHomeManager: { nil })
    }

    private func sunrise(_ owner: UUID, _ alarm: WakeSound, _ defaults: UserDefaults) throws -> (String, Data) {
        var plan = WakePlan(time: alarm.date)
        plan.sunrise = true
        plan.home = UUID()
        plan.lights = [UUID()]
        var receipt = WakeReceipt(alarm: alarm.id, plan: plan)
        receipt.ready = true
        receipt.scenes = [.init(name: "Muffly fixture", trigger: UUID())]
        let key = "muffly.wake." + owner.uuidString
        let data = try JSONEncoder().encode(receipt)
        defaults.set(data, forKey: key)
        return (key, data)
    }

    @available(iOS 26.0, *)
    @Test func alarmDraftSurvivesHomeAndAccountVisitsUntilOwnerChanges() async {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let phone = Phone([])
        let session = WakeSession()
        @MainActor func openAlarm() -> WakeClock {
            let active = session.clock(for: nil) { clock($0, phone, defaults) }
            active.refresh()
            return active
        }

        let initial = openAlarm()
        let morning = WakePlan.nextMorning(after: initial.draft.time).time
        initial.draft.time = morning
        let afterHome = openAlarm()
        #expect(afterHome.draft.time == morning)
        let chosen = morning + 900
        afterHome.draft.time = chosen
        let afterAccount = openAlarm()
        #expect(afterAccount.draft.time == chosen)
        #expect(phone.alarms.isEmpty)
        #expect(phone.scheduled.isEmpty)

        phone.failSchedule = true
        await afterAccount.apply()
        #expect(openAlarm().draft.time == chosen)
        #expect(phone.alarms.isEmpty)

        // Sign in and back out without opening Alarm in between.
        session.discardIfOwnerChanged(to: UUID())
        session.discardIfOwnerChanged(to: nil)
        #expect(openAlarm().draft.time != chosen)
    }

    @available(iOS 26.0, *)
    @Test func recoveredAlarmListKeepsEditedTimeUntilExplicitSelection() {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = alarm(), phone = Phone([original])
        let active = clock(nil, phone, defaults)
        phone.failList = true
        active.refresh()
        let chosen = WakePlan.nextMorning(after: active.draft.time).time
        active.draft.time = chosen
        phone.failList = false
        active.refresh()
        #expect(active.draft.time == chosen)
        #expect(active.selected == nil)
        active.select(original)
        #expect(active.draft.time == original.date)
    }

    @available(iOS 26.0, *)
    @Test func switchedAccountAndSignedOutCanManagePhysicalAlarm() async throws {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = alarm(), phone = Phone([original])
        let (key, data) = try sunrise(UUID(), original, defaults)
        let other = clock(UUID(), phone, defaults)
        other.refresh()
        #expect(other.alarms == [original])
        #expect(other.selected == original.id)
        #expect(other.otherSunrise)
        #expect(other.receipt.scenes.isEmpty)
        other.draft.time = original.date.addingTimeInterval(3600)
        await other.apply()
        #expect(phone.alarms.count == 1)
        #expect(phone.canceled == [original.id])
        #expect(defaults.data(forKey: key) == data)

        let signedOut = clock(nil, phone, defaults)
        signedOut.refresh()
        #expect(signedOut.alarms == phone.alarms)
        #expect(signedOut.otherSunrise)
        let armed = try #require(phone.alarms.first)
        await signedOut.cancel(armed.id)
        #expect(phone.alarms.isEmpty)
        #expect(defaults.data(forKey: key) == data)
    }

    @available(iOS 26.0, *)
    @Test func rescheduleAndCancelWorkWithUnavailableHomeButKeepCleanupReceipt() async throws {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID(), original = alarm(), phone = Phone([original])
        let (key, data) = try sunrise(owner, original, defaults)
        let prior = try JSONDecoder().decode(WakeReceipt.self, from: data)
        let active = clock(owner, phone, defaults)
        active.refresh()
        #expect(active.sunriseArmed)
        active.draft.sunrise = false
        active.draft.home = UUID()
        active.draft.time = original.date.addingTimeInterval(3600)
        await active.apply()
        #expect(phone.alarms.count == 1)
        #expect(phone.canceled == [original.id])
        #expect(active.receipt.alarm == original.id)
        #expect(active.receipt.plan?.home == prior.plan?.home)
        #expect(active.receipt.scenes.map(\.trigger) == prior.scenes.map(\.trigger))
        #expect(!active.sunriseArmed)
        #expect(active.message?.contains("Alarm set") == true)
        let armed = try #require(phone.alarms.first)
        let signedOut = clock(nil, phone, defaults)
        signedOut.refresh()
        #expect(signedOut.alarms == [armed])
        await signedOut.cancel(armed.id)
        #expect(phone.alarms.isEmpty)
        #expect(defaults.data(forKey: key) != nil)
        let restored = clock(owner, phone, defaults)
        restored.refresh()
        #expect(restored.receipt.plan?.home == prior.plan?.home)
        #expect(restored.receipt.scenes.map(\.trigger) == prior.scenes.map(\.trigger))
        await restored.clearSunrise()
        #expect(restored.receipt.scenes.count == 1)
    }

    @available(iOS 26.0, *)
    @Test func cancelOwnAlarmBeforeFailedSunriseCleanup() async throws {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let owner = UUID(), original = alarm(), phone = Phone([original])
        _ = try sunrise(owner, original, defaults)
        let active = clock(owner, phone, defaults)
        active.refresh()
        await active.cancel(original.id)
        #expect(phone.alarms.isEmpty)
        #expect(active.receipt.scenes.count == 1)
        #expect(active.message?.contains("Alarm canceled") == true)
    }

    @available(iOS 26.0, *)
    @Test func failedReplacementNeverCancelsOldAlarm() async {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = alarm(), phone = Phone([original])
        let active = clock(nil, phone, defaults)
        active.refresh()
        phone.failSchedule = true
        active.draft.time = original.date.addingTimeInterval(3600)
        await active.apply()
        #expect(phone.alarms == [original])
        #expect(phone.canceled.isEmpty)
        #expect(active.message?.contains("Alarm not changed") == true)
    }

    @available(iOS 26.0, *)
    @Test func oldCancellationFailureAndMultipleAlarmsRemainVisible() async {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = alarm(), phone = Phone([original])
        let active = clock(nil, phone, defaults)
        active.refresh()
        phone.failCancel = true
        active.draft.time = original.date.addingTimeInterval(3600)
        await active.apply()
        #expect(active.alarms?.count == 2)
        #expect(active.message?.contains("previous alarm may still be armed") == true)
        let restored = clock(nil, phone, defaults)
        restored.refresh()
        #expect(restored.selected == nil)
        await restored.apply()
        #expect(phone.alarms.count == 2)
        #expect(phone.scheduled.count == 1)
        phone.failCancel = false
        restored.select(original)
        restored.draft.time = original.date.addingTimeInterval(7200)
        await restored.apply()
        #expect(phone.alarms.count == 2)
        #expect(phone.canceled == [original.id])
    }

    @available(iOS 26.0, *)
    @Test func unknownStatusIsNotAnEmptyList() async {
        let (defaults, name) = fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = alarm(), phone = Phone([original])
        phone.failList = true
        let active = clock(nil, phone, defaults)
        active.refresh()
        #expect(active.alarms == nil)
        await active.apply()
        #expect(phone.alarms == [original])
        #expect(phone.scheduled.isEmpty)
    }
}
#endif
