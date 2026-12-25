import Foundation
import Testing
@testable import Muffly

struct ImportActivityTests {
    @Test func aQuietBrowserIsNormalButAnUnresponsiveStepIsVisible() {
        var activity = ImportActivity()
        activity.begin("USB")
        activity.receive(.authorizing)
        #expect(activity.delay(at: activity.lastProgress.addingTimeInterval(19)) == nil)
        #expect(activity.delay(at: activity.lastProgress.addingTimeInterval(20)) == 20)
        activity.receive(.browsing)
        #expect(activity.delay(at: activity.lastProgress.addingTimeInterval(600)) == nil)
        activity.receive(.opening("Sony"))
        #expect(activity.delay(at: activity.lastProgress.addingTimeInterval(25)) == 25)
        activity.finish("Disconnected", issue: true)
        #expect(activity.delay(at: activity.lastProgress.addingTimeInterval(30)) == nil)
    }

    @Test func scanProgressDoesNotDrownOutErrors() {
        var activity = ImportActivity()
        activity.begin("Files")
        for count in 1...200 {
            activity.receive(.scanning(files: count, filename: "DSC\(count).ARW"))
        }
        #expect(activity.events.count == 2)
        #expect(activity.report.contains("DSC200.ARW"))
        activity.record("Access denied", issue: true)
        activity.receive(.scanning(files: 201, filename: nil))
        #expect(activity.report.contains("Access denied"))
        for index in 0..<200 { activity.record("Test \(index)") }
        #expect(activity.events.count == 100)
        #expect(activity.events.first?.message == "Test 100")
    }

    @Test func onlyCompletedWritesAreReportedAsSaved() {
        var activity = ImportActivity()
        let saving = ImportProgress(stage: .saving, filename: "DSC5.ARW")
        let recorded = ImportProgress(stage: .recording, filename: "DSC5.ARW", picked: 1)
        activity.update(from: ImportProgress(), to: saving, preview: false)
        #expect(!activity.report.contains("Saved to Photos"))
        activity.update(from: saving, to: recorded, preview: false)
        #expect(activity.report.contains("Saved to Photos · DSC5.ARW"))
        var sample = ImportActivity()
        sample.update(from: saving, to: recorded, preview: true)
        #expect(!sample.report.contains("Saved to Photos"))
    }
}
