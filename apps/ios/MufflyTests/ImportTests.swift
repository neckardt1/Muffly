import Foundation
import Testing
@testable import Muffly

@MainActor
struct ImportTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let service = Server()
    private let library = Library()

    private func history() throws -> ImportHistory {
        try ImportHistory(root: root, owner: service.userID)
    }

    private func importer(retry: Duration? = nil) throws -> CameraImport {
        try CameraImport(service: service, destination: library, history: history(),
                         pollInterval: .zero, retryDelay: retry)
    }

    private func clean() { try? FileManager.default.removeItem(at: root) }

    @Test func pairsOnlyRAWsAndBoundsTimeAndFrameCount() {
        let raw = file("DSC1.ARW", 10)
        let jpeg = file("dsc1.jpg", 10)
        let other = file("DSC1.ARW", 7, folder: "101MSDCF")
        let files = [raw, jpeg, other, file("DSC2.DNG", 6), file("video.mov", 4),
                     file("DSC3.ARW", nil), file("DSC4.DNG", nil), file("lone.jpg", 12)]
        let shots = Shot.unprocessed(files, excluding: [])
        #expect(shots.first?.ids == [raw.id, jpeg.id])
        #expect(Shot.bursts(shots).map(\.count) == [2, 1, 1, 1])
        #expect(Shot.unprocessed(files, excluding: [jpeg.id]).first?.original.id == other.id)
        let many = (0..<43).map { file("\($0).ARW", 10) }
        #expect(Shot.bursts(Shot.unprocessed(many, excluding: [])).map(\.count) == [20, 20, 3])
    }

    @Test func previewsBeforeFinalistAndHistoryBeforeConfirmation() async throws {
        defer { clean() }
        let card = Card()
        let db = try history()
        service.onReceipt = { () async throws in
            #expect(self.library.dates == [card.files[2].capturedAt])
            #expect(try await db.processed() == Set(card.files.map(\.id)))
        }
        var events = [ImportProgress]()
        let result = try await importer().run(source: card) { events.append($0) }
        #expect(service.formats == ["arw", "dng"])
        #expect(service.events == ["begin", "preview0", "preview1", "status", "status", "raw",
                                   "status", "status", "status", "download", "saved"])
        #expect(card.downloads == ["winner.DNG"])
        #expect(service.rawPaths.first?.hasSuffix("/raw/1.dng") == true)
        #expect(result.reviewed == 2 && result.picked == 1 && result.pending == 0)
        #expect(result.previews.count == 1)
        #expect(events.contains { $0.stage == .developing && $0.detail == "Reviewing proof" })
        #expect(events.first { $0.stage == .saving }?.picked == 0)
        #expect(try await db.pending().isEmpty)
        let rescan = try await importer().run(source: card) { _ in }
        #expect(rescan.total == 0 && rescan.knownShots == 2)
        #expect(library.dates.count == 1 && card.disconnects == 2)
    }

    @Test func offlineQueueRestoresPreviewsAndRequiresOriginalCardOnlyForThePick() async throws {
        defer { clean() }
        service.offline = true
        let card = Card()
        await #expect(throws: URLError.self) { try await importer().run(source: card) { _ in } }
        let queued = try await history().pending()
        #expect(queued.count == 1)
        #expect(queued.first?.shots.map(\.original.name) == ["first.ARW", "winner.DNG"])
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.pending().isEmpty)
        let wrong = CameraImport(service: service, destination: library, history: other)
        await #expect(throws: PhotoServiceError.self) { try await wrong.run(source: card) { _ in } }
        service.offline = false
        await #expect(throws: ImportFailure.self) { try await importer().run(source: nil) { _ in } }
        #expect(service.jobs == [queued[0].id, queued[0].id])
        #expect(service.previews == [0, 1])
        #expect(card.downloads.isEmpty)
        service.steps = [.needRaw, .ready]
        card.files.reverse()
        _ = try await importer().run(source: card) { _ in }
        #expect(card.downloads == ["winner.DNG"])
        #expect(service.previews == [0, 1])
        #expect(library.dates == [Date(timeIntervalSince1970: 9)])
    }

    @Test func lostResponsesRecheckStatusAndNeverReplayAcceptedUploads() async throws {
        defer { clean() }
        service.dropPreview = true
        service.dropRaw = true
        service.steps = [.previews, .needRaw, .received, .ready]
        var stalled = 0
        let result = try await importer(retry: .milliseconds(1)).run(source: Card()) {
            if $0.stage == .offline { stalled += 1 }
        }
        #expect(stalled == 2)
        #expect(service.events == ["begin", "preview0", "status", "preview1", "status", "raw",
                                   "status", "status", "download", "saved"])
        #expect(result.picked == 1)
    }

    @Test func failedPhotoKitWriteNeverAcknowledgesAndReadyResultResumesWithoutCard() async throws {
        defer { clean() }
        library.fail = true
        await #expect(throws: SaveError.self) { try await importer().run(source: Card()) { _ in } }
        #expect(try await history().processed().isEmpty)
        #expect(!service.events.contains("saved"))
        library.fail = false
        service.steps = [.ready]
        let result = try await importer().run(source: nil) { _ in }
        #expect(result.picked == 1 && library.dates.count == 1)
        #expect(service.events.suffix(3) == ["status", "download", "saved"])
    }

    @Test func lostReceiptDoesNotWriteAnotherPhotoOnRelaunch() async throws {
        defer { clean() }
        service.dropReceipt = true
        await #expect(throws: URLError.self) { try await importer().run(source: Card()) { _ in } }
        #expect(try await history().pending().first?.saved == true)
        service.steps = [.saved]
        let result = try await importer().run(source: nil) { _ in }
        #expect(service.events.last == "status")
        #expect(result.picked == 1 && library.dates.count == 1)
        #expect(try await history().pending().isEmpty)
    }

    @Test func stoppingDuringPhotoKitWriteCheckpointsBeforeRetry() async throws {
        defer { clean() }
        library.cancelAfterSave = true
        let task = Task { try await importer().run(source: Card()) { _ in } }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await history().processed().count == 4)
        #expect(!service.events.contains("saved"))
        service.steps = [.ready]
        _ = try await importer().run(source: nil) { _ in }
        #expect(library.dates.count == 1)
        #expect(service.events.suffix(2) == ["status", "saved"])
    }

    @Test func retryAndRejectionRememberWholeBurstWithoutRAW() async throws {
        defer { clean() }
        service.steps = [.failed, .failed]
        do {
            _ = try await importer().run(source: Card()) { _ in }
            Issue.record("A failed worker must pause")
        } catch ImportFailure.worker(let detail) {
            #expect(detail == "Server failed")
        }
        #expect(try await history().processed().isEmpty)
        let result = try await importer().run(source: nil, recovery: .retry) { _ in }
        #expect(service.events.suffix(2) == ["status", "retry"])
        #expect(result.reviewed == 2 && result.picked == 0)
        #expect(try await history().processed().count == 4)
        #expect(service.rawPaths.isEmpty)
    }

    @Test func cancellationAppliesToOneBurstOnlyAcrossReconnect() async throws {
        defer { clean() }
        let db = try history()
        let shots = Shot.unprocessed(Card().files, excluding: [])
        let first = PhotoJob(shots: [shots[0]], started: true)
        let next = PhotoJob(shots: shots, started: true)
        try await db.enqueue([first, next])
        service.steps = [.failed, .needRaw, .needRaw, .ready]
        await #expect(throws: ImportFailure.self) {
            try await importer().run(source: nil, recovery: .cancel) { _ in }
        }
        #expect(try await db.pending().map(\.id) == [next.id])
        #expect(try await db.processed().isEmpty)
        _ = try await importer().run(source: Card()) { _ in }
        #expect(service.events.filter { $0 == "cancelled" }.count == 1)
        #expect(library.dates.count == 1)
    }

    @Test func refusesUnrelatedStoragePathsAndBrokenResults() async throws {
        defer { clean() }
        service.steps = [.wrongPath, .ready]
        let card = Card()
        await #expect(throws: PhotoServiceError.self) { try await importer().run(source: card) { _ in } }
        #expect(card.downloads.isEmpty)
        service.brokenJPEG = true
        await #expect(throws: (any Error).self) { try await importer().run(source: nil) { _ in } }
        #expect(library.dates.isEmpty && !service.events.contains("saved"))
        #expect(try await history().processed().isEmpty)
    }
}

