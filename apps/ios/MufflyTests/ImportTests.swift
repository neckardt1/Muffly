import Foundation
import Testing
@testable import Muffly

@MainActor
struct ImportTests {
    private func file(_ name: String, _ time: TimeInterval?, folder: String = "100MSDCF") -> CameraFile {
        CameraFile(id: "\(folder)/\(name)", name: name, folder: folder, byteCount: 123,
                   capturedAt: time.map(Date.init(timeIntervalSince1970:)))
    }

    @Test func pairsWithinFoldersAndBoundsBurstsFromTheirFirstShot() {
        let raw = file("DSC1.ARW", 10)
        let jpeg = file("dsc1.jpg", 10)
        let other = file("DSC1.JPG", 7, folder: "101MSDCF")
        let files = [raw, jpeg, other, file("DSC2.JPG", 6), file("video.mov", 4),
                     file("DSC3.JPG", nil), file("DSC4.JPG", nil)]
        let shots = Shot.unprocessed(files, excluding: [])
        #expect(shots.first?.ids == [raw.id, jpeg.id])
        #expect(Shot.bursts(shots).map(\.count) == [2, 1, 1, 1])
        #expect(Shot.unprocessed(files, excluding: [jpeg.id]).first?.original.id == other.id)
    }

    @Test func scoresPreviewsDownloadsOnlyWinnersAndRemembersTheWholeBurst() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let raw = file("best.ARW", 9)
        let camera = Camera([file("weak.jpg", 10), raw, file("best.jpg", 9),
                             file("utility.jpg", 8), file("single.jpg", 2)])
        let processor = Processor(scores: ["weak.jpg": 0.2, "best.jpg": 0.8, "utility.jpg": 0.9, "single.jpg": 0.3])
        let library = Library()
        do {
            let importer = CameraImport(processor: processor, destination: library, history: try ImportHistory(url: url))
            let result = try await importer.run(source: camera) { _ in }
            #expect(result.reviewed == 4)
            #expect(result.picked == 2)
            #expect(result.rawCount == 1)
            #expect(camera.previews == ["weak.jpg", "best.jpg", "utility.jpg", "single.jpg"])
            #expect(camera.downloads == ["best.ARW", "single.jpg"])
            #expect(library.saved == ["best.ARW", "single.jpg"])
            #expect(library.dates.first == raw.capturedAt)
            let reconnect = try await importer.run(source: camera) { _ in }
            #expect(reconnect.total == 0)
        }

