import Foundation
import Testing
@testable import Muffly

struct DailyHomeTests {
    @Test func distinguishQuietFromUnpreparedAndPrepared() throws {
        let prepared = """
        {"day":"2026-12-25","state":"prepared","updated_at":"2026-12-25T14:00:00Z",
         "actions":[{"id":"pick","kind":"practice","target":"11111111-1111-4111-8111-111111111111",
                      "title":"Before improv","context":"Names and curiosity","status":"ready","answered":1,"total":5}],
         "practice":{"status":"resume","round_id":"11111111-1111-4111-8111-111111111111","answered":1,"total":5},
         "urgent_tasks":[],"fallback_tasks":[]}
        """
        let selected = try JSONDecoder().decode(DailyHomeData.self, from: Data(prepared.utf8))
        #expect(selected.state == "prepared")
        #expect(selected.actions[0].title == "Before improv")
        #expect(selected.practice.total == 5)
        let quiet = """
        {"day":"2026-12-26","state":"quiet","updated_at":"2026-12-25T20:00:00Z","actions":[],
         "practice":{"status":"resume","round_id":"11111111-1111-4111-8111-111111111111","answered":1,"total":5},
         "urgent_tasks":[],"fallback_tasks":[]}
        """
        let skipped = try JSONDecoder().decode(DailyHomeData.self, from: Data(quiet.utf8))
        #expect(skipped.state == "quiet")
        #expect(skipped.actions.isEmpty)
        #expect(skipped.practice.total == selected.practice.total)
        let unprepared = quiet.replacingOccurrences(of: "\"quiet\"", with: "\"unprepared\"")
        let missing = try JSONDecoder().decode(DailyHomeData.self, from: Data(unprepared.utf8))
        #expect(missing.state == "unprepared")
        #expect(missing.practice.status == "resume")
    }

    @Test func usesPacificDayWhenTraveling() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-26T07:59:59Z"))
        #expect(DailyHomeData.pacificDay(at: date) == "2026-12-25")
        #expect(DailyHomeData.pacificDay(at: date.addingTimeInterval(1)) == "2026-12-26")
    }
}
