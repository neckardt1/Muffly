import Foundation
import Testing
@testable import Muffly

struct PhoneInboxTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let owner = UUID()

    private func selection(count: Int = 5) -> PhoneBatch {
        .init(id: UUID(), owner: owner, expected: count, created: Date().timeIntervalSince1970,
              files: (0..<count).map { String(format: "%04d.jpg", $0) })
    }

    private func stage(_ batch: PhoneBatch, in directory: URL, damaged: Bool = false) throws {
        let sample = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in batch.files {
            let url = directory.appendingPathComponent(name)
            if damaged { try Data([0]).write(to: url) }
            else { try FileManager.default.copyItem(at: sample, to: url) }
        }
        try batch.save(in: directory)
    }

    @Test func interruptedAndCorruptImportsDontPublishOrBlockOtherBatches() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        let bad = selection(count: 1), first = selection(), second = selection(), partial = selection()
        try await db.beginInbox(partial) // Provider cancelled before writing a complete manifest.
        let group = root.appendingPathComponent("share")
        for batch in [bad, first, second] {
            let folder = group.appendingPathComponent("Inbox/" + batch.id.uuidString.lowercased())
            try stage(batch, in: folder, damaged: batch.id == bad.id)
        }
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await !PhoneInbox.recover(other, group: group))
        #expect(try await other.inboxReceipts().isEmpty)
        #expect(try await PhoneInbox.recover(db, group: group))
        let reopened = try ImportHistory(root: root, owner: owner)
        #expect(try await !PhoneInbox.recover(reopened, group: group))
        let jobs = try await reopened.pending()
        #expect(Set(jobs.compactMap(\.batch)) == [first.id, second.id])
        #expect(jobs.flatMap(\.shots).count == 10)
        let receipts = try await reopened.inboxReceipts()
        #expect(receipts.filter(\.handedOff).count == 2)
        #expect(receipts.count == 4 && !receipts.contains(where: \.confirmed))
        try await reopened.keepOriginals(partial.id)
        #expect(try await reopened.inboxReceipts().count == 3)
        #expect(try await reopened.pending().map(\.id) == jobs.map(\.id))
    }

    @Test func manifestBindsEachFileToOneSlotAndSource() throws {
        var batch = selection()
        batch.files[1] = batch.files[0]
        #expect(!batch.complete)
        batch.files[1] = "../0001.jpg"
        #expect(!batch.complete)
        batch.files[1] = "0001.heic"
        #expect(batch.complete)
        let files = batch.files.enumerated().map { i, name in
            CameraFile(id: "inbox/" + batch.id.uuidString + "/" + name, name: name, folder: "Muffly Inbox",
                       byteCount: 1024, capturedAt: Date(timeIntervalSince1970: i < 3 ? 100 : 120))
        }
        let jobs = try batch.jobs(for: files)
        #expect(jobs.map(\.shots.count) == [2,3])
        #expect(jobs.allSatisfy { $0.batch == batch.id && $0.part?.count == 2 })
        #expect(jobs.allSatisfy { $0.part?.autoSaveTenths == nil })
        batch.autoSaveTenths = PhotoSavePolicy.reviewFirst.cutoff
        batch.focusNote = BatchNote.clean("  Include everyone 🌻\n")
        let restored = try JSONDecoder().decode(PhoneBatch.self, from: JSONEncoder().encode(batch))
        #expect(try restored.jobs(for: files).allSatisfy { $0.part?.autoSaveTenths == 0 && $0.part?.focusNote == "Include everyone 🌻" })
        #expect(throws: InboxError.self) { try batch.jobs(for: Array(files.dropLast())) }
        #expect(throws: InboxError.self) { try selection().jobs(for: files) }
    }

    @Test func unchangedReviewKeepsSuppliedBytesAndWaitsForReceipt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        let batch = selection(count: 1)
        try await db.beginInbox(batch)
        try stage(batch, in: db.phoneDirectory(batch.id))
        try await PhoneInbox.prepare(batch, in: db)
        try await PhoneInbox.prepare(batch, in: db)
        let job = try #require(try await db.pending().first)
        let choices = [PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())]
        let children = try await db.rank(job, choices: choices, shortlist: true, directed: true)
        var child = try #require(children.first)
        let source = try #require(await db.staged(child, 0))
        let bytes = try Data(contentsOf: source)
        child.selection?.verdict = EditVerdict(decision: .review, score: 8)
        child.originalCopy = true
        try await db.offer(child, image: source, preview: bytes)
        try await db.remove(child)
        let reopened = try ImportHistory(root: root, owner: owner)
        let item = try #require(try await reopened.suggestions().first)
        #expect(item.originalCopy)
        #expect(try Data(contentsOf: item.inspectorURL) == bytes)
        #expect(try await reopened.inboxReceipts().first?.confirmed == false)
        #expect(try await reopened.takeInboxAlert(batch.id))
        #expect(try await !reopened.takeInboxAlert(batch.id))
        _ = try await reopened.request(child.id, choice: .keep)
        try await reopened.markWriting(child.id, writing: true)
        #expect(try await reopened.inboxReceipts().first?.unresolvedKeeps == 1)
        try await reopened.decide(child.id, keep: true)
        #expect(try await reopened.inboxReceipts().first?.confirmed == false)
        let request = try #require(try await reopened.pendingReviews().first)
        try await reopened.acknowledge(request)
        let receipt = try #require(try await reopened.inboxReceipts().first)
        #expect(receipt.confirmed && receipt.unchanged == 1 && receipt.saved == 1)
    }

    @Test func skippedOrUnverifiedSavesNeverCountAsConfirmed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ImportHistory(root: root, owner: owner)
        for skip in [true, false] {
            let batch = selection(count: 1)
            try await db.beginInbox(batch)
            try stage(batch, in: db.phoneDirectory(batch.id))
            try await PhoneInbox.prepare(batch, in: db)
            var job = try #require(try await db.pending().first)
            job.saved = !skip
            job.verified = !skip
            try await db.remove(job, discarded: skip)
            let receipt = try #require(try await db.inboxReceipts().first { $0.id == batch.id })
            #expect(!receipt.confirmed && receipt.saved == 0)
            #expect(skip ? receipt.skipped == 1 : receipt.verified == 1)
        }
    }
}