private func file(_ name: String, _ time: TimeInterval?, folder: String = "100MSDCF") -> CameraFile {
    CameraFile(id: "\(folder)/\(name)", name: name, folder: folder, byteCount: 123,
               capturedAt: time.map(Date.init(timeIntervalSince1970:)))
}

@MainActor
private final class Card: CameraSource {
    var files = [file("first.ARW", 10), file("first.JPG", 10), file("winner.DNG", 9), file("winner.JPG", 9)]
    var downloads = [String]()
    var disconnects = 0

    func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
        CameraCatalog(name: "Test card", files: files)
    }

    func disconnect() { disconnects += 1 }

    func preview(_ file: CameraFile, to directory: URL) async throws -> URL? {
        #expect(file.fileExtension == "jpg")
        return Bundle.main.url(forResource: "Sailboat", withExtension: "jpg")
    }

    func download(_ file: CameraFile, to directory: URL) async throws -> URL {
        downloads.append(file.name)
        let url = directory.appendingPathComponent(file.name)
        try Data(repeating: 42, count: 123).write(to: url)
        return url
    }
}

private enum SaveError: Error { case denied }

@MainActor
private final class Library: PhotoDestination {
    var dates = [Date?]()
    var fail = false
    var cancelAfterSave = false

    func prepare() async throws {}
    func save(_ jpeg: URL, capturedAt: Date?) async throws {
        if fail { throw SaveError.denied }
        dates.append(capturedAt)
        if cancelAfterSave { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

@MainActor
private final class Server: PhotoService {
    enum Step { case previews, selecting, needRaw, received, developing, ready, failed, saved, wrongPath }
    let userID = UUID()
    var steps: [Step] = [.selecting, .needRaw, .received, .developing, .ready]
    var jobs = [UUID]()
    var events = [String]()
    var formats = [String]()
    var previews = [Int]()
    var rawPaths = [String]()
    var offline = false
    var dropPreview = false
    var dropRaw = false
    var dropReceipt = false
    var brokenJPEG = false
    var onReceipt: (() async throws -> Void)?

    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus {
        jobs.append(job)
        events.append("begin")
        if offline { throw URLError(.notConnectedToInternet) }
        self.formats = formats
        return PhotoStatus(stage: .previews, missing: Array(formats.indices))
    }

    func status(job: UUID) async throws -> PhotoStatus {
        events.append("status")
        let prefix = "\(userID)/\(job)/".lowercased()
        guard !steps.isEmpty else { throw PhotoServiceError.invalidResponse }
        switch steps.removeFirst() {
        case .previews: return PhotoStatus(stage: .previews, missing: [1])
        case .selecting: return PhotoStatus(stage: .selecting)
        case .needRaw: return PhotoStatus(stage: .needRaw, pick: 1, raw: prefix + "raw/1.dng")
        case .wrongPath: return PhotoStatus(stage: .needRaw, pick: 1, raw: prefix + "raw/0.arw")
        case .received: return PhotoStatus(stage: .needRaw, pick: 1)
        case .developing: return PhotoStatus(stage: .developing, pick: 1, detail: "Reviewing proof")
        case .ready: return PhotoStatus(stage: .ready, pick: 1, result: prefix + "result.jpg")
        case .failed: return PhotoStatus(stage: .failed, detail: "Server failed")
        case .saved: return PhotoStatus(stage: .saved, pick: 1)
        }
    }

    func uploadPreview(_ data: Data, job: UUID, index: Int) async throws {
        events.append("preview\(index)")
        previews.append(index)
        #expect(data.starts(with: [0xff, 0xd8]) && data.count <= 2_097_152)
        if index == 0, dropPreview { throw URLError(.networkConnectionLost) }
    }

    func uploadRAW(_ url: URL, path: String) async throws {
        events.append("raw")
        rawPaths.append(path)
        #expect(url.lastPathComponent == "winner.DNG")
        if dropRaw { throw URLError(.timedOut) }
    }

    func download(path: String, to: URL) async throws {
        events.append("download")
        if brokenJPEG { try Data("bad".utf8).write(to: to); return }
        let sample = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
        try FileManager.default.copyItem(at: sample, to: to)
    }

    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus {
        events.append(action.rawValue)
        switch action {
        case .saved:
            try await onReceipt?()
            if dropReceipt { throw URLError(.networkConnectionLost) }
            return PhotoStatus(stage: .saved)
        case .retry: return PhotoStatus(stage: .rejected)
        case .cancelled: return PhotoStatus(stage: .cancelled)
        }
    }
}
