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
