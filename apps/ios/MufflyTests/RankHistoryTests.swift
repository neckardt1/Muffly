import Foundation
import SQLite3
import Testing
@testable import Muffly

struct RankHistoryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let owner = UUID()

    private func burst(_ start: Int) -> PhotoJob {
        PhotoJob(shots: (0..<4).map { index in
            let name = "\(start - index).ARW"
            return Shot(original: CameraFile(id: name, name: name, folder: "test", byteCount: 1,
                                             capturedAt: Date(timeIntervalSince1970: Double(start - index))),
                        companion: nil)
        }, started: true)
    }

    private func cache(_ job: PhotoJob, in history: ImportHistory, picks: [Int]) throws -> URL {
        let folder = history.directory.appendingPathComponent(job.id.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for pick in picks {
            try Data([UInt8(pick)]).write(to: folder.appendingPathComponent("\(pick).jpg"))
        }
        return folder
    }

    @Test func additiveIndexPreservesThePreviousQueueAndNeverInventsOldHashes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(owner.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = "folder|DCIM/DSC01234.ARW|1|100"
        let job = burst(100)
        let raw = folder.appendingPathComponent(job.id.uuidString.lowercased() + "-0.arw")
        try Data([42]).write(to: raw)
        var handle: OpaquePointer?
        let database = folder.appendingPathComponent("imports.sqlite")
        try #require(sqlite3_open(database.path, &handle) == SQLITE_OK)
        let manifest = try JSONEncoder().encode(job).map { String(format: "%02x", $0) }.joined()
        let schema = """
            CREATE TABLE seen(id TEXT PRIMARY KEY);
            INSERT INTO seen VALUES ('\(old)');
            CREATE TABLE pending(id TEXT PRIMARY KEY, manifest BLOB NOT NULL);
            INSERT INTO pending VALUES ('\(job.id.uuidString.lowercased())', X'\(manifest)');
            """
        let status = sqlite3_exec(handle, schema, nil, nil, nil)
        sqlite3_close(handle)
        try #require(status == SQLITE_OK)
        for _ in 0..<2 {
            let db = try ImportHistory(root: root, owner: owner)
            #expect(try await db.pending().map(\.id) == [job.id])
            #expect(try await db.processed() == [old])
            #expect(try await db.rawIndex(known: [old]).digests.isEmpty)
            #expect(try await db.archive().raws.first?.id == old)
            let staged = try #require(await db.staged(job, 0))
            #expect(try Data(contentsOf: staged) == Data([42]))
        }
    }

    @Test func oldManifestsResumeAndAutoChoicesStayAheadOfFreshBursts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = #"{"id":"044e73bc-db13-4980-9228-a3765132c470","shots":[],"started":true,"saved":true}"#
        let saved = try JSONDecoder().decode(PhotoJob.self, from: Data(legacy.utf8))
        #expect(saved.selection == nil && saved.saved)
        let db = try ImportHistory(root: root, owner: owner)
        let job = burst(100)
        let fresh = PhotoJob(shots: burst(50).shots)
        try await db.enqueue([saved, job, fresh])
        let choices = [PhotoChoice(pick: 3, score: 7, auto: true, job: UUID()),
                       PhotoChoice(pick: 1, score: 7, auto: true, job: UUID())]
        let children = try await db.rank(job, choices: choices)
        #expect(children.map(\.id) == choices.map(\.job))
        #expect(children.map(\.ids) == [job.shots[3].ids, job.shots[1].ids])
        let resumed = try ImportHistory(root: root, owner: owner)
        let queue = try await resumed.pending()
        #expect(queue.map(\.id) == [saved.id, choices[0].job, choices[1].job, fresh.id])
        #expect(queue.compactMap(\.selection?.rank) == [1, 2])
        #expect(try await resumed.processed() == Set(job.ids))
        let first = try #require(children.first)
        let again = PhotoChoice(pick: 0, score: 10, auto: true, job: UUID())
        await #expect(throws: PhotoServiceError.self) { try await db.rank(first, choices: [again]) }
        let collision = PhotoChoice(pick: 0, score: 10, auto: true, job: saved.id)
        await #expect(throws: PhotoServiceError.self) { try await db.rank(fresh, choices: [collision]) }
        #expect(try await db.pending().first?.saved == true)
    }

    @Test func suggestionsArePrivateOrderedAndDecisionsSurviveRepeatedTaps() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        let job = burst(100)
        let older = burst(50)
        try await db.enqueue([job, older])
        for parent in [job, older] {
            let folder = try cache(parent, in: db, picks: [2, 0])
            let choices = [PhotoChoice(pick: 2, score: 8, auto: false, job: UUID()),
                           PhotoChoice(pick: 0, score: 7, auto: false, job: UUID())]
            #expect(try await db.rank(parent, choices: choices).isEmpty)
            try FileManager.default.removeItem(at: folder)
        }
        let resumed = try ImportHistory(root: root, owner: owner)
        #expect(try await resumed.pending().isEmpty)
        let options = try await resumed.suggestions()
        #expect(options.map(\.frame.parent) == [job.id, older.id, job.id, older.id])
        #expect(options.map(\.frame.rank) == [1, 1, 2, 2])
        let first = try #require(options.first)
        let last = try #require(options.last)
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.suggestions().isEmpty)
        try await other.decide(first.id, keep: true)
        #expect(try await other.pending().isEmpty)
        #expect(try Data(contentsOf: first.preview) == Data([2]))
        try await resumed.decide(first.id, keep: true)
        try await resumed.decide(last.id, keep: false)
        try await resumed.decide(last.id, keep: true)
        var child = try #require(try await db.pending().first)
        #expect(child.selection?.choice == first.frame.choice)
        #expect(child.shots.first?.date == job.shots[2].date)
        child.started = true
        child.saved = true
        try await db.store(child)
        try await db.decide(first.id, keep: true)
        try await db.decide(first.id, keep: false)
        #expect(try await db.pending().map(\.saved) == [true])
        #expect(try await db.suggestions().count == 2)
        #expect(!FileManager.default.fileExists(atPath: first.preview.path))
        #expect(!FileManager.default.fileExists(atPath: last.preview.path))
    }

    @Test func finalScoresAcrossBatchesKeepTheInspectorOnItsPhotoWhenBetterEditsArrive() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        func offer(_ score: Int, captured: Int, tenths: Int? = nil, format: PhotoResultFormat? = nil) async throws -> UUID {
            var job = burst(captured)
            job.batch = UUID()
            let id = UUID()
            let choice = PhotoChoice(pick: 0, score: nil, auto: nil, job: id)
            try await db.enqueue([job])
            let children = try await db.rank(job, choices: [choice], shortlist: true)
            var edit = try #require(children.first)
            edit.selection?.verdict = EditVerdict(decision: .review, score: score, scoreTenths: tenths)
            // Mirror CameraImport's offer, including the explicit zero
            // edition. Only this exact delivery scratch file can be retired.
            let codec = format ?? .jpeg
            edit.resultFormat = codec
            edit.resultEdition = 0
            let file = db.deliveryURL(id, format: codec, edition: 0)
            let other = db.deliveryURL(id, format: codec, edition: 1)
            let legacy = db.directory.appendingPathComponent(id.uuidString.lowercased() + "-delivery." + codec.rawValue)
            try Data([91]).write(to: other)
            try Data([92]).write(to: legacy)
            try Data([UInt8(score)]).write(to: file)
            try await db.offer(edit, image: file, preview: Data([0]))
            try await db.remove(edit)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try Data(contentsOf: other) == Data([91]))
            #expect(try Data(contentsOf: legacy) == Data([92]))
            return id
        }
        let low = try await offer(5, captured: 600)
        let tied = try await offer(8, captured: 300, tenths: 82)
        let selected = try await offer(8, captured: 200, tenths: 84, format: .heic)
        let before = try await db.suggestions()
        #expect(before.map(\.id) == [selected, tied, low])
        #expect(before.map { $0.edit?.pathExtension } == ["heic", "jpg", "jpg"])
        let current = try #require(before.first)
        let highest = try await offer(9, captured: 100, tenths: 85)
        let tie = try await offer(8, captured: 300, tenths: 82)
        let equal = [tie, tied].sorted { $0.uuidString < $1.uuidString }
        let arrivals = try await db.suggestions()
        #expect(arrivals.map(\.frame.rankScore) == [85, 84, 82, 82, 50])
        #expect(arrivals.map(\.id) == [highest, selected] + equal + [low])
        #expect(PhotoSuggestion.neighbor(selected, 0, in: arrivals)?.inspectorURL == current.inspectorURL)
        #expect(PhotoSuggestion.neighbor(selected, -1, in: arrivals)?.id == highest)
        try await db.decide(current.id, keep: true)
        let remaining = try await db.suggestions()
        #expect(current.nextAfterDecision(in: remaining)?.id == equal[0])
        let last = try #require(remaining.last)
        try await db.decide(last.id, keep: false)
        let restored = try ImportHistory(root: root, owner: owner)
        let later = try await restored.suggestions()
        #expect(later.map(\.id) == [highest] + equal)
        #expect(last.nextAfterDecision(in: later)?.id == equal[1])
        #expect(try await restored.pending().isEmpty)
    }

    @Test func earlierUneditedChoicesNeverTriggerAFinishedEditAlert() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        let first = burst(90)
        let second = burst(70)
        try await db.enqueue([first, second])
        for job in [first, second] {
            _ = try cache(job, in: db, picks: [0])
            _ = try await db.rank(job, choices: [PhotoChoice(pick: 0, score: 8, auto: false, job: UUID()),
                                                  PhotoChoice(pick: 1, score: 9, auto: true, job: UUID())])
            #expect(try await !db.takeReviewAlert())
        }
        let restored = try ImportHistory(root: root, owner: owner)
        for edit in try await restored.pending() { try await restored.remove(edit) }
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await !other.takeReviewAlert())
        #expect(try await !restored.takeReviewAlert())
        #expect(try await !db.takeReviewAlert())
        #expect(try await db.suggestions().count == 2)

        let onlyAuto = burst(50)
        try await db.enqueue([onlyAuto])
        let edits = try await db.rank(onlyAuto, choices: [PhotoChoice(pick: 0, score: 10, auto: true, job: UUID())])
        for edit in edits { try await db.remove(edit) }
        #expect(try await !db.takeReviewAlert())

        let last = burst(40)
        try await db.enqueue([last])
        _ = try cache(last, in: db, picks: [0])
        let choice = PhotoChoice(pick: 0, score: 7, auto: false, job: UUID())
        _ = try await db.rank(last, choices: [choice])
        try await db.decide(choice.job, keep: false)
        #expect(try await !db.takeReviewAlert())
    }

    @Test func malformedRanksAndInterruptedCopiesLeaveTheEntireBurstRecoverable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        let job = burst(100)
        try await db.enqueue([job])
        let auto = PhotoChoice(pick: 0, score: 10, auto: true, job: UUID())
        for bad in [PhotoChoice(pick: 0, score: 9, auto: true, job: UUID()),
                    PhotoChoice(pick: 1, score: 9, auto: true, job: auto.job),
                    PhotoChoice(pick: 1, score: 9, auto: true, job: job.id),
                    PhotoChoice(pick: 4, score: 9, auto: true, job: UUID()),
                    PhotoChoice(pick: 1, score: 0, auto: true, job: UUID())] {
            await #expect(throws: PhotoServiceError.self) { try await db.rank(job, choices: [auto, bad]) }
        }
        _ = try cache(job, in: db, picks: [1])
        let optional = PhotoChoice(pick: 1, score: 9, auto: false, job: UUID())
        let missing = PhotoChoice(pick: 2, score: 8, auto: false, job: UUID())
        await #expect(throws: (any Error).self) { try await db.rank(job, choices: [auto, optional, missing]) }
        #expect(try await db.pending().map(\.id) == [job.id])
        #expect(try await db.suggestions().isEmpty)
        #expect(try await db.processed().isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: db.directory.path)
        #expect(!files.contains { $0.hasSuffix(".jpg") })
    }

    @Test func photoPermissionRetryNeverRecreatesAlreadyDeliveredOrRemovedJobs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        var waiting = burst(100)
        waiting.issue = PhotoJobIssue(kind: .photos, message: "Photos off")
        var foreground = burst(90)
        foreground.issue = PhotoJobIssue(kind: .foreground, message: "Open Muffly")
        var failed = burst(80)
        failed.issue = PhotoJobIssue(kind: .processing, message: "Bad RAW")
        try await db.enqueue([waiting, foreground, failed])

        async let first: Int = db.retryPhotoSaves()
        async let second: Int = db.retryPhotoSaves()
        let (a, b) = try await (first, second)
        #expect(a + b == 2)
        var saved = try #require(try await db.pending().first(where: { $0.id == waiting.id }))
        #expect(saved.issue == nil)
        saved.saved = true
        try await db.store(saved)
        try await db.remove(foreground)
        #expect(try await db.retryPhotoSaves() == 0)
        let live = try await db.pending()
        #expect(live.first(where: { $0.id == saved.id })?.saved == true)
        #expect(live.first(where: { $0.id == failed.id })?.issue?.kind == .processing)
        #expect(!live.contains(where: { $0.id == foreground.id }))
        try await db.remove(saved)
        #expect(try await db.retryPhotoSaves() == 0)
        #expect(try await db.pending().map(\.id) == [failed.id])
    }
}
