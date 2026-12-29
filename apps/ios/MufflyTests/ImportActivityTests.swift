import Foundation
import Testing
#if canImport(UIKit)
import UIKit
#endif
@testable import Muffly

struct ImportActivityTests {
    #if canImport(UIKit)
    @MainActor
    @Test func inspectorFitsTheFullEditAndPansInsteadOfPagingOrClosingWhileZoomed() throws {
        let url = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        let image = try #require(UIImage(contentsOfFile: url.path))
        let canvas = ZoomPhoto.Canvas(frame: CGRect(x: 0, y: 0, width: 390, height: 680))
        canvas.configure(image)
        canvas.setNeedsLayout()
        canvas.layoutIfNeeded()
        #expect(canvas.photo.image?.size == CGSize(width: 1800, height: 1200))
        #expect(abs(canvas.minimumZoomScale - 390 / image.size.width) < 0.001)
        #expect(canvas.maximumZoomScale >= 1)
        let swipes = try #require(canvas.gestureRecognizers?.compactMap { $0 as? UISwipeGestureRecognizer })
        let page = try #require(swipes.first { $0.direction == .left })
        let close = try #require(swipes.first { $0.direction == .down })
        #expect(canvas.gestureRecognizerShouldBegin(page))
        #expect(canvas.gestureRecognizerShouldBegin(close))
        canvas.setZoomScale(canvas.minimumZoomScale * 2, animated: false)
        #expect(!canvas.gestureRecognizerShouldBegin(page))
        #expect(!canvas.gestureRecognizerShouldBegin(close))
        canvas.frame = CGRect(x: 0, y: 0, width: 740, height: 270)
        canvas.setNeedsLayout()
        canvas.layoutIfNeeded()
        #expect(abs(canvas.zoomScale - 270 / image.size.height) < 0.001)
        #expect(canvas.gestureRecognizerShouldBegin(page))
        #expect(canvas.gestureRecognizerShouldBegin(close))
    }
    #endif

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

    @MainActor
    @Test func sampleReviewKeepsOneAndDismissesTheOtherWithoutARealAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = ImportModel(service: SimulatedPhotoService(), root: root)
        defer {
            model.start(.camera)
            model.stop()
            try? FileManager.default.removeItem(at: root)
        }
        func finish() async throws {
            for _ in 0..<200 where model.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            try #require(!model.isRunning && model.progress.stage == .finished)
            #expect(model.error == nil && model.reviewError == nil)
        }
        model.start(.sample)
        try await finish()
        #expect(model.previewOnly)
        #expect(model.progress.previews.first?.selection?.rank == 1)
        #expect(model.suggestions.map(\.frame.rank) == [2, 3])
        let first = try #require(model.suggestions.first)
        let next = try #require(PhotoSuggestion.neighbor(first.id, 1, in: model.suggestions))
        #expect(PhotoSuggestion.neighbor(first.id, -1, in: model.suggestions) == nil)
        #expect(PhotoSuggestion.neighbor(next.id, -1, in: model.suggestions)?.id == first.id)
        #expect(first.inspectorURL == first.edit && next.inspectorURL == next.edit)
        await model.decide(first, keep: false)
        #expect(model.suggestions.count == 1 && !model.isRunning)
        let last = try #require(model.suggestions.last)
        await model.decide(last, keep: true)
        try await finish()
        #expect(model.suggestions.isEmpty)
        #expect(model.progress.picked == 2)
        let edit = try #require(last.edit)
        #expect(!FileManager.default.fileExists(atPath: edit.path))
        #expect(!FileManager.default.fileExists(atPath: first.preview.path))
        #expect(!FileManager.default.fileExists(atPath: last.preview.path))
    }
}