        let reopened = try ImportHistory(url: url)
        let seen = try await reopened.processed()
        #expect(seen == Set(camera.files.map(\.id)))
        let restart = CameraImport(processor: processor, destination: library, history: reopened)
        let result = try await restart.run(source: camera) { _ in }
        #expect(result.total == 0)
        #expect(camera.previews.count == 4)
        #expect(library.saved.count == 2)
        #expect(camera.disconnects == 3)
    }

    @Test func progressTracksPairedShotsAndTheFileInUse() async throws {
        let known = file("old.ARW", 2)
        let camera = Camera([known, file("old.jpg", 2), file("new.ARW", 8), file("new.jpg", 8), file("clip.mov", 3)])
        let history = try ImportHistory()
        try await history.record([known.id])
        let importer = CameraImport(processor: Processor(), destination: Library(), history: history)
        var events = [ImportProgress]()
        let result = try await importer.run(source: camera) { state in
            if events.last?.stage != state.stage { events.append(state) }
        }
        #expect(result.supportedFiles == 4)
        #expect(result.knownShots == 1)
        #expect(result.total == 1)
        #expect(events.map(\.stage) == [.preparing, .authorizingPhotos, .reading, .scoring,
                                       .transferring, .developing, .saving, .recording, .finished])
        #expect(events.compactMap(\.filename) == ["new.jpg", "new.jpg", "new.ARW", "new.ARW", "new.ARW", "new.ARW"])
        #expect(events.filter { $0.fileBytes > 0 }.map(\.stage) == [.transferring])
        #expect(events.first { $0.stage == .transferring }?.fileBytes == 123)
        #expect(events.first { $0.stage == .saving }?.picked == 0)
        #expect(events.first { $0.stage == .recording }?.picked == 1)
        #expect(result.filename == nil)
        #expect(result.issues.isEmpty)
    }

    @Test func fallbackTransfersAreVisibleWithoutDoubleCountingTheShot() async throws {
        let camera = Camera([file("test.jpg", 1), file("test.ARW", 1)])
        let importer = CameraImport(processor: Processor(unreadable: "test.jpg"),
                                    destination: nil, history: try ImportHistory())
        var transfers = [String]()
        let result = try await importer.run(source: camera) { state in
            if state.stage == .transferring, let file = state.filename { transfers.append(file) }
        }
        #expect(transfers == ["test.jpg", "test.ARW"])
        #expect(result.reviewed == 1)
        #expect(result.picked == 1)
        #expect(result.failed == 0)
    }

    @Test func cancellationDuringSaveCommitsOnlyTheSavedBurst() async throws {
        let camera = Camera([file("a.jpg", 10), file("b.jpg", 1)])
        let library = Library()
        library.cancelAfterSave = true
        let importer = CameraImport(processor: Processor(), destination: library, history: try ImportHistory())
        var latest: ImportProgress?
        let run = Task { try await importer.run(source: camera) { latest = $0 } }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(latest?.stage == .recording)
        #expect(latest?.picked == 1)
        #expect(camera.disconnects == 1)
        library.cancelAfterSave = false
        let retry = try await importer.run(source: camera) { _ in }
        #expect(retry.total == 1)
        #expect(library.saved == ["a.jpg", "b.jpg"])
    }

    @Test func failedSaveLeavesTheEntireBurstPending() async throws {
        let camera = Camera([file("a.jpg", 4), file("b.jpg", 3)])
        let library = Library()
        library.failSave = true
        let importer = CameraImport(processor: Processor(), destination: library, history: try ImportHistory())
        await #expect(throws: Failure.self) { try await importer.run(source: camera) { _ in } }
        #expect(camera.disconnects == 1)
        library.failSave = false
        let retry = try await importer.run(source: camera) { _ in }
        #expect(retry.total == 2)
        #expect(library.saved == ["a.jpg"])
    }

    @Test func rejectsBadScoresButRetriesUnreadableFiles() async throws {
        let camera = Camera([file("bad.jpg", 8), file("nan.jpg", 7), file("low.jpg", 6)])
        let history = try ImportHistory()
        let library = Library()
        let processor = Processor(scores: ["nan.jpg": .nan, "low.jpg": -0.9], unreadable: "bad.jpg")
        let importer = CameraImport(processor: processor, destination: library, history: history)
        let result = try await importer.run(source: camera) { _ in }
        #expect(result.failed == 1)
        #expect(result.firstError?.contains("bad.jpg") == true)
        #expect(result.firstError?.contains("Scoring") == true)
        #expect(result.picked == 0)
        #expect(camera.downloads == ["bad.jpg"])
        let retry = CameraImport(processor: Processor(), destination: library, history: history)
        _ = try await retry.run(source: camera) { _ in }
        #expect(library.saved == ["bad.jpg"])
    }

    @Test func editFailuresIdentifyThePhotoAndLimitTheIssueList() async throws {
        let camera = Camera((1...12).map { file("shot\($0).ARW", nil) })
        let history = try ImportHistory()
        let importer = CameraImport(processor: Processor(failDevelop: true), destination: Library(), history: history)
        let result = try await importer.run(source: camera) { _ in }
        #expect(result.failed == 12)
        #expect(result.issues.count == 10)
        #expect(result.issues.allSatisfy { $0.contains("Editing") && $0.contains(".ARW") })
        #expect(result.firstError?.contains(Failure.unreadable.localizedDescription) == true)
        #expect(try await history.processed().isEmpty)
    }
}

private enum Failure: Error { case unreadable, save }

@MainActor
private final class Camera: CameraSource {
    let files: [CameraFile]
    var previews: [String] = []
    var downloads: [String] = []
    var disconnects = 0

    init(_ files: [CameraFile]) { self.files = files }

    func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
        CameraCatalog(name: "Test camera", files: files)
    }
    func disconnect() { disconnects += 1 }

    func preview(_ file: CameraFile, to directory: URL) async throws -> URL? {
        previews.append(file.name)
        return directory.appendingPathComponent(file.name)
    }

    func download(_ file: CameraFile, to directory: URL) async throws -> URL {
        downloads.append(file.name)
        return directory.appendingPathComponent(file.name)
    }
}

private struct Processor: ImageProcessing {
    var scores: [String: Double] = [:]
    var unreadable: String?
    var failDevelop = false

    func analyze(_ url: URL) async throws -> PhotoAnalysis {
        let name = url.lastPathComponent
        if name == unreadable { throw Failure.unreadable }
        return PhotoAnalysis(score: scores[name] ?? 0.5, isUtility: name == "utility.jpg",
                             thumbnail: Data(), usedFallback: false)
    }

    func develop(_ url: URL, to destination: URL) async throws {
        if failDevelop { throw Failure.unreadable }
        // Pass the identity of the developed file through to the fake library.
        try Data(url.lastPathComponent.utf8).write(to: destination)
    }
}

@MainActor
private final class Library: PhotoDestination {
    var saved: [String] = []
    var dates: [Date?] = []
    var cancelAfterSave = false
    var failSave = false

    func prepare() async throws {}
    func save(_ jpeg: URL, capturedAt: Date?) async throws {
        if failSave { throw Failure.save }
        saved.append(try String(contentsOf: jpeg, encoding: .utf8))
        dates.append(capturedAt)
        if cancelAfterSave { withUnsafeCurrentTask { $0?.cancel() } }
    }
}
