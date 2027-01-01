import Foundation
import SQLite3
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
                         pollInterval: .zero, retryDelay: retry, recoverJobFailures: false)
    }

    private func clean() { try? FileManager.default.removeItem(at: root) }

    @Test func pickerFreezesTheNoteBeforeCopyAndRestoresOnlyUncommittedDrafts() async throws {
        defer { clean() }
        let owner = service.userID
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.setNextFocus(""); model.stop() }
        model.setNextFocus("First selection")
        await model.acceptStills(owner: owner, count: 1) { _, _ in throw InboxError.incomplete }
        #expect(model.nextFocus == "First selection")
        let sample = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        await model.acceptStills(owner: owner, count: 1) { _, directory in
            #expect(model.nextFocus.isEmpty)
            model.setNextFocus("Following selection")
            let url = directory.appendingPathComponent("0000.jpg")
            try FileManager.default.copyItem(at: sample, to: url)
            return url
        }
        try await until { !model.isRunning }
        let db = try history()
        #expect(try await db.archive().batches.first?.focusNote == "First selection")
        #expect(model.nextFocus == "Following selection")
        await model.acceptStills(owner: owner, count: 1) { _, _ in
            model.setNextFocus("Newer draft")
            throw InboxError.incomplete
        }
        #expect(model.nextFocus == "Newer draft")
    }

    @Test func rerunMatchesOnlySeenOriginalsAndLeavesFutureDefaultsAndOldSavesAlone() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        card.files = card.files.map {
            CameraFile(id: "usb|camera|\($0.folder)|\($0.name)|123|100", name: $0.name, folder: $0.folder,
                       byteCount: 123, capturedAt: $0.capturedAt)
        }
        let input = card.files[0].id
        let old = Set(card.files.map(\.id))
        try await db.record(Array(old))
        card.files += [file("new.ARW", 20), file("new.JPG", 20)]
        let owner = service.userID
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        #expect(model.savePolicy.cutoff == 90)
        model.setSavePolicy(PhotoSavePolicy(threshold: 94))
        let archive = try await model.importArchive(owner: owner)
        #expect(archive.batches.isEmpty && archive.raws.map(\.name) == ["first.ARW", "winner.DNG"])
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.archive().raws.isEmpty)
        await #expect(throws: ImportFailure.self) { try await other.validateReprocess([input]) }
        let fresh = ImportModel(service: Server(), root: root)
        #expect(fresh.savePolicy.cutoff == 90)
        model.setNextFocus("  Include the whole team  ")
        #expect(fresh.nextFocus.isEmpty)
        let rerun = ImportModel.Rerun(owner: owner, ids: [input], focusNote: "One candid")
        model.read(.camera, source: card, rerun: .init(owner: UUID(), ids: [input]))
        #expect(!model.copying)
        let missing = Card()
        model.read(.camera, source: missing, rerun: rerun)
        try await until { !model.copying }
        #expect(model.copyError != nil && !model.copy.safeToUnplug && missing.reads.isEmpty)
        #expect(try await db.pending().isEmpty)

        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [pick]
        service.onStatus = { job in
            if job != pick.job { return PhotoStatus(stage: .ranked, choices: [pick], shortlist: true, directed: true) }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(owner)/\(job)/result.jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 10), directed: true)
        }
        model.read(.camera, source: card, rerun: rerun)
        model.finishChoosingReprocess()
        try await until { !model.isRunning && model.suggestions.count == 1 }
        #expect(model.copy.safeToUnplug && card.downloads == ["first.ARW", "first.ARW"])
        let version = try #require(try await db.archive().batches.first?.rawIDs.first)
        #expect(version != input && RAWFingerprint.sourceID(version) == input)
        #expect(try await db.processed() == old.union([version]))
        let first = try #require(service.parts.values.first)
        #expect(first.part.autoSaveTenths == 0 && model.savePolicy.cutoff == 94)
        #expect(first.part.focusNote == "One candid" && !model.nextFocus.isEmpty)
        #expect(library.saved.isEmpty && service.receipts.isEmpty)
        #expect(try await db.archive().batches.first?.rawIDs == [version])
        _ = try await model.photoChoice(owner: owner, job: pick.job, choice: "keep", batch: first.batch)
        try await until { !model.reviewsPending && library.saved.count == 1 }
        let receipt = try #require(try await db.archive().batches.first)
        #expect(receipt.saved == 1 && receipt.outputs.map(\.name) == ["first.ARW"])
        #expect(receipt.focusNote == "One candid")
        #expect(try await db.lastReceipt()?.focusNote == "One candid")
        #expect(try await other.archive().batches.isEmpty)
        let next = ImportModel(service: service, library: library, root: root)
        defer { next.stop() }
        #expect(next.savePolicy.cutoff == 94)
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        next.read(.camera, source: card)
        try await until { !next.isRunning && service.parts.count == 2 }
        // Image Capture must read the indexed candidate to verify its bytes.
        #expect(card.downloads == ["first.ARW", "first.ARW", "first.ARW", "new.ARW"])
        #expect(next.copy.copied == 1 && next.copy.knownShots == 2)
        let regular = try #require(service.parts.values.first { $0.batch != first.batch })
        #expect(regular.part.autoSaveTenths == 94)
        #expect(regular.part.focusNote == "Include the whole team" && next.nextFocus.isEmpty)
        next.setNextFocus("Still waiting")
        next.read(.camera, source: card)
        try await until { !next.isRunning }
        #expect(next.nextFocus == "Still waiting")
        next.setNextFocus("")
        next.read(.camera, source: card, rerun: .init(owner: owner, ids: receipt.rawIDs))
        try await until { !next.isRunning && service.parts.count == 3 }
        #expect(next.copy.copied == 1 && card.downloads.last == "first.ARW")
        #expect(Set(service.parts.values.map(\.batch)).count == 3)
        #expect(library.saved.count == 1 && service.receipts == [pick.job])
        #expect(try await db.archive().batches.last?.outputs.count == 1)
    }

    @Test func interruptedRerunRetainsItsPolicyAndCannotBeStagedTwice() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        let ids = Set(card.files.filter(\.isRAW).map(\.id))
        try await db.record(card.files.map(\.id))
        let copy = try importer()
        copy.takeFocusNote = { "Three only" }
        card.truncate = "winner.DNG"
        await #expect(throws: (any Error).self) {
            _ = try await copy.run(source: card, copyOnly: true, reprocess: ids) { _ in }
        }
        let job = try #require(try await db.pending().first)
        #expect(job.copying == true && job.part?.autoSaveTenths == 0)
        await #expect(throws: ImportFailure.self) { try await db.validateReprocess(ids) }
        card.truncate = nil
        let resumed = try await importer().run(source: card, copyOnly: true) { _ in }
        let reopened = try #require(try await db.pending().first)
        #expect(resumed.safeToUnplug && reopened.id == job.id && reopened.batch == job.batch)
        #expect(reopened.part?.focusNote == "Three only")
        #expect(reopened.part?.autoSaveTenths == 0 && card.downloads.count(where: { $0 == "first.ARW" }) == 1)
    }

    // The scripted sample intentionally reuses one bundled DNG for three
    // different scenes. Model distinct card originals for folder tests.
    private func mount(_ file: CameraFile, from camera: SimulatedCameraSource, in folder: URL) async throws -> URL {
        let url = try await camera.download(file, to: folder)
        if file.isRAW {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(file.name.utf8))
        }
        return url
    }

    @Test func folderRerunSkipsNewFilesWithoutChangingAutomaticImportOnReplug() async throws {
        defer { clean() }
        let suite = "Rerun.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = CameraFolder(defaults: defaults)
        let model = ImportModel(cameraFolder: folder, service: service, library: library, root: root)
        defer { model.stop() }
        let dcim = root.appendingPathComponent("DCIM")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        let camera = SimulatedCameraSource()
        let files = try await camera.connect().files
        for file in files.prefix(2) { _ = try await mount(file, from: camera, in: dcim) }
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        model.start(.folder(dcim))
        try await until { !model.isRunning && service.parts.count == 1 }
        let archive = try await model.importArchive(owner: service.userID)
        let id = try #require(archive.raws.first?.id)
        #expect(archive.raws.first?.usesFiles == true)
        for file in files.dropFirst(2).prefix(2) { _ = try await mount(file, from: camera, in: dcim) }
        folder.rearm()
        model.read(.folder(dcim), rerun: .init(owner: service.userID, ids: [id]))
        model.finishChoosingReprocess()
        try await until { !model.isRunning && service.parts.count == 2 }
        #expect(model.copy.safeToUnplug && model.copy.copied == 1)
        #expect(await folder.nextConnection() == nil)
        #expect(try await history().archive().batches.first?.rawIDs == [id])
        folder.rearm()
        let next = try #require(await folder.nextConnection())
        model.read(.folder(next), restored: true)
        try await until { !model.isRunning && service.parts.count == 3 }
        #expect(model.copy.copied == 1 && model.copy.knownShots == 1)
        #expect(service.parts.values.compactMap(\.part.autoSaveTenths).sorted() == [0,90,90])
    }

    @Test func reconnectVerifiesEveryOccurrenceWithoutReplacingDamagedBytesOrRepeatingWork() async throws {
        defer { clean() }
        let card = root.appendingPathComponent("DCIM")
        let files = FileManager.default
        try files.createDirectory(at: card, withIntermediateDirectories: true)
        let original = card.appendingPathComponent("one.dng")
        let alias = card.appendingPathComponent("other.dng")
        let fixture = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "dng"))
        let bytes = try Data(contentsOf: fixture)
        try bytes.write(to: original)
        let preview = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
        try files.copyItem(at: preview, to: card.appendingPathComponent("one.jpg"))
        let db = try history()
        func scan(_ rerun: Set<String>? = nil) async throws -> ImportProgress {
            try await importer().run(source: FolderSource(directory: card), copyOnly: true, reprocess: rerun) { _ in }
        }
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        _ = try await scan()
        _ = try await importer().run(source: nil) { _ in }
        let key = try #require(try await db.archive().raws.first?.id)
        _ = try await scan([key])
        _ = try await importer().run(source: nil) { _ in }
        let batches = try await db.archive().batches.map(\.id)
        try #require(batches.count == 2)
        let first = try #require(try await db.cameraInventory(batches[0]).frames.first)
        let second = try #require(try await db.cameraInventory(batches[1]).frames.first)
        let missing = try #require(first.local)
        let corrupt = try #require(second.local)
        try files.moveItem(at: missing, to: root.appendingPathComponent("held"))
        let damaged = Data(repeating: 98, count: bytes.count)
        try damaged.write(to: corrupt)
        try files.moveItem(at: original, to: alias)
        #expect(try await db.cameraInventory(batches[1]).frames.first?.local == nil)
        let restored = try await scan()
        #expect(restored.copied == 0 && restored.knownShots == 1 && restored.recovered == 2 && restored.safeToUnplug)
        #expect(try Data(contentsOf: corrupt) == damaged)
        #expect(try Data(contentsOf: alias) == bytes)
        for prior in [first, second].enumerated() {
            let frame = try #require(try await history().cameraInventory(batches[prior.offset]).frames.first)
            #expect(frame.curation == prior.element.curation && frame.source == key)
            #expect(frame.edit == nil && frame.exported == nil && frame.sha256 == first.sha256)
            let recovered = try #require(frame.local)
            #expect(try Data(contentsOf: recovered) == bytes)
            _ = try await scan()
            #expect(try await db.cameraInventory(batches[prior.offset]).frames.first?.local == recovered)
        }
        #expect(try await db.archive().batches.map(\.id) == batches)
        #expect(try await db.pending().isEmpty)
        #expect(library.saved.isEmpty && service.receipts.isEmpty)
    }

    @Test func failedInterruptedAndForeignRecoveriesLeaveTheQueueAndEveryByteAlone() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        let file = CameraFile(id: "usb|fixture|DCIM|one.DNG|123|10", name: "one.DNG", folder: "DCIM",
                              byteCount: 123, capturedAt: nil)
        card.files = [file, CameraFile(id: "usb|fixture|DCIM|one.JPG|123|10", name: "one.JPG", folder: "DCIM",
                                       byteCount: 123, capturedAt: nil)]
        _ = try await importer().run(source: card, copyOnly: true) { _ in }
        let job = try #require(try await db.pending().first)
        let url = try #require(await db.staged(job, 0))
        let damaged = Data(repeating: 77, count: 123)
        let timestamp = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try damaged.write(to: url)
        if let timestamp {
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        }
        #expect(await db.staged(job, 0) == nil)
        let alias = CameraFile(id: "usb|fixture|DCIM|alias.DNG|123|10", name: "alias.DNG", folder: "DCIM",
                               byteCount: 123, capturedAt: nil)
        card.files = [alias]
        let foreign = try ImportHistory(root: root, owner: UUID())
        let wrong = CameraImport(service: service, destination: nil, history: foreign)
        await #expect(throws: PhotoServiceError.self) { try await wrong.run(source: card, copyOnly: true) { _ in } }
        let tight = CameraImport(service: service, destination: nil, history: db, capacity: { _ in 122 })
        do {
            _ = try await tight.run(source: card, copyOnly: true) { _ in }
            Issue.record("Recovery must check space")
        } catch ImportFailure.storage(let needed, let free) { #expect(needed == 123 && free == 122) }
        var reads = 0
        card.beforeRead = { _ in
            reads += 1
            if reads == 2 { card.fixture[alias.name] = url } // changed after catalog comparison
        }
        defer { card.beforeRead = nil }
        await #expect(throws: USBError.self) { try await importer().run(source: card, copyOnly: true) { _ in } }
        card.fixture = [:]
        reads = 0
        card.beforeRead = { _ in
            reads += 1
            if reads == 2 { throw USBError.disconnected }
        }
        await #expect(throws: USBError.self) { try await importer().run(source: card, copyOnly: true) { _ in } }
        reads = 0
        let late = try importer()
        card.beforeRead = { _ in reads += 1 }
        late.readerIsCurrent = { reads < 2 }
        await #expect(throws: CancellationError.self) { try await late.run(source: card, copyOnly: true) { _ in } }
        #expect(try await foreign.pending().isEmpty)
        #expect(await db.staged(job, 0) == nil)
        #expect(try Data(contentsOf: url) == damaged)
        #expect(try await db.pending().map(\.id) == [job.id])
        #expect(try await db.processed().isEmpty)
        let after = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(after.recovered == 1 && after.total == 0 && after.safeToUnplug)
        #expect(try await db.pending().map(\.id) == [job.id])
        let recovered = try #require(try await history().staged(job, 0))
        #expect(try Data(contentsOf: recovered) == Data(repeating: 21, count: 123))
        #expect(try Data(contentsOf: url) == damaged)
        try damaged.write(to: recovered)
        #expect(try await importer().run(source: card, copyOnly: true) { _ in }.recovered == 1)
        #expect(try Data(contentsOf: recovered) == damaged)
        #expect(try await importer().run(source: card, copyOnly: true) { _ in }.recovered == 0)
        #expect(service.jobs.isEmpty && service.rawPaths.isEmpty && library.saved.isEmpty)
    }

    @Test func syntheticUSBAndFilesShareContentAfterAnAutomaticSave() async throws {
        defer { clean() }
        let card = Card()
        let raw = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "dng"))
        let size = Int64(try Data(contentsOf: raw).count)
        let file = CameraFile(id: "usb|camera|DCIM|frame.DNG|\(size)|10", name: "frame.DNG", folder: "DCIM",
                              byteCount: size, capturedAt: Date(timeIntervalSince1970: 10))
        let companion = CameraFile(id: "usb|camera|DCIM|frame.JPG|123|10", name: "frame.JPG", folder: "DCIM",
                                   byteCount: 123, capturedAt: file.capturedAt)
        card.files = [file, companion]
        card.fixture[file.name] = raw
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.choices = [pick]
        service.shortlist = true
        service.verdicts[pick.job] = EditVerdict(decision: .save, score: 9)
        service.steps = [.ranked, .childReady]
        _ = try await importer().run(source: card, copyOnly: true) { _ in }
        _ = try await importer().run(source: nil) { _ in }
        #expect(try rawFiles().count == 1)
        #expect(library.saved.count == 1 && service.receipts == [pick.job])
        let usb = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(usb.copied == 0 && usb.knownShots == 1)
        let dcim = root.appendingPathComponent("DCIM")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: raw, to: dcim.appendingPathComponent("renamed.dng"))
        let mounted = try await importer().run(source: FolderSource(directory: dcim), copyOnly: true) { _ in }
        #expect(mounted.copied == 0 && mounted.knownShots == 1)
        #expect(try await history().pending().isEmpty)
        #expect(service.jobs.count == 1 && service.previews.count == 1 && service.rawPaths.count == 1)
        #expect(try await history().archive().batches.first?.outputs.map(\.id) == [file.id])
    }

    @Test func cameraContentSurvivesRenamesMetadataReuseRelaunchAndAccountSwitches() async throws {
        defer { clean() }
        let card = root.appendingPathComponent("DCIM")
        let files = FileManager.default
        try files.createDirectory(at: card, withIntermediateDirectories: true)
        let fixture = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "dng"))
        let bytes = try Data(contentsOf: fixture)
        let first = card.appendingPathComponent("one.dng")
        let alias = card.appendingPathComponent("alias.dng")
        func write(_ url: URL, _ marker: UInt8) throws {
            // Preserve the name, size, modification time and decodable image.
            try (bytes + Data([marker])).write(to: url)
            let jpeg = url.deletingPathExtension().appendingPathExtension("jpg")
            if !files.fileExists(atPath: jpeg.path) {
                let preview = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
                try files.copyItem(at: preview, to: jpeg)
            }
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_750_000_000)], ofItemAtPath: url.path)
        }
        func scan(_ rerun: Set<String>? = nil) async throws -> ImportProgress {
            try await importer().run(source: FolderSource(directory: card), copyOnly: true, reprocess: rerun) { _ in }
        }
        try write(first, 1)
        let db = try history()
        #expect(try await scan().copied == 1)
        let job = try #require(try await db.pending().first)
        try write(alias, 1)
        let overlap = try await scan()
        #expect(overlap.copied == 0 && overlap.knownShots == 2)
        #expect(try await db.pending().map(\.id) == [job.id])
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        _ = try await importer().run(source: nil) { _ in }
        #expect(try rawFiles().count == 1)
        let prior = try #require(try await db.archive().raws.first?.id)
        #expect(try await scan().copied == 0)
        try write(first, 2)
        let changed = try await scan()
        #expect(changed.copied == 1 && changed.knownShots == 1)
        #expect(try await db.pending().first?.shots.first?.original.name == first.lastPathComponent)
        _ = try await importer().run(source: nil) { _ in }
        #expect(try await scan().copied == 0)
        let archive = try await history().archive()
        #expect(archive.batches.count == 2 && archive.raws.count == 2)
        // Matching metadata cannot silently substitute different bytes for a requested rerun.
        await #expect(throws: ImportFailure.self) { try await scan([prior]) }
        let recent = try #require(archive.raws.first { $0.id != prior })
        #expect(try await scan([recent.id]).copied == 1)
        #expect(try await db.pending().first?.part?.autoSaveTenths == 0)
        _ = try await importer().run(source: nil) { _ in }
        #expect(try await db.archive().batches.count == 3)

        let other = Server()
        let foreign = try ImportHistory(root: root, owner: other.userID)
        #expect(try await foreign.processed().isEmpty)
        try write(card.appendingPathComponent("copy.dng"), 2)
        let second = CameraImport(service: other, destination: library, history: foreign)
        let fresh = try await second.run(source: FolderSource(directory: card), copyOnly: true) { _ in }
        #expect(fresh.copied == 2 && fresh.knownShots == 1)
        #expect(try await scan().copied == 0)
        #expect(try Data(contentsOf: first) == bytes + Data([2]))
        #expect(try Data(contentsOf: alias) == bytes + Data([1]))
    }

    @Test func interruptedLegacyRerunNeverBindsNewBytesToAnOldMetadataKey() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        let sourceID = "usb|camera|DCIM|first.ARW|123|10"
        let file = CameraFile(id: sourceID, name: "first.ARW", folder: "DCIM", byteCount: 123, capturedAt: nil)
        let companion = CameraFile(id: "usb|camera|DCIM|first.JPG|123|10", name: "first.JPG", folder: "DCIM",
                                   byteCount: 123, capturedAt: nil)
        card.files = [file, companion]
        try await db.record([sourceID])
        var reads = 0
        card.beforeRead = { candidate in
            guard candidate.isRAW else { return }
            reads += 1
            if reads == 2 { throw USBError.disconnected } // Compared, never staged.
        }
        await #expect(throws: USBError.self) {
            try await importer().run(source: card, copyOnly: true, reprocess: [sourceID]) { _ in }
        }
        let interrupted = try #require(try await db.pending().first)
        let version = interrupted.shots[0].original.historyID
        #expect(version != sourceID && RAWFingerprint.sourceID(version) == sourceID)
        #expect(try await db.processed() == [sourceID])
        #expect(try await db.rawIndex(known: [sourceID, version]).digests.isEmpty)
        await #expect(throws: ImportFailure.self) { try await db.validateReprocess([sourceID]) }

        // Same metadata now identifies a different file. It must get its own
        // import and must never fill the paused slot or replace the old key.
        card.beforeRead = nil
        let replacement = root.appendingPathComponent("replacement")
        try Data(repeating: 45, count: 123).write(to: replacement)
        card.fixture[file.name] = replacement
        let changed = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(changed.copied == 1)
        #expect(await db.staged(interrupted, 0) == nil)
        let other = try #require(try await db.pending().first { $0.id != interrupted.id })
        #expect(other.shots[0].original.historyID != version)
        let changedFile = try #require(await db.staged(other, 0))
        #expect(try Data(contentsOf: changedFile) == Data(repeating: 45, count: 123))
        card.fixture = [:]
        _ = try await importer().run(source: card, copyOnly: true) { _ in }
        let resumed = try #require(await db.staged(interrupted, 0))
        #expect(try Data(contentsOf: resumed) == Data(repeating: 21, count: 123))
        let index = try await history().rawIndex(known: db.catalogState().known)
        #expect(index.byID[sourceID] == nil && index.digests.count == 2)
        #expect(try await db.pending().count == 2)
    }

    @Test func failedMoveResumesItsOriginalSlotFromRenamedFilesInsteadOfSuppressingTheRAW() async throws {
        defer { clean() }
        let db = try history()
        let files = FileManager.default
        let fixture = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "dng"))
        let size = Int64(try Data(contentsOf: fixture).count)
        let file = CameraFile(id: "usb|camera|DCIM|old.DNG|\(size)|10", name: "old.DNG", folder: "DCIM",
                              byteCount: size, capturedAt: nil)
        var job = PhotoJob(shots: [Shot(original: file, companion: nil)], batch: UUID())
        job.copying = true
        try await db.enqueue([job], source: "Fixture camera")
        let copy = root.appendingPathComponent("verified.dng")
        try files.copyItem(at: fixture, to: copy)
        let occupied = db.directory.appendingPathComponent(job.id.uuidString.lowercased() + "-0.dng")
        try files.createDirectory(at: occupied, withIntermediateDirectories: false)
        let waiting = job
        await #expect(throws: (any Error).self) {
            _ = try await db.stage(copy, from: root, job: waiting, index: 0)
        }
        try files.removeItem(at: occupied)
        let reserved = try await history().rawIndex(known: [file.id])
        #expect(reserved.digests.isEmpty && reserved.waiting == [file.id])
        #expect(try await db.processed().isEmpty)
        let card = root.appendingPathComponent("DCIM")
        try files.createDirectory(at: card, withIntermediateDirectories: true)
        let alias = card.appendingPathComponent("renamed.dng")
        try files.copyItem(at: fixture, to: alias)
        let jpeg = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
        try files.copyItem(at: jpeg, to: card.appendingPathComponent("renamed.jpg"))
        let resumed = try await importer().run(source: FolderSource(directory: card), copyOnly: true) { _ in }
        #expect(resumed.copied == 1 && resumed.safeToUnplug)
        #expect(try await db.pending().map(\.id) == [job.id])
        #expect(try await db.pending().first?.copying == nil)
        let staged = try #require(await db.staged(job, 0))
        #expect(files.contentsEqual(atPath: staged.path, andPath: alias.path))
        #expect(try await db.rawIndex(known: [file.id]).digests.count == 1)
        #expect(try await db.archive().batches.count == 1)
        #expect(try await importer().run(source: FolderSource(directory: card), copyOnly: true) { _ in }.copied == 0)
    }

    @Test func cancelPausesCopiedWorkUntilRetryOrExplicitSkip() async throws {
        defer { clean() }
        let db = try history()
        _ = try await importer().run(source: Card(), copyOnly: true) { _ in }
        let id = try #require(try await db.pending().first?.id)
        let files = try rawFiles()
        let pipeline = CameraImport(service: service, destination: library, history: db, pollInterval: .zero)
        _ = try await pipeline.run(source: nil, recovery: .cancel, recoveryJob: id) { _ in }
        #expect(service.events.isEmpty && files.count == 2)
        #expect(try await history().issues().first?.id == id)
        #expect(try rawFiles() == files)
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        _ = try await pipeline.run(source: nil, recovery: .retry, recoveryJob: id) { _ in }
        #expect(service.jobs == [id] && service.cancelled.isEmpty)
        #expect(try rawFiles().count == 2)
    }

    @Test func quotaErrorsAndMissingPreviewNeverReleaseTheSelectedRAW() async throws {
        defer { clean() }
        let db = try history()
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.choices = [pick]
        service.shortlist = true
        let owner = service.userID
        service.onStatus = { id in
            id == pick.job ? PhotoStatus(stage: .needRaw, pick: 0, raw: "\(owner)/\(id)/raw/0.arw".lowercased()) :
                PhotoStatus(stage: .ranked, choices: [pick], shortlist: true, directed: true)
        }
        _ = try await importer().run(source: Card(), copyOnly: true) { _ in }
        let parent = try #require(try await db.pending().first)
        let raw = try #require(await db.staged(parent, 0))
        let original = try Data(contentsOf: raw)
        let preview = db.directory.appendingPathComponent(parent.id.uuidString.lowercased() + "/0.jpg")
        try FileManager.default.removeItem(at: preview)
        let flow = CameraImport(service: service, destination: library, history: db, pollInterval: .zero, retryDelay: nil)
        _ = try await flow.run(source: nil) { _ in }
        #expect(try Data(contentsOf: raw) == original)
        #expect(try await db.pending().first?.copying == true)
        _ = try await importer().run(source: Card(), copyOnly: true) { _ in }
        service.onRaw = { _ in throw PhotoServiceError.http(413) }
        _ = try await flow.run(source: nil) { _ in }
        #expect(try await db.issues().first?.id == pick.job)
        #expect(try Data(contentsOf: raw) == original)
        service.onRaw = { _ in throw PhotoServiceError.http(429) }
        await #expect(throws: PhotoServiceError.self) {
            try await flow.run(source: nil, recovery: .retry, recoveryJob: pick.job) { _ in }
        }
        #expect(try await history().pending().first?.id == pick.job)
        #expect(try Data(contentsOf: raw) == original)
        #expect(library.saved.isEmpty && service.receipts.isEmpty)
    }

    @Test func remoteTerminalFlagsCannotDiscardAnUnconfirmedRAW() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        _ = try await importer().run(source: card, copyOnly: true) { _ in }
        var job = try #require(try await db.pending().first)
        job.started = true
        try await db.store(job)
        for stage in [PhotoStatus.Stage.saved, .cancelled] {
            service.onStatus = { _ in PhotoStatus(stage: stage) }
            await #expect(throws: ImportFailure.self) { try await importer().run(source: nil) { _ in } }
            #expect(try await history().pending().first?.id == job.id)
            #expect(try await db.processed().isEmpty)
            #expect(await db.staged(job, 0) != nil)
            #expect(await db.staged(job, 1) != nil)
        }
        service.onStatus = { _ in PhotoStatus(stage: .cancelled) }
        _ = try await importer().run(source: nil, recovery: .skip, recoveryJob: job.id) { _ in }
        #expect(try await db.pending().isEmpty)
        #expect(await db.staged(job, 0) != nil)
        #expect(try await db.processed() == Set(job.ids))
    }

    @Test func anExistingOriginalIsNeverUnlinkedToRestageAnotherCopy() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        _ = try await importer().run(source: card, copyOnly: true) { _ in }
        let job = try #require(try await db.pending().first)
        let original = try #require(await db.staged(job, 0))
        let bytes = try Data(contentsOf: original)
        let replacement = root.appendingPathComponent("replacement")
        try Data(repeating: 0, count: bytes.count).write(to: replacement)
        await #expect(throws: (any Error).self) {
            _ = try await db.stage(replacement, from: root, job: job, index: 0)
        }
        #expect(try Data(contentsOf: original) == bytes)
    }

    private func rawFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: history().directory, includingPropertiesForKeys: nil)
            .filter { CameraFile.rawExtensions.contains($0.pathExtension.lowercased()) }
    }

    @Test func directedImportWaitsTwiceAndOfflineKeepSurvivesReplacementAndLostReceipt() async throws {
        defer { clean() }
        let id = UUID()
        let option = PhotoChoice(pick: 0, score: nil, auto: nil, job: id)
        service.shortlist = true
        service.choices = [option]
        var selected = false, final = false
        service.onStatus = { [service] job in
            if job != id {
                return selected ? PhotoStatus(stage: .ranked, choices: [option], shortlist: true, directed: true) :
                    PhotoStatus(stage: .selecting, directed: true, waiting: "previews_ready")
            }
            if !final { return PhotoStatus(stage: .developing, pick: 0, directed: true, waiting: "edits_ready") }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result-1.jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 8), directed: true, edition: 1)
        }
        defer { service.onStatus = nil }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        model.read(.camera, source: Card())
        try await until { model.progress.detail == "Waiting for Dot’s shortlist" && !model.copying }
        #expect(model.copy.safeToUnplug && service.rawPaths.isEmpty && service.receipts.isEmpty)
        #expect(try rawFiles().count == 2)
        selected = true
        try await until { model.progress.detail == "Waiting for Dot’s final picks" }
        #expect(service.rawPaths.count == 1 && service.receipts.isEmpty && model.suggestions.isEmpty)
        // The shortlist affects uploads only. Both frames remain in custody.
        let raw = try #require(try rawFiles().first { $0.pathExtension == "arw" })
        #expect(try rawFiles().count == 2)
        let original = try Data(contentsOf: raw)
        final = true
        try await until { !model.processing }
        #expect(try rawFiles().contains(raw) && rawFiles().count == 2)
        #expect(model.error == nil && service.receipts.isEmpty && service.events.contains("available"))
        let item = try #require(model.suggestions.first)
        let batch = try #require(item.batch)
        let edit = try #require(item.edit)
        #expect(item.directed && item.id == id)
        let owner = service.userID
        await #expect(throws: PhotoServiceError.self) {
            _ = try await model.photoChoice(owner: UUID(), job: id, choice: "keep", batch: batch)
        }
        await #expect(throws: PhotoServiceError.self) {
            _ = try await model.photoChoice(owner: owner, job: id, choice: "keep", batch: UUID())
        }
        let db = try history()
        service.offline = true
        library.denyPermission = true
        #expect(try await model.photoChoice(owner: owner, job: id, choice: "keep", batch: batch) == "pending")
        try await until { model.reviewError?.contains("queued") == true }
        #expect(try await db.reviewRequest(id)?.state == .queued)
        #expect(FileManager.default.fileExists(atPath: edit.path) && service.receipts.isEmpty)
        #expect((try? Data(contentsOf: raw)) == original)
        // Neither the authoring screen nor its first ImportModel is needed now.
        library.denyPermission = false
        let relaunched = ImportModel(service: service, library: library, root: root)
        await relaunched.resumeSaved()
        #expect(library.saved == [edit] && service.receipts.isEmpty)
        #expect(try rawFiles().count == 2)
        #expect(try await db.reviewRequest(id)?.state == .saved)
        #expect(try await db.pendingReviews().count == 1)
        service.offline = false
        service.dropReceipt = true
        await relaunched.resumeSaved()
        #expect(service.receipts == [id] && library.saved.count == 1)
        #expect(try await db.pendingReviews().count == 1)
        service.dropReceipt = false
        await relaunched.resumeSaved()
        #expect(try await db.pendingReviews().isEmpty)
        #expect(try await relaunched.photoChoice(owner: owner, job: id, choice: "keep", batch: batch) == "saved")
        #expect(library.saved.count == 1 && service.rawPaths.count == 1)
        #expect(service.events.count(where: { $0 == "download" }) == 1)
        await #expect(throws: PhotoServiceError.self) {
            _ = try await relaunched.photoChoice(owner: owner, job: id, choice: "dismiss", batch: batch)
        }
    }

    private func offered(_ id: UUID, batch: UUID) async throws -> PhotoSuggestion {
        let db = try history()
        let parent = PhotoJob(shots: [Shot(original: file("review.DNG", 10), companion: nil)], batch: batch)
        try await db.enqueue([parent])
        let copy = root.appendingPathComponent(id.uuidString)
        try Data(repeating: 3, count: 123).write(to: copy)
        _ = try await db.stage(copy, from: root, job: parent, index: 0)
        let choice = PhotoChoice(pick: 0, score: nil, auto: nil, job: id)
        var child = try #require(try await db.rank(parent, choices: [choice], shortlist: true, directed: true).first)
        child.selection?.verdict = EditVerdict(decision: .review, score: 8)
        let jpeg = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        try await db.offer(child, image: jpeg, preview: Data(contentsOf: jpeg))
        try await db.remove(child)
        return try #require(try await db.suggestions().first(where: { $0.id == id }))
    }

    @Test func switchingOwnerDuringReviewCannotDecideOrReleaseAnotherAccountsRAW() async throws {
        defer { clean() }
        let owner = service.userID
        let item = try await offered(UUID(), batch: UUID())
        let raw = try #require(try rawFiles().first)
        let original = try Data(contentsOf: raw)
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        await model.resumeSaved()
        #expect(model.suggestions.map(\.id) == [item.id])
        service.userID = UUID()
        model.accountChanged(openCamera: false)
        await model.resumeSaved()
        await model.decide(item, keep: true)
        #expect(model.suggestions.isEmpty && library.saved.isEmpty && service.receipts.isEmpty)
        #expect(try rawFiles().isEmpty)
        #expect(try Data(contentsOf: raw) == original)
        service.userID = owner
        model.accountChanged(openCamera: false)
        await model.resumeSaved()
        #expect(model.suggestions.map(\.id) == [item.id])
        #expect(try Data(contentsOf: raw) == original)
        #expect(try await history().reviewRequest(item.id) == nil)
    }

    @Test func staleParentCannotReleaseASlotTransferredToTheShortlist() async throws {
        defer { clean() }
        let db = try history()
        _ = try await importer().run(source: Card(), copyOnly: true) { _ in }
        let parent = try #require(try await db.pending().first)
        let selected = try #require(await db.staged(parent, 1))
        let original = try Data(contentsOf: selected)
        let choice = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        let child = try #require(try await db.rank(parent, choices: [choice], shortlist: true, directed: true).first)
        await #expect(throws: ImportHistory.HistoryError.self) { try await db.remove(parent) }
        #expect(try await db.pending().map(\.id) == [child.id])
        #expect(await db.staged(child, 0) == selected)
        var delivered = child
        delivered.selection?.verdict = EditVerdict(decision: .review, score: 8)
        let jpeg = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        try await db.offer(delivered, image: jpeg, preview: Data(contentsOf: jpeg))
        try await db.remove(child) // Acknowledgement from before the edit arrived.
        #expect(try await db.suggestions().first?.id == child.id)
        #expect(try Data(contentsOf: selected) == original)
    }

    @Test func offlinePreDeliveryIntentAndWebDismissReplayOnTheImportingPhone() async throws {
        defer { clean() }
        let owner = service.userID, batch = UUID(), keep = UUID(), dismiss = UUID()
        let first = ImportModel(service: service, library: library, root: root)
        service.offline = true
        #expect(try await first.photoChoice(owner: owner, job: keep, choice: "keep", batch: batch) == "pending")
        try await until { first.reviewError?.contains("queued") == true }
        let db = try history()
        #expect(try await db.reviewRequest(keep)?.state == .remote)
        service.offline = false
        let next = ImportModel(service: service, library: library, root: root)
        await next.resumeSaved()
        #expect(service.decisions[keep] == .keep && library.saved.isEmpty && service.receipts.isEmpty)
        let firstEdit = try await offered(keep, batch: batch)
        let secondEdit = try await offered(dismiss, batch: batch)
        service.decisions[dismiss] = .dismiss
        await next.resumeSaved()
        #expect(library.saved == [firstEdit.edit] && service.receipts == [keep])
        #expect(service.dismissals == [dismiss] && next.suggestions.isEmpty)
        #expect(try await db.pendingReviews().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: try #require(secondEdit.edit).path))
        await next.resumeSaved()
        #expect(library.saved.count == 1 && service.dismissals.count == 1)
    }

    @Test func staleDismissRetainsJPEGForWebKeepAndCrashDuringWriteDoesNotDuplicate() async throws {
        defer { clean() }
        let id = UUID(), batch = UUID(), uncertain = UUID()
        let item = try await offered(id, batch: batch)
        let db = try history()
        let model = ImportModel(service: service, library: library, root: root)
        await model.resumeSaved()
        service.offline = true
        await model.decide(item, keep: false)
        try await until { model.reviewError?.contains("queued") == true }
        #expect(FileManager.default.fileExists(atPath: try #require(item.edit).path))
        #expect(model.suggestions.isEmpty)
        #expect(try rawFiles().count == 1)
        service.decisions[id] = .keep
        service.offline = false
        await model.resumeSaved()
        #expect(service.receipts == [id] && service.dismissals.isEmpty && library.saved == [item.edit])
        #expect(try rawFiles().count == 1)
        _ = try await offered(uncertain, batch: batch)
        try await db.request(uncertain, choice: .keep)
        try await db.markWriting(uncertain, writing: true)
        let relaunched = ImportModel(service: service, library: library, root: root)
        await relaunched.resumeSaved()
        #expect(library.saved.count == 1 && service.receipts.count == 1)
        #expect(relaunched.suggestions.first?.pending?.state == .writing)
        #expect(try rawFiles().count == 2)
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.pendingReviews().isEmpty)
    }

    @Test func preDeliveryDismissThenWebKeepDoesNotStopTheConsumer() async throws {
        defer { clean() }
        let id = UUID(), owner = service.userID
        let option = PhotoChoice(pick: 0, score: nil, auto: nil, job: id)
        service.shortlist = true
        service.choices = [option]
        service.onStatus = { [service] job in
            if job != id { return PhotoStatus(stage: .ranked, choices: [option], shortlist: true, directed: true) }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 8), directed: true)
        }
        defer { service.onStatus = nil; service.onDownload = nil }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        service.onDownload = { [service] _ in
            let batch = try #require(service.parts.values.first?.batch)
            #expect(try await model.photoChoice(owner: owner, job: id, choice: "dismiss", batch: batch) == "pending")
            try await until { service.decisions[id] == .dismiss }
            service.decisions[id] = .keep
        }
        model.read(.camera, source: Card())
        try await until { service.events.contains("available") && !model.processing && !model.reviewsPending }
        #expect(model.error == nil && model.issues.isEmpty && library.saved.count == 1 && service.receipts == [id])
        let relaunched = ImportModel(service: service, library: library, root: root)
        await relaunched.resumeSaved()
        #expect(relaunched.suggestions.isEmpty && library.saved.count == 1 && service.receipts == [id])
    }

    @Test func offlineDismissIsPendingUntilAcknowledgedAndThenCannotBeReversed() async throws {
        defer { clean() }
        let id = UUID(), batch = UUID(), owner = service.userID
        let item = try await offered(id, batch: batch)
        let edit = try #require(item.edit)
        let db = try history()
        #expect(try await !db.takeReviewAlert())
        let model = ImportModel(service: service, library: library, root: root)
        await model.resumeSaved()
        #expect(model.suggestions.map(\.id) == [id])
        service.offline = true
        for _ in 0..<2 {
            #expect(try await model.photoChoice(owner: owner, job: id, choice: "dismiss", batch: batch) == "pending")
        }
        try await until { model.reviewError?.contains("queued") == true }
        #expect(FileManager.default.fileExists(atPath: edit.path))
        #expect(try rawFiles().count == 1)
        service.offline = false
        await model.resumeSaved()
        try await until { !model.reviewsPending }
        #expect(try await model.photoChoice(owner: owner, job: id, choice: "dismiss", batch: batch) == "dismissed")
        #expect(!FileManager.default.fileExists(atPath: edit.path))
        #expect(try await !db.receiveRemoteChoice(id, choice: .keep))
        #expect(try await db.reviewRequest(id)?.receipt == "dismissed")
        #expect(service.dismissals == [id] && library.saved.isEmpty)
        #expect(try rawFiles().count == 1)
    }

    @Test func interruptedAutomaticWriteRequiresCheckingPhotosBeforeAnotherAttempt() async throws {
        defer { clean() }
        let db = try history()
        let restore = root.appendingPathComponent("restored")
        let snapshot = try ImportHistory(root: restore, owner: service.userID)
        service.steps.append(.ready) // A queued download reopens the same result before writing.
        library.onSave = { url in
            // Capture the durable state that survives if the process dies
            // after PhotoKit commits but before the success checkpoint.
            let writing = try #require(try await db.pending().first)
            #expect(writing.issue?.message == PhotoJobIssue.interruptedSave.message && !writing.saved)
            try await snapshot.enqueue([writing])
            try FileManager.default.copyItem(at: url, to: snapshot.deliveryURL(writing.id))
        }
        let pipeline = CameraImport(service: service, destination: library, history: db, pollInterval: .zero)
        _ = try await pipeline.run(source: Card()) { _ in }
        library.onSave = nil
        #expect(library.saved.count == 1)
        #expect(try await db.pending().isEmpty)
        let model = ImportModel(service: service, library: library, root: restore)
        await model.resumeSaved()
        await model.resumeSaved()
        #expect(try await snapshot.retryPhotoSaves() == 0)
        let issue = try #require(model.issues.first)
        #expect(issue.issue.kind == .interrupted && issue.issue.message.contains("Check Photos"))
        #expect(!model.isRunning && library.saved.count == 1)
        #expect(FileManager.default.fileExists(atPath: snapshot.deliveryURL(issue.id).path))
        service.steps = [.ready]
        await model.verifyAutomaticSave(issue)
        try await until { !model.processing }
        #expect(try await snapshot.pending().isEmpty)
        #expect(library.saved.count == 1 && service.events.last == "saved") // Legacy job.
    }

    @Test func verifiedAutomaticSaveSurvivesOfflineStopAndLostReply() async throws {
        defer { clean() }
        let db = try history()
        let job = PhotoJob(shots: [Shot(original: file("pick.DNG", 10), companion: nil)], started: true,
                           batch: UUID(), issue: .interruptedSave, directed: true)
        try await db.enqueue([job], source: "Fixture")
        service.offline = true
        service.onStatus = { [service] id in
            if service.offline { throw URLError(.notConnectedToInternet) }
            if service.receipts.contains(id) { return PhotoStatus(stage: .saved) }
            return PhotoStatus(stage: .ready, pick: 0, result: job.prefix(owner: service.userID) + "result.jpg")
        }
        defer { service.onStatus = nil }
        let model = ImportModel(service: service, library: library, root: root)
        await model.resumeSaved()
        let issue = try #require(model.issues.first)
        await model.verifyAutomaticSave(issue)
        await model.verifyAutomaticSave(issue)
        try await until { model.progress.stage == .offline }
        model.stop()
        try await until { !model.processing }
        let saved = try #require(try await db.pending().first)
        #expect(saved.saved && saved.verified == true && saved.issue == nil)
        #expect(try await db.lastReceipt()?.saved == 1)
        service.offline = false
        service.dropReceipt = true
        let next = ImportModel(service: service, library: library, root: root)
        next.start(.camera, restored: true)
        try await until { next.progress.stage == .offline && service.receipts == [job.id] }
        next.stop()
        try await until { !next.processing }
        service.dropReceipt = false
        next.start(.camera, restored: true)
        try await until { !next.processing }
        #expect(library.saved.isEmpty && service.events.count(where: { $0 == "verified" }) == 1)
        #expect(!service.events.contains("download") && !service.events.contains("saved"))
        #expect(try await db.pending().isEmpty)
        #expect(try await db.lastReceipt()?.saved == 1)
    }

    @Test func verifyingInterruptedKeepNeverWritesPhotosAndReplaysOnlyTheReceipt() async throws {
        defer { clean() }
        let id = UUID(), batch = UUID()
        _ = try await offered(id, batch: batch)
        let db = try history()
        try await db.request(id, choice: .keep)
        try await db.markWriting(id, writing: true)
        service.offline = true
        let model = ImportModel(service: service, library: library, root: root)
        await model.resumeSaved()
        let item = try #require(model.suggestions.first)
        await model.verifyInterruptedKeep(item)
        await model.verifyInterruptedKeep(item)
        try await until { model.reviewError?.contains("queued") == true }
        #expect(model.suggestions.isEmpty && model.manualKeeps == 1)
        #expect(try await db.reviewRequest(id)?.verified == true)
        #expect(service.receipts.isEmpty && library.saved.isEmpty)
        service.offline = false
        service.dropReceipt = true
        let next = ImportModel(service: service, library: library, root: root)
        await next.resumeSaved()
        #expect(service.events == ["verified"] && next.reviewsPending)
        service.dropReceipt = false
        await next.resumeSaved()
        #expect(!next.reviewsPending && library.saved.isEmpty && service.receipts == [id])
        #expect(try await next.photoChoice(owner: service.userID, job: id, choice: "keep", batch: batch) == "saved")
        #expect(service.events == ["verified"])
    }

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

    @Test func allOriginalsBeforeNetworkAndHistoryBeforeConfirmation() async throws {
        defer { clean() }
        let card = Card()
        let db = try history()
        service.onReceipt = { () async throws in
            #expect(self.library.dates == [card.files[2].capturedAt])
            #expect(try await db.processed() == Set(card.files.map(\.id)))
        }
        service.onBegin = {
            #expect(card.disconnects == 1)
            #expect(card.downloads == ["first.ARW", "winner.DNG"])
        }
        var events = [ImportProgress]()
        let result = try await importer().run(source: card) { events.append($0) }
        #expect(events.first(where: \.safeToUnplug)?.copied == 2)
        #expect(events.first(where: \.safeToUnplug)?.canBackground == false)
        #expect(events.contains { $0.canBackground && $0.stage == .selecting })
        #expect(service.formats == ["arw", "dng"])
        #expect(service.events == ["begin", "preview0", "preview1", "status", "status", "raw",
                                   "status", "status", "status", "download", "saved"])
        #expect(card.downloads == ["first.ARW", "winner.DNG"])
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

    @Test func sampleReviewCountsAndShowsBothKeepsAfterTheAutomaticPick() async throws {
        let model = ImportModel(service: service, library: library, root: root)
        defer {
            model.start(.camera)
            model.stop()
            clean()
        }
        model.start(.sample)
        for _ in 0..<200 where model.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        try #require(!model.isRunning && model.progress.stage == .finished)
        #expect(model.reviewStatus.text == "1 picked · 2 ready")
        let suggestions = model.suggestions
        try #require(suggestions.count == 2)
        let previews = try suggestions.map { try Data(contentsOf: $0.preview) }

        await model.decide(suggestions[0], keep: true)
        #expect(model.reviewStatus.text == "2 picked · 1 ready")
        await model.decide(suggestions[1], keep: true)
        #expect(model.reviewStatus.text == "3 picked · 0 ready")
        #expect(model.title == "3 photos picked")
        #expect(model.progress.previews.compactMap { $0.selection?.rank } == [1, 2, 3])
        #expect(model.progress.previews.dropFirst().map(\.data) == previews)
        #expect(model.progress.previews.dropFirst().map(\.filename) == suggestions.map(\.shot.original.name))
        #expect(library.saved.isEmpty)
    }

    @Test func rankedBurstKeepsAutosInOrderAndLeavesOptionalPreviewOffTheQueue() async throws {
        defer { clean() }
        let card = Card()
        card.files += [file("third.DNG", 8), file("third.JPG", 8)]
        let best = PhotoChoice(pick: 2, score: 7, auto: true, job: UUID())
        let optional = PhotoChoice(pick: 1, score: 9, auto: false, job: UUID())
        let other = PhotoChoice(pick: 0, score: 8, auto: true, job: UUID())
        service.choices = [best, optional, other]
        service.steps = [.ranked, .childReady, .childReady]
        let result = try await importer().run(source: card) { _ in }
        #expect(result.picked == 2 && result.pending == 0)
        #expect(result.total == 3 && result.reviewed == 3 && result.suggestionsAdded == 1)
        #expect(result.previews.compactMap { $0.selection?.rank } == [1, 3])
        #expect(service.previews == [0, 1, 2])
        #expect(service.events.filter { $0.hasPrefix("keep") } == ["keep2", "keep0"])
        #expect(card.downloads == ["first.ARW", "winner.DNG", "third.DNG"])
        #expect(service.rawPaths == ["\(service.userID)/\(best.job)/raw/0.dng".lowercased(),
                                     "\(service.userID)/\(other.job)/raw/0.arw".lowercased()])
        #expect(library.dates == [card.files[4].capturedAt, card.files[0].capturedAt])
        #expect(service.receipts == [best.job, other.job])

        let db = try history()
        #expect(try await db.processed() == Set(card.files.map(\.id)))
        #expect(try await db.pending().isEmpty)
        let suggestions = try await db.suggestions()
        #expect(suggestions.count == 1)
        let suggestion = try #require(suggestions.first)
        #expect(suggestion.frame.rank == 2 && suggestion.frame.choice == optional)
        #expect(suggestion.shot.original.name == "winner.DNG")
        #expect(suggestion.onPhone)
        let copies = try FileManager.default.contentsOfDirectory(atPath: db.directory.path).filter {
            $0.hasSuffix(".arw") || $0.hasSuffix(".dng")
        }
        #expect(copies.count == 3 && copies.contains { $0.hasSuffix("-1.dng") })
        #expect(try Data(contentsOf: suggestion.preview).starts(with: [0xff, 0xd8]))
        let stranger = try ImportHistory(root: root, owner: UUID())
        #expect(try await stranger.suggestions().isEmpty)

        card.files += [file("new.ARW", 30), file("new.JPG", 30)]
        service.steps = [.rejected]
        let next = try await importer().run(source: card) { _ in }
        #expect(next.knownShots == 3 && next.reviewed == 1)
        #expect(service.events.suffix(3) == ["begin", "preview0", "status"])
        #expect(try await db.suggestions().map(\.id) == [suggestion.id])
        let before = service.events
        try await db.decide(suggestion.id, keep: false)
        _ = try await importer().run(source: card) { _ in }
        #expect(service.events == before)
        #expect(try await db.suggestions().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: suggestion.preview.path))
        #expect(try rawFiles().count == 4)
    }

    @Test func automaticPickInspectorPairsOriginalFilenamesWithFinalScores() async throws {
        defer { clean() }
        let winner = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        let other = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [winner, other]
        service.verdicts = [winner.job: EditVerdict(decision: .save, score: 9, scoreTenths: 93),
                            other.job: EditVerdict(decision: .save, score: 9)]
        service.steps = [.ranked, .childReady, .childReady]

        let result = try await importer().run(source: Card()) { _ in }
        let dng = try #require(result.previews.first { $0.filename == "winner.DNG" })
        let arw = try #require(result.previews.first { $0.filename == "first.ARW" })
        #expect(dng.selection?.label.hasSuffix("9.3/10") == true)
        #expect(arw.selection?.label.hasSuffix("9/10") == true)
    }

    @Test func shortlistUploadsBeforeWaitingAndOnlyFinalEditsDecide() async throws {
        defer { clean() }
        let card = Card()
        card.files += [file("third.DNG", 8), file("third.JPG", 8), file("skip.ARW", 7.5), file("skip.JPG", 7.5)]
        let options = (0..<3).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        service.shortlist = true
        service.choices = options
        // The first candidate misses after editing. The second becomes the only
        // automatic keeper, the third needs review and the fourth never uploads.
        service.verdicts = [options[2].job: EditVerdict(decision: .review, score: 9),
                            options[1].job: EditVerdict(decision: .save, score: 7)]
        // Child completion order is independent once RAW transfers overlap.
        service.onStatus = { [service] id in
            if id == service.jobs.first { return PhotoStatus(stage: .ranked, choices: options, shortlist: true) }
            if id == options[0].job { return PhotoStatus(stage: .rejected) }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                               verdict: service.verdicts[id])
        }
        defer { service.onStatus = nil }
        let db = try history()
        let result = try await importer().run(source: card) { _ in }
        #expect(result.safeToUnplug && result.copied == 4 && result.reviewed == 4)
        #expect(result.picked == 1 && result.suggestionsAdded == 1)
        #expect(service.rawPaths.count == 3 && service.previews.count == 4)
        #expect(service.events.filter { $0.hasPrefix("keep") } == ["keep0", "keep1", "keep2"])
        #expect(Set(service.receipts) == Set([options[1].job, options[2].job]))
        #expect(library.dates == [card.files[2].capturedAt])
        #expect(result.previews.first?.selection?.verdict?.decision == .save)
        #expect(try await db.takeReviewAlert())
        #expect(try await !history().takeReviewAlert())
        let model = ImportModel(service: service, library: library, root: root)
        await model.resumeSaved()
        let item = try #require(model.suggestions.first)
        let edit = try #require(item.edit)
        #expect(item.id == options[2].job && item.frame.verdict?.score == 9)
        let expected = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        #expect(try Data(contentsOf: edit) == Data(contentsOf: expected))
        let thumbnail = try await PhotoProcessor().preview(expected)
        #expect(try Data(contentsOf: item.preview) == thumbnail)
        let stranger = try ImportHistory(root: root, owner: UUID())
        #expect(try await stranger.suggestions().isEmpty)
        let events = service.events
        service.offline = true
        library.fail = true
        await model.decide(item, keep: true)
        #expect(model.reviewError != nil && FileManager.default.fileExists(atPath: edit.path))
        #expect(try rawFiles().count == 4)
        library.fail = false
        await model.decide(item, keep: true)
        await model.decide(item, keep: true)
        #expect(library.dates == [card.files[2].capturedAt, card.files[4].capturedAt])
        #expect(library.saved.last == edit && service.events == events)
        #expect(try rawFiles().count == 4)
        #expect(try await db.pending().isEmpty)
        #expect(try await db.suggestions().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: edit.path))
        #expect(!FileManager.default.fileExists(atPath: item.preview.path))
    }

    @Test func lostReviewReceiptNeverReeditsAndDismissIsLocal() async throws {
        defer { clean() }
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [pick]
        service.verdicts[pick.job] = EditVerdict(decision: .review, score: 8)
        service.steps = [.ranked, .childReady, .childReady]
        service.dropReceipt = true
        await #expect(throws: URLError.self) { try await importer().run(source: Card()) { _ in } }
        let db = try history()
        #expect(try await !db.takeReviewAlert())
        #expect(try await db.pending().first?.delivered == true)
        service.dropReceipt = false
        _ = try await importer().run(source: nil) { _ in }
        #expect(try await db.takeReviewAlert())
        #expect(service.events.filter { $0 == "download" }.count == 1 && service.rawPaths.count == 1)
        let item = try #require(try await db.suggestions().first)
        let edit = try #require(item.edit)
        try await db.decide(item.id, keep: false)
        #expect(!FileManager.default.fileExists(atPath: edit.path))
        #expect(library.dates.isEmpty)
        #expect(try await db.pending().isEmpty)
    }

    @Test func missingVerdictCannotSaveOrNotify() async throws {
        defer { clean() }
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [pick]
        service.steps = [.ranked, .childReady, .childReady, .childReady]
        await #expect(throws: PhotoServiceError.self) { try await importer().run(source: Card()) { _ in } }
        #expect(library.dates.isEmpty && service.receipts.isEmpty)
        service.verdicts[pick.job] = EditVerdict(decision: .review, score: 8)
        service.brokenJPEG = true
        await #expect(throws: (any Error).self) { try await importer().run(source: nil) { _ in } }
        let db = try history()
        #expect(try await db.suggestions().isEmpty)
        #expect(try await !db.takeReviewAlert())
        service.brokenJPEG = false
        service.verdicts[pick.job] = EditVerdict(decision: .save, score: 8)
        _ = try await importer().run(source: nil) { _ in }
        #expect(library.dates.count == 1)
        #expect(try await !db.takeReviewAlert())
    }

    private func selectionCard() throws -> Card {
        let card = Card()
        card.files = []
        for i in 0..<3 {
            for ext in ["DNG", "JPG"] {
                let name = "frame\(i)." + ext
                card.files.append(CameraFile(id: "usb|fixture|DCIM|\(name)|123|10", name: name, folder: "DCIM",
                                             byteCount: 123, capturedAt: Date(timeIntervalSince1970: 10)))
                if ext == "DNG" {
                    let file = root.appendingPathComponent(name)
                    try Data(repeating: UInt8(i + 20), count: 123).write(to: file)
                    card.fixture[name] = file
                }
            }
        }
        let choices = (0..<2).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        service.choices = choices
        service.shortlist = true
        service.onStatus = { [service] id in
            if id == service.jobs.first {
                return PhotoStatus(stage: .ranked, choices: choices, shortlist: true, directed: true)
            }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result-2.jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 8), directed: true, edition: 2)
        }
        return card
    }

    // Transaction failure is injected only into a disposable test database.
    private func syntheticSQL(_ sql: String) throws {
        let folder = root.appendingPathComponent(service.userID.uuidString.lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        try #require(sqlite3_open(folder.appendingPathComponent("imports.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test func finalSelectionUpgradesAtomicallySurvivesRestartAndNeedsActualReceipts() async throws {
        defer { service.onStatus = nil; clean() }
        let old = "usb|fixture|DCIM|old.ARW|123|1"
        try syntheticSQL("CREATE TABLE seen (id TEXT PRIMARY KEY); INSERT INTO seen VALUES ('\(old)');")
        let db = try history()
        #expect(try await db.processed() == [old])
        let card = try selectionCard()
        let capture = try importer()
        capture.requireSelection = true
        _ = try await capture.run(source: card, copyOnly: true) { _ in }
        let batch = try #require(try await db.selectionBatches().first)
        #expect(batch.protected && !batch.locked)
        #expect(try await db.pending().first?.part?.autoSaveTenths == 0)
        #expect(try await db.cameraReview(batch.id).items.allSatisfy { !$0.canChoose })
        let first = service.choices[0].job, second = service.choices[1].job
        await #expect(throws: CameraSelection.Failure.self) {
            try await db.request(first, choice: .keep, batch: batch.id)
        }
        service.decisions[first] = .keep
        _ = try await importer().run(source: nil) { _ in }
        #expect(library.saved.isEmpty && service.receipts.isEmpty)
        #expect(try await db.suggestions().isEmpty)
        #expect(try await !db.receiveRemoteChoice(second, choice: .dismiss))
        let current = try await db.cameraReview(batch.id)
        try #require(current.items.map(\.state) == [.choose, .choose, .originalOnly])
        let a = current.items[0], b = current.items[1], c = current.items[2]
        #expect(throws: CameraSelection.Failure.self) { try current.proposal([a.id: .save, b.id: .save]) }
        #expect(throws: CameraSelection.Failure.self) { try current.proposal([a.id: .save, b.id: .save, c.id: .save]) }
        let proposal = try current.proposal([a.id: .save, b.id: .save, c.id: .reject])
        let conflict = try current.proposal([a.id: .reject, b.id: .save, c.id: .reject])
        let wrong = try ImportHistory(root: root, owner: UUID())
        await #expect(throws: CameraSelection.Failure.self) { try await wrong.lockSelection(proposal) }
        let invalid = CameraSelection(owner: service.userID, batch: batch.id, entries: proposal.entries.reversed())
        await #expect(throws: CameraSelection.Failure.self) { try await db.lockSelection(invalid) }
        let edit = try #require(a.editURL)
        let bytes = try Data(contentsOf: edit)
        try Data(repeating: 3, count: bytes.count).write(to: edit)
        await #expect(throws: CameraSelection.Failure.self) { try await db.lockSelection(proposal) }
        try bytes.write(to: edit)
        try syntheticSQL("""
            CREATE TRIGGER stop_second BEFORE INSERT ON review_choices
            WHEN NEW.id='\(second.uuidString.lowercased())' BEGIN SELECT RAISE(ABORT,'synthetic crash'); END;
            """)
        await #expect(throws: ImportHistory.HistoryError.self) { try await db.lockSelection(proposal) }
        let restarted = try history()
        #expect(try await restarted.selection(batch.id) == nil)
        #expect(try await restarted.pendingReviews().isEmpty)
        #expect(try await restarted.cameraReview(batch.id).items.allSatisfy { $0.choice == nil })
        try syntheticSQL("DROP TRIGGER stop_second")
        try await restarted.lockSelection(proposal)
        try await history().lockSelection(proposal)
        #expect(try await db.pendingReviews().map(\.id) == [first, second])
        await #expect(throws: CameraSelection.Failure.self) { try await db.lockSelection(conflict) }
        #expect(try await db.selection(batch.id) == proposal)
        #expect(try await wrong.selection(batch.id) == nil)
        #expect(library.saved.isEmpty)
        let after = try await db.cameraReview(batch.id)
        #expect(after.items.map(\.state) == [.waiting, .waiting, .rejected])
        // A different cached file after locking cannot be exported.
        try Data(repeating: 4, count: bytes.count).write(to: edit)
        let stale = root.appendingPathComponent(edit.lastPathComponent)
        await #expect(throws: CameraSelection.Failure.self) { try await db.markWriting(first, writing: true, snapshot: stale) }
        try bytes.write(to: edit)

        service.offline = true
        library.onSave = { url in
            guard url.lastPathComponent == edit.lastPathComponent else { throw SaveError.denied }
            #expect(url != edit)
            // The application cache may change while PhotoKit is reading.
            try Data(repeating: 8, count: bytes.count).write(to: edit)
            let intact = try Data(contentsOf: url) == bytes
            #expect(intact)
        }
        let resume = ImportModel(service: service, library: library, root: root)
        defer { resume.stop() }
        await resume.resumeSaved()
        #expect(library.saved.count == 1 && library.saved.first?.lastPathComponent == edit.lastPathComponent)
        #expect(try await db.cameraReview(batch.id).items.map(\.state) == [.saved, .waiting, .rejected])
        #expect(try await db.reviewRequest(first)?.synced == false)
        let interrupted = root.appendingPathComponent(try #require(b.editURL).lastPathComponent)
        try await db.markWriting(second, writing: true, snapshot: interrupted)
        let cold = ImportModel(service: service, library: library, root: root)
        defer { cold.stop() }
        library.onSave = nil
        await cold.resumeSaved()
        #expect(try await db.cameraReview(batch.id).items.map(\.state) == [.saved, .checkPhotos, .rejected])
        let waiting = try #require(cold.suggestions.first { $0.id == second })
        await cold.verifyInterruptedKeep(waiting)
        service.offline = false
        await cold.resumeSaved()
        try await until { !cold.reviewsPending }
        try await history().lockSelection(proposal)
        let final = try await history().cameraReview(batch.id)
        #expect(final.items.map(\.state) == [.saved, .manualCheck, .rejected])
        #expect(final.items[0].frame.exported != nil && final.items[1].frame.exported == nil)
        #expect(!service.receipts.contains(second))
        #expect(try await db.reviewRequest(second)?.manualHold == true)
        let heldEdit = try #require(final.items[1].editURL)
        #expect(FileManager.default.fileExists(atPath: heldEdit.path))
        #expect(library.saved.count == 1 && service.dismissals.isEmpty)
        #expect(final.items.allSatisfy { $0.frame.local != nil })
        #expect(try await db.processed().contains(old))
    }

    @Test func finalSelectionDeclinedChildrenStillNeedDecisionsAndNeverSendDismissals() async throws {
        defer { service.onStatus = nil; clean() }
        let db = try history()
        let card = try selectionCard()
        let capture = try importer()
        capture.requireSelection = true
        _ = try await capture.run(source: card, copyOnly: true) { _ in }
        let batch = try #require(try await db.selectionBatches().first)
        service.onStatus = { [service] id in
            if id == service.jobs.first {
                return PhotoStatus(stage: .ranked, choices: service.choices, shortlist: true, directed: true)
            }
            return PhotoStatus(stage: .rejected)
        }
        _ = try await importer().run(source: nil) { _ in }
        let review = try await db.cameraReview(batch.id)
        #expect(!review.locked && review.expected == 3)
        try #require(review.items.allSatisfy { $0.state == .originalOnly && $0.choice == nil })
        #expect(review.items.compactMap(\.frame.edit).count == 2)
        #expect(review.items.allSatisfy { $0.previewURL?.pathExtension == "jpg" })
        let rejectAll = try review.proposal(Dictionary(uniqueKeysWithValues: review.items.map { ($0.id, .reject) }))
        try await db.lockSelection(rejectAll)
        let restarted = try history()
        try await restarted.lockSelection(rejectAll)
        let final = try await restarted.cameraReview(batch.id)
        #expect(final.locked && final.items.count == 3)
        #expect(final.items.allSatisfy { $0.state == .rejected && $0.frame.local != nil && $0.frame.exported == nil })
        #expect(try await restarted.pendingReviews().isEmpty)
        #expect(library.saved.isEmpty && service.dismissals.isEmpty && service.receipts.isEmpty)
    }

    @Test func finalSelectionLocalKeepsFinishBeforeTheFirstNetworkAcknowledgement() async throws {
        defer { service.onStatus = nil; service.beforeChoice = nil; clean() }
        let db = try history()
        let card = try selectionCard()
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.setRequireCameraSelection(false); model.stop() }
        model.setRequireCameraSelection(true)
        model.read(.camera, source: card)
        try await until { !model.isRunning && !model.selectionBatches.isEmpty }
        let batch = try #require(model.selectionBatches.first)
        let review = try await model.reviewCameraBatch(batch)
        let plan = try review.proposal(Dictionary(uniqueKeysWithValues: review.items.map {
            ($0.id, $0.state == .originalOnly ? .reject : .save)
        }))
        var attempts = [Int]()
        service.beforeChoice = { [library] in attempts.append(library.saved.count) }
        try await model.lockCameraSelection(plan)
        try await until { !model.reviewsPending }
        #expect(attempts == [2, 2])
        #expect(library.saved.count == 2)
        #expect(try await db.cameraReview(batch.id).items.map(\.state) == [.saved, .saved, .rejected])
        // Uncertain local journal state never promotes a new keep to saved.
        let first = try #require(review.items.first?.frame.edit)
        try syntheticSQL("DELETE FROM review_choices WHERE id='\(first.uuidString.lowercased())'")
        try await history().lockSelection(plan)
        #expect(try await db.cameraReview(batch.id).items.map(\.state) == [.unavailable, .saved, .rejected])
        await model.syncReviews(pull: false)
        #expect(library.saved.count == 2)
    }

    @Test func finalSelectionBlocksLostAndCorruptRAWsUntilVerifiedRenamedRecoveries() async throws {
        defer { service.onStatus = nil; service.beforeChoice = nil; clean() }
        let db = try history()
        let card = try selectionCard()
        let capture = try importer()
        capture.requireSelection = true
        _ = try await capture.run(source: card, copyOnly: true) { _ in }
        _ = try await importer().run(source: nil) { _ in }
        let batch = try #require(try await db.selectionBatches().first)
        let review = try await db.cameraReview(batch.id)
        let plan = try review.proposal(Dictionary(uniqueKeysWithValues: review.items.map {
            ($0.id, $0.state == .originalOnly ? .reject : .save)
        }))
        try await db.lockSelection(plan)
        let missing = try #require(review.items[0].frame.local)
        let corrupt = try #require(review.items[1].frame.local)
        try FileManager.default.moveItem(at: missing, to: root.appendingPathComponent("interrupted"))
        let damage = Data(repeating: 7, count: Int(review.items[1].frame.bytes))
        try damage.write(to: corrupt)
        let restart = ImportModel(service: service, library: library, root: root)
        defer { restart.stop() }
        var requests = 0
        service.beforeChoice = { requests += 1 }
        await restart.resumeSaved()
        await restart.syncReviews(pull: false)
        #expect(try await db.cameraReview(batch.id).items.map(\.state) == [.recover, .recover, .rejected])
        #expect(library.saved.isEmpty && requests == 0 && service.receipts.isEmpty)
        #expect(try await db.pendingReviews().map(\.state) == [.queued, .queued])
        for i in 0..<2 {
            let name = "renamed\(i).DNG"
            card.files = [CameraFile(id: "usb|fixture|DCIM|\(name)|123|22", name: name, folder: "DCIM",
                                     byteCount: 123, capturedAt: nil)]
            card.fixture[name] = card.fixture["frame\(i).DNG"]
            restart.read(.camera, source: card)
            try await until { !restart.isRunning }
            await restart.resumeSaved()
            #expect(restart.copy.recovered == 1 && restart.copy.copied == 0)
            #expect(library.saved.count == i + 1 && requests == i + 1 && service.receipts.count == i + 1)
        }
        try await history().lockSelection(plan)
        await restart.resumeSaved()
        #expect(try await db.cameraReview(batch.id).items.map(\.state) == [.saved, .saved, .rejected])
        #expect(try await db.pendingReviews().isEmpty)
        #expect(library.saved.count == 2 && requests == 2 && Set(service.receipts).count == 2)
        #expect(try Data(contentsOf: corrupt) == damage)
    }

    @Test(arguments: [false, true])
    func finalSelectionNonDirectedReviewMustNeverAcknowledgeSave(directedRank: Bool) async throws {
        defer { service.onStatus = nil; clean() }
        let db = try history()
        let card = try selectionCard()
        let capture = try importer()
        capture.requireSelection = true
        _ = try await capture.run(source: card, copyOnly: true) { _ in }
        let batch = try #require(try await db.selectionBatches().first)
        service.onStatus = { [service] id in
            if id == service.jobs.first {
                return PhotoStatus(stage: .ranked, choices: service.choices, shortlist: true, directed: directedRank)
            }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 8), directed: false)
        }
        await #expect(throws: CameraSelection.Failure.self) {
            _ = try await importer().run(source: nil) { _ in }
        }
        #expect(service.receipts.isEmpty && library.saved.isEmpty && !service.events.contains("available"))
        #expect(try await db.selection(batch.id) == nil)
        #expect(try await db.cameraReview(batch.id).items.allSatisfy { !$0.canChoose && $0.frame.local != nil })
    }

    @Test(arguments: [false, true])
    func finalSelectionRequiresTheDownloadedEditionAfterRepollAndRestart(restart: Bool) async throws {
        defer { service.onStatus = nil; service.onDownload = nil; clean() }
        let db = try history()
        let card = try selectionCard()
        let capture = try importer()
        capture.requireSelection = true
        _ = try await capture.run(source: card, copyOnly: true) { _ in }
        let batch = try #require(try await db.selectionBatches().first)
        var edition = 1
        var paths = [String]()
        var pause = restart
        service.onStatus = { [service] id in
            if id == service.jobs.first {
                return PhotoStatus(stage: .ranked, choices: [service.choices[0]], shortlist: true, directed: true)
            }
            if pause && edition == 2 { pause = false; throw CancellationError() }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result-\(edition).jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 8), directed: true, edition: edition)
        }
        service.onDownload = { [service] path in
            paths.append(path)
            service.shortlist = path.hasSuffix("result-2.jpg")
            edition = 2
        }
        func run() async throws {
            let pipeline = CameraImport(service: service, destination: library, history: try history(),
                                        pollInterval: .zero, recoverJobFailures: true)
            _ = try await pipeline.run(source: nil) { _ in }
        }
        if restart {
            await #expect(throws: CancellationError.self) { try await run() }
            #expect(try await db.selection(batch.id) == nil)
        }
        try await run()
        let review = try await db.cameraReview(batch.id)
        let item = try #require(review.items.first)
        let image = try #require(item.editURL)
        let correct = try #require(Bundle.main.url(forResource: "Peaks", withExtension: "jpg"))
        #expect(paths.map { String($0.split(separator: "/").last ?? "") } == ["result-1.jpg", "result-2.jpg"])
        #expect(item.frame.edition == 2 && item.state == .choose)
        let expected = try Data(contentsOf: correct)
        let offered = try Data(contentsOf: image)
        let identical = expected == offered
        #expect(identical)
        #expect(service.receipts.isEmpty && library.saved.isEmpty)
    }

    @Test func finalSelectionEntryPointProtectsRejectionsAndRenamedRestart() async throws {
        defer { service.onStatus = nil; clean() }
        let db = try history()
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.setRequireCameraSelection(false); model.stop() }
        model.setRequireCameraSelection(true)
        let other = ImportModel(service: Server(), library: library, root: root)
        #expect(!other.requireCameraSelection)
        let card = try selectionCard()
        model.read(.camera, source: card)
        try await until { !model.isRunning && !model.selectionBatches.isEmpty }
        let batch = try #require(model.selectionBatches.first)
        let current = try await model.reviewCameraBatch(batch)
        try #require(current.items.map(\.state) == [.choose, .choose, .originalOnly])
        let a = current.items[0], b = current.items[1], c = current.items[2]
        let plan = try current.proposal([a.id: .save, b.id: .reject, c.id: .reject])
        #expect(model.suggestions.isEmpty && library.saved.isEmpty)
        #expect(model.reviewStatus.text == "2 edited · Review required")
        await #expect(throws: CameraSelection.Failure.self) { try await other.lockCameraSelection(plan) }
        service.dropReceipt = true
        try await model.lockCameraSelection(plan)
        try await until { !service.receipts.isEmpty && model.reviewError != nil }
        #expect(library.saved.count == 1 && model.reviewsPending)
        #expect(model.reviewStatus.text == "1 saved · Selection locked")
        #expect(model.lastReceipt?.suggestions == 0)
        let outcomes = try await db.cameraReview(batch.id).items
        #expect(outcomes.map(\.state) == [.saved, .rejected, .rejected])
        #expect(outcomes[0].needsSync && !outcomes[0].originalPreview)
        #expect(outcomes[0].previewURL?.lastPathComponent == a.frame.edit?.uuidString.lowercased().appending(".jpg"))
        let declined = try #require(b.frame.edit)
        await #expect(throws: CameraSelection.Failure.self) {
            try await model.photoChoice(owner: service.userID, job: declined, choice: "keep", batch: batch.id)
        }
        #expect(try await !db.receiveRemoteChoice(declined, choice: .keep))
        let declinedURL = try #require(b.editURL)
        #expect(FileManager.default.fileExists(atPath: declinedURL.path))
        let missing = try #require(c.frame.local)
        try FileManager.default.moveItem(at: missing, to: root.appendingPathComponent("aside"))
        let next = ImportModel(service: service, library: library, root: root)
        defer { next.stop() }
        service.dropReceipt = false
        await next.resumeSaved()
        #expect(try await next.reviewCameraBatch(batch).items[2].state == .recover)
        card.files = [CameraFile(id: "usb|fixture|DCIM|renamed.DNG|123|10", name: "renamed.DNG",
                                 folder: "DCIM", byteCount: 123, capturedAt: nil)]
        card.fixture["renamed.DNG"] = card.fixture["frame2.DNG"]
        next.read(.camera, source: card)
        try await until { !next.isRunning }
        #expect(next.copy.recovered == 1 && next.copy.copied == 0)
        try await next.lockCameraSelection(plan)
        try await until { !next.reviewsPending }
        #expect(try await next.reviewCameraBatch(batch).items.map(\.state) == [.saved, .rejected, .rejected])
        #expect(try await !next.reviewCameraBatch(batch).items[0].needsSync)
        #expect(try await db.selection(batch.id) == plan)
        #expect(try await db.pendingReviews().isEmpty)
        #expect(library.saved.count == 1 && service.dismissals.isEmpty && next.selectionBatches.count == 1)
    }

    @Test func cameraSelectionCoversOmissionsRestartPartialSaveAndRenamedReplug() async throws {
        defer { clean() }
        let db = try history()
        let card = try selectionCard()
        defer { service.onStatus = nil }
        let copied = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(copied.copied == 3 && copied.safeToUnplug)
        let batch = try #require(try await db.archive().batches.first?.id)
        let before = try await db.cameraInventory(batch)
        #expect(before.complete && before.frames.allSatisfy { $0.curation == .pending })
        #if DEBUG
        let catalog = UUID()
        let request = CameraInventory.CandidateRequest(owner: db.owner, batch: batch, catalog: catalog,
            frames: before.frames.prefix(2).map { .init(parent: $0.parent, slot: $0.slot) })
        let proposal = try #require(before.candidateCost(request, catalog: catalog, throughput: .init(), route: 0))
        #expect(proposal.uploadBytes == 246 && proposal.originals == 2 && proposal.seconds == nil)
        #endif
        _ = try await importer().run(source: nil) { _ in }
        let current = try await history().cameraInventory(batch)
        #expect(current.complete && current.frames.map(\.curation) == [.selected, .selected, .omitted])
        #if DEBUG
        #expect(current.candidateCost(request, catalog: catalog, throughput: .init(), route: 0) == nil)
        #endif
        #expect(current.frames.compactMap(\.edition) == [2, 2] && service.rawPaths.count == 2)
        let a = current.frames[0], b = current.frames[1], omitted = current.frames[2]
        let trial = CameraSelectionTrial(db: db)
        let plan: [String: CameraSelectionTrial.Choice] = [a.source: .keep, b.source: .keep, omitted.source: .reject]
        let other = CameraSelectionTrial(db: try ImportHistory(root: root, owner: UUID()))
        await #expect(throws: CameraSelectionTrial.Failure.self) { try await other.commit(current, choices: plan) }
        await #expect(throws: CameraSelectionTrial.Failure.self) { try await trial.commit(before, choices: plan) }
        await #expect(throws: CameraSelectionTrial.Failure.self) {
            try await trial.commit(current, choices: [a.source: .keep, b.source: .keep])
        }
        await #expect(throws: CameraSelectionTrial.Failure.self) {
            try await trial.commit(current, choices: plan, interrupt: true)
        }
        #expect(try await trial.outcomes(batch).values.allSatisfy { $0 == .unlocked })
        try await trial.commit(current, choices: plan)
        let replay = CameraSelectionTrial(db: try history())
        try await replay.commit(current, choices: plan)
        let conflict = plan.merging([a.source: .reject]) { _, next in next }
        await #expect(throws: CameraSelectionTrial.Failure.self) { try await replay.commit(current, choices: conflict) }
        #expect(try await replay.outcomes(batch) == [a.source: .waitingForSave, b.source: .waitingForSave, omitted.source: .rejected])

        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        await model.resumeSaved()
        let first = try #require(model.suggestions.first { $0.id == a.edit })
        let second = try #require(model.suggestions.first { $0.id == b.edit })
        service.offline = true
        try await db.request(first.id, choice: .keep)
        await model.syncReviews(pull: false)
        library.fail = true
        try await db.request(second.id, choice: .keep)
        await model.syncReviews(pull: false)
        #expect(try await db.reviewRequest(second.id)?.state == .queued)
        let partial = try await replay.outcomes(batch)
        #expect(partial[a.source] == .saved && partial[b.source] == .waitingForSave)
        try await replay.commit(current, choices: plan) // Lost reply after one export.
        #expect(library.saved.count == 1 && service.receipts.isEmpty)
        #expect(try rawFiles().count == 3)
        try await db.markWriting(second.id, writing: true) // Death after entering PhotoKit.
        // A renamed replug can repair both RAWs without turning a writing
        // marker into a receipt, clearing a confirmed receipt or resaving.
        let priorReceipt = try #require(try await db.cameraInventory(batch).frames[0].exported)
        for frame in [a, b] {
            let url = try #require(frame.local)
            try Data(repeating: 71, count: 123).write(to: url)
        }
        let recovered = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(recovered.recovered == 2 && recovered.total == 0)
        let repaired = try await db.cameraInventory(batch)
        #expect(repaired.frames[0].exported == priorReceipt && repaired.frames[1].exported == nil)
        #expect(try await db.reviewRequest(second.id)?.state == .writing)
        #expect(try await replay.outcomes(batch) == partial)
        let restart = ImportModel(service: service, library: library, root: root)
        defer { restart.stop() }
        library.fail = false
        await restart.resumeSaved()
        let interrupted = try #require(restart.suggestions.first { $0.id == second.id })
        #expect(interrupted.pending?.state == .writing)
        await restart.verifyInterruptedKeep(interrupted)
        #expect(try await replay.outcomes(batch) == partial)
        #expect(library.saved.count == 1)
        service.offline = false
        await restart.resumeSaved()
        try await until { !restart.reviewsPending }
        #expect(try await db.pendingReviews().isEmpty)
        #expect(try await replay.outcomes(batch) == partial)

        let copy = try #require(omitted.local)
        let alias = CameraFile(id: "usb|fixture|DCIM|renamed.DNG|123|10", name: "renamed.DNG", folder: "DCIM",
                               byteCount: 123, capturedAt: nil)
        card.files = [alias]
        card.fixture[alias.name] = copy
        let digest = try await card.rawDigest(alias)
        let replug = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(replug.copied == 0 && replug.knownShots == 1)
        #expect(try await replay.reconnect(digest) == .rejected)
        #expect(try await other.reconnect(digest) == .recovery)
        #expect(try rawFiles().count == 3)
        // Same-size damage must block even a previously committed reject.
        try Data(repeating: 99, count: 123).write(to: copy)
        #expect(try await replay.reconnect(digest) == .recovery)
    }

    @Test func skippingAnInterruptedCopyOnlyRemembersTheOriginalsActuallyHeld() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        card.truncate = "winner.DNG"
        await #expect(throws: USBError.self) {
            try await importer().run(source: card, copyOnly: true) { _ in }
        }
        let job = try #require(try await db.pending().first)
        #expect(await db.staged(job, 0) != nil && job.copying == true)
        #expect(await db.staged(job, 1) == nil)
        _ = try await importer().run(source: nil, recovery: .skip, recoveryJob: job.id) { _ in }
        #expect(try await db.processed() == Set(job.shots[0].ids))
        card.truncate = nil
        let resumed = try await importer().run(source: card, copyOnly: true) { _ in }
        #expect(resumed.copied == 1 && resumed.knownShots == 1 && resumed.safeToUnplug)
        #expect(card.downloads == ["first.ARW", "winner.DNG", "winner.DNG"])
        #expect(try rawFiles().count == 2)
    }

    @Test func skippingOneEditDoesNotChangeAnOmittedSiblingOrAuthorizeAStaleExport() async throws {
        defer { clean() }
        let db = try history()
        _ = try await importer().run(source: Card(), copyOnly: true) { _ in }
        let parent = try #require(try await db.pending().first)
        let batch = try #require(parent.batch)
        let candidate = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        let children = try await db.rank(parent, choices: [candidate], shortlist: true)
        let child = try #require(children.first)
        try await db.remove(child, discarded: true, rememberCopied: true)
        var stale = child
        stale.saved = true
        stale.savedAt = Date()
        let delivered = stale
        await #expect(throws: ImportHistory.HistoryError.self) { try await db.checkpointExport(delivered, index: 0) }
        let inventory = try await history().cameraInventory(batch)
        #expect(inventory.frames.map(\.curation) == [.omitted, .skipped])
        #expect(inventory.frames.allSatisfy { $0.local != nil && $0.exported == nil })
        #expect(try await db.pending().isEmpty)
    }

    @Test func emptyRankingRetainsEveryOriginalWithoutUploadingOne() async throws {
        defer { clean() }
        service.steps = [.ranked]
        let card = Card()
        let result = try await importer().run(source: card) { _ in }
        #expect(result.reviewed == 2 && result.picked == 0 && result.pending == 0)
        #expect(try rawFiles().count == 2)
        #expect(service.rawPaths.isEmpty && service.receipts.isEmpty)
        #expect(try await history().processed() == Set(card.files.map(\.id)))
    }

    @Test func cancellationAfterRemoteRankingDoesNotStartAnEditOrAcknowledgeTheParent() async throws {
        defer { clean() }
        let db = try history()
        let shots = Shot.unprocessed(Card().files, excluding: [])
        try await db.enqueue([PhotoJob(shots: shots, started: true)])
        service.choices = [PhotoChoice(pick: 1, score: 9, auto: true, job: UUID())]
        service.steps = [.ranked]
        let result = try await importer().run(source: nil, recovery: .cancel) { _ in }
        #expect(service.events == ["status"])
        #expect(result.skipped == shots.count && result.picked == 0)
        #expect(try await db.pending().isEmpty)
    }

    @Test func optionalKeepSurvivesOfflineAndFailedChildSaveWithoutRepeatingRAW() async throws {
        defer { clean() }
        let card = Card()
        let optional = PhotoChoice(pick: 1, score: 8, auto: false, job: UUID())
        service.choices = [optional]
        service.steps = [.ranked, .childReady, .childReady]
        _ = try await importer().run(source: card) { _ in }
        #expect(service.rawPaths.isEmpty && service.receipts.isEmpty)
        let db = try history()
        let suggestions = try await db.suggestions()
        let suggestion = try #require(suggestions.first)
        service.offline = true
        try await db.decide(suggestion.id, keep: true)
        await #expect(throws: URLError.self) { try await importer().run(source: nil) { _ in } }
        #expect(try await db.suggestions().isEmpty)
        let pending = try await db.pending()
        let child = try #require(pending.first)
        #expect(child.id == optional.job && child.selection?.choice == optional)
        #expect(child.selection?.parent == service.jobs.first)
        #expect(child.shots.map(\.original.name) == ["winner.DNG"])

        service.offline = false
        library.fail = true
        await #expect(throws: SaveError.self) { try await importer().run(source: nil) { _ in } }
        #expect(service.receipts.isEmpty)
        #expect(try await db.pending().first?.saved == false)
        library.fail = false
        _ = try await importer().run(source: nil) { _ in }
        #expect(service.jobs.count == 1 && service.previews == [0, 1])
        #expect(service.events.filter { $0.hasPrefix("keep") } == ["keep1", "keep1"])
        #expect(card.downloads == ["first.ARW", "winner.DNG"])
        #expect(service.rawPaths == ["\(service.userID)/\(optional.job)/raw/0.dng".lowercased()])
        #expect(library.dates == [Date(timeIntervalSince1970: 9)])
        #expect(service.receipts == [optional.job])
        #expect(try await db.pending().isEmpty)
    }

    @Test func unexpectedChildReceiptKeepsCheckpointAndRetriesOnlyConfirmation() async throws {
        defer { clean() }
        let keeper = PhotoChoice(pick: 1, score: 9, auto: true, job: UUID())
        service.choices = [keeper]
        service.steps = [.ranked, .childReady, .childReady]
        service.receiptStage = .failed
        await #expect(throws: PhotoServiceError.self) { try await importer().run(source: Card()) { _ in } }
        let pending = try await history().pending()
        #expect(pending.map(\.id) == [keeper.job] && pending.first?.saved == true)
        service.receiptStage = .saved
        _ = try await importer().run(source: nil) { _ in }
        #expect(service.events.suffix(2) == ["status", "saved"])
        #expect(service.receipts == [keeper.job, keeper.job])
        #expect(library.dates.count == 1)
        #expect(try await history().pending().isEmpty)
    }

    @Test func offlineQueueRestoresPreviewsAndFinalistWithoutCamera() async throws {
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
        let result = try await importer().run(source: nil) { _ in }
        #expect(result.picked == 1 && result.copied == 2)
        #expect(service.jobs == [queued[0].id, queued[0].id])
        #expect(service.previews == [0, 1])
        #expect(card.downloads == ["first.ARW", "winner.DNG"])
        #expect(card.disconnects == 1)
        #expect(library.dates == [Date(timeIntervalSince1970: 9)])
    }

    @Test func truncatedCopyNeverGrantsUnplugAndReconnectOnlyReadsMissingOriginal() async throws {
        defer { clean() }
        let card = Card()
        card.truncate = "winner.DNG"
        var events = [ImportProgress]()
        await #expect(throws: USBError.self) {
            try await importer().run(source: card) { events.append($0) }
        }
        #expect(!events.contains { $0.safeToUnplug || $0.canBackground })
        #expect(events.last?.copied == 1)
        let trace = try await history().diagnostics()
        #expect(trace.contains { $0.stage == .copy && $0.local && $0.code == .missing })
        #expect(!String(decoding: try JSONEncoder().encode(trace), as: UTF8.self).contains("winner"))
        #expect(service.events.isEmpty)
        let db = try history()
        let first = try #require(try await db.pending().first)
        #expect(await db.staged(first, 0) != nil)
        #expect(await db.staged(first, 1) == nil)
        await #expect(throws: ImportFailure.self) { try await importer().run(source: nil) { _ in } }
        card.truncate = nil
        card.files.reverse()
        let result = try await importer().run(source: card) { _ in }
        #expect(result.safeToUnplug && result.picked == 1)
        #expect(card.downloads == ["first.ARW", "winner.DNG", "winner.DNG"])
        #expect(await db.staged(first, 0) != nil)
        #expect(await db.staged(first, 1) != nil)
    }

    @Test func previewFallbackWaitsForNextReadAndMustFinishBeforeUnplug() async throws {
        defer { clean() }
        let card = Card()
        card.failPreview = "winner.JPG"
        var events = [ImportProgress]()
        await #expect(throws: USBError.self) {
            try await importer().run(source: card) { events.append($0) }
        }
        // The synthetic RAW bytes need JPEG fallbacks. Both RAWs must be on
        // the phone before the first fallback request, with no overlap on USB.
        #expect(card.reads == ["first.ARW", "winner.DNG", "first.JPG", "winner.JPG"])
        #expect(events.last?.copied == 2)
        #expect(!events.contains { $0.safeToUnplug || $0.canBackground })
        #expect(service.events.isEmpty)
        card.failPreview = nil
        let result = try await importer().run(source: card) { _ in }
        #expect(result.safeToUnplug && result.picked == 1)
        #expect(card.reads.suffix(2) == ["winner.JPG", "winner.JPG"])
        #expect(card.downloads.count == 2)
        #expect(result.timing.bytes == result.timing.previewBytes && result.timing.bytes > 0)
        #expect(result.timing.elapsed >= result.timing.read)
        #expect(result.timing.speed != nil)
    }

    @Test func laterBurstsAreCopiedAndSubmittedBeforeFirstRanking() async throws {
        defer { clean() }
        let card = Card()
        card.files += [file("later.DNG", 2), file("later.JPG", 2)]
        service.onBegin = {
            #expect(card.downloads == ["first.ARW", "winner.DNG", "later.DNG"])
            #expect(card.disconnects == 1)
        }
        service.steps = [.rejected, .rejected]
        let result = try await importer().run(source: card) { _ in }
        #expect(service.events == ["begin", "begin", "preview0", "preview1", "preview0", "status", "status"])
        #expect(result.copied == 3 && result.reviewed == 3)
        #expect(result.timing.bytes - result.timing.previewBytes == 3 * 123)
        #expect(result.timing.read > 0 && result.timing.staging > 0 && result.timing.preview > 0)
        #expect(service.rawPaths.isEmpty)
    }

    @Test func backgroundWakeRestoresStagedWorkWithoutBrowsingTheCamera() async throws {
        defer { clean() }
        let card = Card()
        service.offline = true
        await #expect(throws: URLError.self) { try await importer().run(source: card) { _ in } }
        service.offline = false
        service.steps = [.rejected]
        let model = ImportModel(service: service, root: root)
        service.onBegin = { [weak model] in
            #expect(model?.progress.safeToUnplug == true)
            #expect(model?.pauseCameraIfNeeded() == false)
        }
        await model.finishSavedWork()
        #expect(model.progress.stage == .finished)
        #expect(model.error == nil && !model.isRunning)
        #expect(model.progress.sourceName == "Saved queue")
        #expect(model.activity.source == nil)
        #expect(try await history().pending().isEmpty)
        await model.finishSavedWork()
        #expect(service.previews == [0, 1] && card.disconnects == 1)
    }

    @Test func cancellingDisplayedEditNeverCancelsAnotherSubmittedBurst() async throws {
        defer { clean() }
        let db = try history()
        let shots = Shot.unprocessed(Card().files, excluding: [])
        let other = PhotoJob(shots: [shots[0]], started: true)
        let target = PhotoJob(shots: [shots[1]], started: true)
        try await db.enqueue([other, target])
        service.steps = [.failed, .rejected]
        let result = try await importer().run(source: nil, recovery: .cancel, recoveryJob: target.id) { _ in }
        #expect(service.cancelled == [target.id])
        #expect(result.skipped == 1 && result.reviewed == 2)
        #expect(try await db.processed() == Set(other.ids))
    }

    @Test func sequentialDrainsOnlyEstimateThisRunsMissingObjects() async throws {
        defer { clean() }
        let pipeline = try importer()
        let db = try history()
        let card = Card()
        card.files = [file("old.ARW", 8), file("old.JPG", 8), file("older.ARW", 7), file("older.JPG", 7)]
        _ = try await importer().run(source: card, copyOnly: true) { _ in }
        service.steps = [.rejected]
        let first = try await pipeline.run(source: nil) { _ in }
        #expect(first.usage.confirmed.bytes > 0 && first.remainingUploadBytes == 0)

        // Reuse the service and pipeline as ImportModel's drain loop does.
        // Storage already received the first preview for the new burst.
        _ = try await importer().run(source: Card(), copyOnly: true) { _ in }
        var pending = try #require(try await db.pending().first)
        pending.started = true
        try await db.store(pending)
        let url = db.directory.appendingPathComponent(pending.id.uuidString.lowercased()).appendingPathComponent("1.jpg")
        let size = try #require(PhotoTrace.size(url))
        #expect(first.usage.confirmed.bytes > size + 123)
        service.steps = [.previews, .needRaw, .received, .ready]
        var amounts: [Int64] = []
        let second = try await pipeline.run(source: nil) { progress in
            if let remaining = progress.remainingUploadBytes, remaining > 0, amounts.last != remaining {
                amounts.append(remaining)
            }
        }
        #expect(service.previews == [0, 1, 1])
        #expect(amounts == [size, 123])
        #expect(second.usage.previewUploaded == size && second.usage.rawUploaded == 123)
        #expect(second.plannedPreviewBytes == size && second.plannedRAWBytes == 123)
        #expect(second.usage.confirmed.bytes == size + 123 && second.remainingUploadBytes == 0)
        #expect(service.usage.confirmed.bytes == first.usage.confirmed.bytes + size + 123)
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

    @Test func selectedRawRetryChecksTheNewLimitBeforeLookingForItsStagedFile() async throws {
        defer { clean() }
        let db = try history()
        let limit: Int64 = 128 * 1024 * 1024
        service.onStatus = { [service] id in
            PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(id)/raw/0.dng".lowercased())
        }
        defer { service.onStatus = nil }
        for size in [52_428_801, limit, limit + 1] {
            let choice = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
            let file = CameraFile(id: UUID().uuidString, name: "sample.dng", folder: "sample",
                                  byteCount: size, capturedAt: nil)
            let job = PhotoJob(id: choice.job, shots: [Shot(original: file, companion: nil)], started: true,
                               selection: RankedFrame(parent: UUID(), rank: 1, choice: choice), batch: UUID())
            try await db.enqueue([job])
            let engine = try importer()
            await #expect(throws: (any Error).self) {
                try await engine.run(source: nil, recovery: .retry, recoveryJob: job.id) { _ in }
            }
            let originals = try await db.diagnostics().filter { $0.job == job.id && $0.stage == .original }
            #expect(originals.map(\.code) == [size > limit ? .oversized : .missing])
            #expect(originals.first?.bytes == size && originals.first?.http == nil)
            try await db.record(job.ids)
        }
        #expect(service.rawPaths.isEmpty)
    }

    @Test func retryCanStopBeforeOriginalUploadWithoutAWorkerRetry() async throws {
        defer { clean() }
        let db = try history()
        for size: Int64 in [52_428_801, 123] {
            let second = CameraFile(id: "synthetic", name: "sample.dng", folder: "sample",
                                    byteCount: size, capturedAt: nil)
            let job = PhotoJob(shots: [Shot(original: file("one.arw", 0), companion: nil),
                                       Shot(original: second, companion: nil)], started: true, batch: UUID())
            try await db.enqueue([job])
            service.steps = [.needRaw]
            let engine = try importer()
            await #expect(throws: (any Error).self) {
                try await engine.run(source: nil, recovery: .retry, recoveryJob: job.id) { _ in }
            }
            let trace = try await db.diagnostics().filter { $0.job == job.id }
            #expect(trace.contains { $0.code == .localRetry })
            #expect(trace.last?.stage == .original && trace.last?.bytes == size)
            #expect(trace.last?.code == (size > 52_428_800 ? .oversized : .missing))
            #expect(trace.last?.http == nil && !service.events.contains("retry") && service.rawPaths.isEmpty)
            try await db.record(job.ids)
        }
    }

    @Test func diagnosticPagesIsolateRejectionsAndStopAcrossAccountChanges() async throws {
        defer { clean() }
        let db = try history()
        for _ in 0..<34 { await db.diagnose(UUID(), nil, .queue, .queued, local: true) }
        let first = try await db.diagnostics(pendingOnly: true)
        let owner = db.owner
        var active = owner
        var pages = 0
        let scoped = PhotoDiagnostic.scoped(to: owner, active: { active }) { page in
            pages += 1
            active = UUID()
            return page.map { _ in .accepted }
        }
        await #expect(throws: CancellationError.self) { try await db.flushDiagnostics(using: scoped) }
        await #expect(throws: CancellationError.self) { try await db.flushDiagnostics(using: scoped) }
        #expect(pages == 1)
        await #expect(throws: PhotoServiceError.self) {
            try await db.flushDiagnostics { _ in throw PhotoServiceError.http(403) }
        }
        await #expect(throws: PhotoServiceError.self) { try await db.flushDiagnostics { _ in [.accepted] } }
        #expect(try await db.diagnostics(pendingOnly: true) == first)
        let all = try await db.diagnostics()
        var seen = [UUID]()
        try await db.flushDiagnostics { page in
            seen.append(contentsOf: page.map(\.id))
            return page.map { $0.id == first[0].id ? .rejected : $0.id == first[1].id ? .expired : .accepted }
        }
        #expect(seen == all.map(\.id))
        #expect(try await db.diagnostics(pendingOnly: true).isEmpty)
    }

    @Test func diagnosticOutboxReplaysExactIDsAfterLostReplyAndIsBoundedPerOwner() async throws {
        defer { clean() }
        let db = try history()
        let batch = UUID(), job = UUID()
        await db.diagnose(job, batch, .queue, .queued, local: true, occurred: Date(timeIntervalSince1970: 1))
        #expect(try await db.diagnostics().isEmpty)
        let upload = PhotoTrace(db, job, batch, .original, bytes: 54321)
        await #expect(throws: PhotoServiceError.self) {
            try await upload.run { throw PhotoServiceError.http(413) }
        }
        let events = try await db.diagnostics()
        #expect(events.map(\.code) == [.started, .http])
        #expect(events.last?.http == 413 && events.last?.bytes == 54321)
        #expect(events.first?.attempt == events.last?.attempt)
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.diagnostics().isEmpty)
        await #expect(throws: URLError.self) {
            try await db.flushDiagnostics { sent in
                #expect(sent == events)
                throw URLError(.networkConnectionLost)
            }
        }
        let resumed = try history()
        try await resumed.flushDiagnostics { sent in
            #expect(sent == events)
            return [.accepted, .accepted]
        }
        #expect(try await resumed.diagnostics(pendingOnly: true).isEmpty)
        #expect(try await resumed.diagnostics() == events)
        for _ in 0...1024 { await resumed.diagnose(job, batch, .queue, .queued, local: true) }
        #expect(try await resumed.diagnostics().count == 1024)
        #expect(try await resumed.diagnostics(pendingOnly: true).count == 32)
        #expect(try await other.diagnostics().isEmpty)
    }

    @Test func failedPhotoKitWriteNeverAcknowledgesAndReadyResultResumesWithoutCard() async throws {
        defer { clean() }
        library.fail = true
        await #expect(throws: SaveError.self) { try await importer().run(source: Card()) { _ in } }
        #expect(try await history().processed().isEmpty)
        #expect(try rawFiles().count == 2)
        #expect(!service.events.contains("saved"))
        let trace = try await history().diagnostics()
        #expect(trace.contains { $0.stage == .save && $0.code == .failed })
        #expect(!trace.contains { $0.stage == .receipt })
        library.fail = false
        service.steps = [.ready]
        let result = try await importer().run(source: nil) { _ in }
        #expect(result.picked == 1 && library.dates.count == 1)
        #expect(try rawFiles().count == 2)
        #expect(service.events.suffix(3) == ["status", "download", "saved"])
    }

    @Test func lostReceiptDoesNotWriteAnotherPhotoOnRelaunch() async throws {
        defer { clean() }
        service.dropReceipt = true
        await #expect(throws: URLError.self) { try await importer().run(source: Card()) { _ in } }
        let trace = try await history().diagnostics()
        #expect(trace.contains { $0.stage == .checkpoint && $0.code == .ok })
        #expect(trace.last?.stage == .receipt && trace.last?.code != .ok)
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
        let trace = try await history().diagnostics()
        #expect(trace.contains { $0.stage == .worker && $0.code == .failed })
        #expect(trace.contains { $0.stage == .retry && $0.code == .workerRetry })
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

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test func replugDuringEditSubmitsOnlyNewShotsAndReviewDoesNotWaitForAnotherBatch() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        let pick = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [pick]
        var finished = false
        var releaseSecond = false
        service.onStatus = { [service] id in
            if id == service.jobs.first { return PhotoStatus(stage: .ranked, choices: [pick], shortlist: true) }
            if id == pick.job {
                if !finished { return PhotoStatus(stage: .developing, pick: 0) }
                let result = "\(service.userID)/\(id)/result.jpg".lowercased()
                return PhotoStatus(stage: .ready, pick: 0, result: result,
                                   verdict: EditVerdict(decision: .review, score: 8))
            }
            return PhotoStatus(stage: releaseSecond ? .rejected : .selecting)
        }
        defer { service.onStatus = nil }
        model.read(.camera, source: card)
        try await until { model.progress.stage == .developing }
        #expect(model.copy.safeToUnplug && model.copy.copied == 2 && model.canSwitchApps)
        #expect(model.cameraStatus == "Test card connected")
        model.cameraRemoved()
        #expect(model.cameraStatus == "No USB camera detected" && !model.copy.safeToUnplug && model.processing)
        let more = Card()
        more.files += [file("new.ARW", 100), file("new.JPG", 100)]
        model.read(.camera, source: more)
        #expect(!model.copy.safeToUnplug && model.copying && model.processing && !model.canSwitchApps)
        try await until { model.progress.previewsSent == 3 && model.progress.bursts == 2 }
        #expect(more.downloads == ["new.ARW"] && model.copy.safeToUnplug && model.copy.total == 1)
        #expect(model.progress.burstsDone == 1 && model.progress.edits == 1)
        #expect(service.jobs.count == 2 && service.previews == [0,1,0])
        model.cameraRemoved()
        model.read(.camera, source: more)
        try await until { !model.copying }
        #expect(more.downloads == ["new.ARW"] && model.copy.knownShots == 3)
        finished = true
        try await until { !model.suggestions.isEmpty && model.progress.editsDone == 1 }
        let db = try history()
        #expect(try await db.pending().count == 1)
        #expect(try await db.takeReviewAlert())
        #expect(try await !history().takeReviewAlert())
        let suggestion = try #require(model.suggestions.first)
        #expect(model.processing && model.canDecide)
        #expect(suggestion.inspectorURL == suggestion.edit && suggestion.inspectorURL != suggestion.preview)
        await model.decide(suggestion, keep: true)
        #expect(library.saved == [suggestion.inspectorURL])
        #expect(model.suggestions.isEmpty && service.rawPaths.count == 1 && model.processing)
        releaseSecond = true
        try await until { !model.processing }
        #expect(model.error == nil && model.progress.reviewed == 3 && model.progress.burstsDone == 2)
        #expect(try await db.pending().isEmpty)
        #expect(try await !db.takeReviewAlert())
        #expect(service.jobs.count == 2 && service.receipts == [pick.job])
    }

    @Test func threeRawSlotsRefillWhileAnotherBurstRanksAndAnEarlyEditIsReviewed() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        for i in 0..<4 { card.files += [file("fast\(i).ARW", 100 + Double(i) * 0.2), file("fast\(i).JPG", 100 + Double(i) * 0.2)] }
        for i in 0..<2 { card.files += [file("later\(i).ARW", 70 + Double(i) * 0.2), file("later\(i).JPG", 70 + Double(i) * 0.2)] }
        let fast = (0..<4).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        let later = (0..<2).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        let first = fast[0].job
        var releaseOthers = false
        var releaseSlowRank = false
        service.shortlist = true
        service.onKeep = { [service] parent, pick in
            let choice = service.formatsByJob[parent]?.count == fast.count ? fast[pick] : later[pick]
            return PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(choice.job)/raw/0.arw".lowercased())
        }
        service.onStatus = { [service] id in
            if service.formatsByJob[id]?.count == fast.count {
                return PhotoStatus(stage: .ranked, choices: fast, shortlist: true)
            }
            if service.formatsByJob[id] == ["arw", "arw"] {
                return service.rawPaths.count >= 3 ? PhotoStatus(stage: .ranked, choices: later, shortlist: true) :
                    PhotoStatus(stage: .selecting)
            }
            if service.jobs.contains(id) {
                return PhotoStatus(stage: releaseSlowRank ? .rejected : .selecting)
            }
            guard service.rawCompleted.contains(id) else {
                return PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(id)/raw/0.arw".lowercased())
            }
            if id == first {
                return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                                   verdict: EditVerdict(decision: .review, score: 8))
            }
            return PhotoStatus(stage: .rejected)
        }
        service.onRaw = { id in
            if id == first {
                try await Task.sleep(for: .milliseconds(50))
            } else {
                while !releaseOthers { try await Task.sleep(for: .milliseconds(10)) }
            }
        }
        service.onDownload = { _ in try await Task.sleep(for: .milliseconds(100)) }
        defer {
            releaseOthers = true
            releaseSlowRank = true
            service.onStatus = nil
            service.onKeep = nil
            service.onRaw = nil
            service.onDownload = nil
        }
        model.read(.camera, source: card)
        try await until { service.peakRawUploads == 3 && service.rawPaths.count >= 4 }
        try await until { !model.suggestions.isEmpty && model.progress.burstsDone >= 2 }
        let suggestion = try #require(model.suggestions.first)
        #expect(suggestion.id == first && model.canDecide && model.canSwitchApps)
        #expect(service.rawActive == 3 && service.peakRawUploads == 3)
        #expect(model.processing && !releaseSlowRank)
        let stranger = try ImportHistory(root: root, owner: UUID())
        #expect(try await stranger.suggestions().isEmpty)
        await model.decide(suggestion, keep: true)
        #expect(library.dates.count == 1 && model.processing && service.rawActive == 3)
        releaseOthers = true
        releaseSlowRank = true
        try await until { !model.processing }
        #expect(model.error == nil && service.rawPaths.count == 6 && Set(service.rawPaths).count == 6)
        #expect(service.peakRawUploads == 3 && service.rawActive == 0)
        #expect(try await history().pending().isEmpty)
    }

    @Test func cancellingConcurrentRawTransfersAndResumingRechecksAcceptedSlots() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        for i in 0..<3 { card.files += [file("parallel\(i).ARW", 100), file("parallel\(i).JPG", 100)] }
        let choices = (0..<3).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        let accepted = choices[0].job
        var release = false
        service.shortlist = true
        service.onKeep = { [service] _, pick in
            PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(choices[pick].job)/raw/0.arw".lowercased())
        }
        service.onStatus = { [service] id in
            if service.formatsByJob[id]?.count == choices.count {
                return PhotoStatus(stage: .ranked, choices: choices, shortlist: true)
            }
            if service.jobs.contains(id) { return PhotoStatus(stage: .rejected) }
            return service.rawCompleted.contains(id) ? PhotoStatus(stage: .rejected) :
                PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(id)/raw/0.arw".lowercased())
        }
        service.onRaw = { _ in while !release { try await Task.sleep(for: .milliseconds(10)) } }
        defer { release = true; service.onStatus = nil; service.onKeep = nil; service.onRaw = nil }
        model.read(.camera, source: card)
        try await until { service.rawActive == 3 && model.progress.burstsDone == 2 }
        // Simulate Storage accepting a file even though its local completion
        // is interrupted. The resumed consumer must ask status, not resend it.
        service.rawCompleted.insert(accepted)
        model.stop()
        try await until { !model.processing && service.rawActive == 0 }
        #expect(model.stopped)
        #expect(try await history().pending().count == 3)
        #expect(try rawFiles().count == 5)
        release = true
        model.start(.camera, restored: true)
        try await until { !model.processing }
        #expect(model.error == nil && !model.stopped)
        #expect(service.rawPaths.count(where: { $0.contains(accepted.uuidString.lowercased()) }) == 1)
        #expect(service.rawPaths.count == 5 && service.peakRawUploads == 3)
        #expect(try await history().pending().isEmpty)
    }

    @Test func firstBurstIsReviewableDuringAnUnrelatedSlowPreviewUpload() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        card.files += [file("fast.ARW", 100), file("fast.JPG", 100)]
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        var releaseSlow = false
        service.shortlist = true
        service.onPreview = { [service] id, _ in
            if service.formatsByJob[id]?.count != 1 {
                while !releaseSlow { try await Task.sleep(for: .milliseconds(10)) }
            }
        }
        service.onKeep = { [service] _, _ in
            PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(pick.job)/raw/0.arw".lowercased())
        }
        service.onStatus = { [service] id in
            if service.formatsByJob[id]?.count == 1 { return PhotoStatus(stage: .ranked, choices: [pick], shortlist: true) }
            if id == pick.job {
                return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                                   verdict: EditVerdict(decision: .review, score: 8))
            }
            return PhotoStatus(stage: .rejected)
        }
        defer { releaseSlow = true; service.onPreview = nil; service.onStatus = nil; service.onKeep = nil }
        model.read(.camera, source: card)
        try await until { !model.suggestions.isEmpty && service.previewActive > 0 }
        #expect(!releaseSlow && model.processing && model.canDecide)
        #expect(model.progress.previewBurstsInFlight == 1 && model.progress.editDownloadsDone == 1)
        #expect(service.rawPaths.count == 1 && service.jobs.count == 2)
        let edit = try #require(model.suggestions.first)
        await model.decide(edit, keep: true)
        #expect(library.dates.count == 1 && service.previewActive > 0)
        releaseSlow = true
        try await until { !model.processing }
        #expect(model.error == nil && service.jobs.count == 2 && service.previews.count == 3)
        #expect(try await history().pending().isEmpty)
    }

    @Test func finishedServerEditsRemainDistinctFromQueuedAndActiveJPEGDownloads() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        let card = Card()
        card.files = (0..<3).flatMap { [file("frame\($0).ARW", 10), file("frame\($0).JPG", 10)] }
        let choices = (0..<3).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        service.shortlist = true
        service.choices = choices
        service.onStatus = { [service] id in
            if id == service.jobs.first { return PhotoStatus(stage: .ranked, choices: choices, shortlist: true) }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                               verdict: EditVerdict(decision: .review, score: 8))
        }
        var release = false
        service.onDownload = { _ in while !release { try await Task.sleep(for: .milliseconds(10)) } }
        defer { release = true; model.stop(); service.onDownload = nil; service.onStatus = nil }
        model.read(.camera, source: card)
        try await until { model.progress.editDownloadsInFlight == 2 && model.progress.editDownloadsQueued == 1 }
        #expect(model.progress.serverEditsDone == 3 && model.progress.editsDone == 0)
        #expect(model.progress.editDownloadsDone == 0 && model.suggestions.isEmpty)
        await model.refreshEditQueue()
        #expect(model.workload.edited == 3 && model.workload.received == 0)
        release = true
        try await until { !model.isRunning }
        #expect(model.error == nil && model.progress.serverEditsDone == 3)
        #expect(model.progress.editDownloadsQueued == 0 && model.progress.editDownloadsInFlight == 0)
        #expect(model.progress.editDownloadsDone == 3 && model.progress.usage.downloaded > 0)
        #expect(model.suggestions.count == 3 && library.dates.isEmpty)
        #expect(model.workload.edited == 3 && model.workload.received == 3)
    }

    @Test func resumedSlowTransferDoesNotGateReadyEditAndNoGlobalBarrierIsCalled() async throws {
        defer { clean() }
        let db = try history()
        let card = Card()
        card.files += [file("fast.ARW", 100), file("fast.JPG", 100)]
        let capture = CameraImport(service: service, destination: nil, history: db)
        _ = try await capture.run(source: card, copyOnly: true) { _ in }
        let parents = try await db.pending()
        var blocked = try #require(parents.first(where: { $0.shots.count == 2 }))
        blocked.started = true
        try await db.store(blocked)
        let fast = try #require(parents.first(where: { $0.shots.count == 1 }))
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        var child = try #require(try await db.rank(fast, choices: [pick], shortlist: true).first)
        child.started = true
        try await db.store(child)
        let blockedID = blocked.id, childID = child.id
        var release = false
        service.shortlist = true
        service.refuseGlobalResume = true
        service.onPreview = { id, _ in
            if id == blockedID { while !release { try await Task.sleep(for: .milliseconds(10)) } }
        }
        service.onStatus = { [service] id in
            if id == childID {
                return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                                   verdict: EditVerdict(decision: .review, score: 8))
            }
            return release ? PhotoStatus(stage: .rejected) : PhotoStatus(stage: .previews, missing: [0, 1])
        }
        defer { release = true; service.onStatus = nil; service.onPreview = nil }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        await model.resumeSaved()
        try await until { !model.suggestions.isEmpty && service.previewActive > 0 }
        #expect(service.resumeCalls == 0 && model.processing && service.rawPaths.isEmpty)
        #expect(model.suggestions.first?.id == childID)
        release = true
        try await until { !model.processing }
        #expect(model.error == nil)
        #expect(try await db.pending().isEmpty)
    }

    @Test func transientStatusFailureDoesNotDelayAnotherReadyEdit() async throws {
        defer { clean() }
        let card = Card()
        card.files += [file("fast.ARW", 100), file("fast.JPG", 100)]
        let pick = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        var releaseBlocked = false
        var failures = 0
        service.shortlist = true
        service.onKeep = { [service] _, _ in
            PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(pick.job)/raw/0.dng".lowercased())
        }
        service.onStatus = { [service] id in
            if service.formatsByJob[id]?.count == 1 {
                if releaseBlocked { return PhotoStatus(stage: .rejected) }
                failures += 1
                throw URLError(.timedOut)
            }
            if id == pick.job {
                return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                                   verdict: EditVerdict(decision: .review, score: 8))
            }
            return PhotoStatus(stage: .ranked, choices: [pick], shortlist: true)
        }
        service.onReceipt = { releaseBlocked = true }
        defer { releaseBlocked = true; service.onStatus = nil; service.onReceipt = nil; service.onKeep = nil }
        let db = try history()
        let pipeline = CameraImport(service: service, destination: library, history: db,
                                    pollInterval: .milliseconds(10), retryDelay: .milliseconds(50))
        let result = try await pipeline.run(source: card) { _ in }
        #expect(failures > 0 && service.receipts == [pick.job] && result.suggestionsAdded == 1)
        #expect(try await db.pending().isEmpty)
    }

    @Test func completedBurstProcessesDuringSlowUSBCopyAndReconnectDoesNotResurrectIt() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        // A JPEG stand-in in a fake ARW slot simulates a readable embedded
        // preview in this scheduling test. Real RAW decoding is tested separately.
        let sample = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
        let size = try #require(try sample.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let fast = CameraFile(id: "fast-reader", name: "fast.ARW", folder: "100MSDCF",
                              byteCount: Int64(size), capturedAt: Date(timeIntervalSince1970: 100))
        let slow = file("slow.ARW", 20)
        let first = Card()
        first.files = [fast, slow, file("slow.JPG", 20)]
        first.fixture[fast.name] = sample
        var slowReading = false
        first.beforeRead = { file in
            if file.name == slow.name {
                slowReading = true
                while !Task.isCancelled { try await Task.sleep(for: .milliseconds(10)) }
                try Task.checkCancellation()
            }
        }
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.onKeep = { [service] _, _ in
            PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(pick.job)/raw/0.arw".lowercased())
        }
        service.onStatus = { [service] id in
            if id == service.jobs.first { return PhotoStatus(stage: .ranked, choices: [pick], shortlist: true) }
            if id == pick.job {
                return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                                   verdict: EditVerdict(decision: .review, score: 8))
            }
            return PhotoStatus(stage: .rejected)
        }
        defer { service.onStatus = nil; service.onKeep = nil }
        model.read(.camera, source: first)
        try await until { slowReading && !model.suggestions.isEmpty }
        #expect(model.copying && !model.copy.safeToUnplug && first.downloads == ["fast.ARW"])
        #expect(service.jobs.count == 1 && service.rawPaths.count == 1)
        model.cameraRemoved()
        try await until { !model.copying }
        let second = Card()
        second.files = first.files
        second.fixture = first.fixture
        model.read(.camera, source: second)
        try await until { !model.isRunning }
        #expect(model.copy.safeToUnplug && second.downloads == ["slow.ARW"])
        #expect(service.jobs.count == 2 && service.rawPaths.count == 1)
        #expect(try await history().pending().isEmpty)
        #expect(model.error == nil && model.suggestions.count == 1)
    }

    @Test func cellularOptInIsPrivateToTheSignedInAccountAndDefaultsOff() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        #expect(!model.allowsCellularPhotos)
        model.setAllowsCellularPhotos(true)
        try await until { !model.changingPhotoNetwork }
        let restored = ImportModel(service: service, library: library, root: root)
        #expect(restored.allowsCellularPhotos)
        let stranger = ImportModel(service: Server(), library: library, root: root)
        #expect(!stranger.allowsCellularPhotos)
        model.setAllowsCellularPhotos(false)
        try await until { !model.changingPhotoNetwork }
        #expect(!ImportModel(service: service, library: library, root: root).allowsCellularPhotos)
    }

    @Test func rollingRateUsesMeasuredSixtySecondWindowAndExpiresWhenIdle() {
        var rate = RollingRate()
        #expect(rate.perSecond(at: 0) == nil)
        rate.observe(0, at: 0)
        rate.observe(60_000_000, at: 30)
        rate.observe(120_000_000, at: 60)
        #expect(rate.perSecond(at: 60) == 2_000_000)
        rate.observe(180_000_000, at: 90)
        #expect(rate.perSecond(at: 90) == 2_000_000)
        #expect(rate.perSecond(at: 151) == nil)
    }

    @Test func liveImportRatesHideCompletedEditsWhileJPEGsStillDownload() {
        var progress = ImportProgress(stage: .downloading, editDownloadsInFlight: 1, edits: 3)
        var rates = ImportRates()
        rates.observe(progress, at: 0)
        progress.serverEditsDone = 2
        progress.usage.downloaded = 1_000_000
        rates.observe(progress, at: 10)
        progress.rates = rates
        #expect(progress.liveRates(running: true).edits.perSecond(at: 10) == 0.2)

        progress.serverEditsDone = 3
        rates.observe(progress, at: 15)
        progress.rates = rates
        let live = progress.liveRates(running: true)
        #expect(live.edits.perSecond(at: 20) == nil)
        #expect(live.downloads.perSecond(at: 20) == 50_000)
        #expect(progress.liveRates(running: false).downloads.perSecond(at: 20) == nil)

        var finished = progress
        finished.stage = .finished
        #expect(finished.liveRates(running: true).downloads.perSecond(at: 20) == nil)

        progress.editDownloadsInFlight = 0
        progress.editDownloadsQueued = 1
        #expect(progress.liveRates(running: true).downloads.perSecond(at: 20) == nil)
    }

    @Test func savedFolderReconnectsWhileFirstBurstIsStillSelecting() async throws {
        defer { clean() }
        let suite = "Replug.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = CameraFolder(defaults: defaults)
        let model = ImportModel(cameraFolder: folder, service: service, library: library, root: root)
        defer { model.stop() }
        let dcim = root.appendingPathComponent("DCIM")
        let camera = SimulatedCameraSource()
        let files = try await camera.connect().files
        func mount(_ count: Int) async throws {
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            for file in files.prefix(count * 2) {
                let item = try await self.mount(file, from: camera, in: dcim)
                // The same file on a reconnected volume keeps its modification date.
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_750_000_000)],
                                                      ofItemAtPath: item.path)
            }
        }
        service.onStatus = { _ in PhotoStatus(stage: .selecting) }
        try await mount(1)
        model.start(.folder(dcim))
        try await until { model.progress.stage == .selecting }
        #expect(model.copy.safeToUnplug && model.copy.copied == 1)
        try FileManager.default.removeItem(at: dcim)
        let monitor = Task { await model.watchFolder() }
        defer { monitor.cancel() }
        try await until { folder.availability == .missing && !model.copy.safeToUnplug }
        #expect(model.processing && model.cameraStatus == "Saved folder not found")
        try await mount(2)
        try await until { model.progress.previewsSent == 2 }
        #expect(model.processing && model.cameraStatus == "DCIM accessible")
        #expect(model.copy.safeToUnplug && model.copy.copied == 1 && model.copy.knownShots == 1)
        #expect(service.jobs.count == 2 && service.previews == [0, 0])
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        try await until { !model.isRunning }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dcim.path).count == 4)
    }

    @Test func leavingDuringReadIgnoresTheLateCameraCallbackAndResumesOnReplug() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        var held: CheckedContinuation<Void, Never>?
        card.beforeRead = { _ in await withCheckedContinuation { held = $0 } }
        model.read(.camera, source: card)
        try await until { held != nil }
        #expect(model.preparingLocalPhotos)
        #expect(model.pauseCameraIfNeeded())
        #expect(!model.preparingLocalPhotos && model.cardHint != nil)
        held?.resume()
        try await until { !card.busy }
        #expect(!model.preparingLocalPhotos && card.downloads.isEmpty)
        service.onStatus = { _ in PhotoStatus(stage: .selecting) }
        card.beforeRead = nil
        model.read(.camera, source: card)
        try await until { !model.copying && model.progress.stage == .selecting }
        #expect(model.processing && !model.preparingLocalPhotos && model.copy.safeToUnplug)
        #expect(card.downloads.count == 2 && service.previews.count == 2)
        model.stop()
        #expect(!model.preparingLocalPhotos)
        try await until { !model.isRunning }
        #expect(try rawFiles().count == 2)
    }

    @Test func disconnectDuringReadKeepsProcessingAndResumesOnlyTheMissingShot() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        service.onStatus = { _ in PhotoStatus(stage: .selecting) }
        model.read(.camera, source: Card())
        try await until { model.progress.stage == .selecting }
        let more = Card()
        more.files += [file("next.ARW", 100), file("next.JPG", 100)]
        more.onRead = { model.cameraRemoved() }
        model.read(.camera, source: more)
        try await until { more.disconnects > 0 }
        #expect(model.processing && !model.copying && !model.copy.safeToUnplug)
        #expect(model.cardHint != nil && model.cameraStatus == "No USB camera detected")
        #expect(service.jobs.count == 1 && service.previews.count == 2)
        let db = try history()
        #expect(try await db.pending().filter { $0.copying == true }.count == 1)
        more.onRead = nil
        model.read(.camera, source: more)
        try await until { model.progress.previewsSent == 3 }
        #expect(model.copy.safeToUnplug && model.cardHint == nil)
        #expect(more.reads == ["next.ARW", "next.ARW", "next.JPG"])
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        try await until { !model.isRunning }
        #expect(try await db.pending().isEmpty)
        #expect(service.jobs.count == 2 && model.progress.burstsDone == 2)
    }

    @Test func interruptedCopySurvivesRestartWithoutBlockingAnEarlierBatch() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        let card = Card()
        service.onStatus = { _ in PhotoStatus(stage: .selecting) }
        model.read(.camera, source: card)
        try await until { model.progress.stage == .selecting }
        let extra = Card()
        extra.files += [file("late.ARW", 200), file("late.JPG", 200)]
        extra.truncate = "late.ARW"
        model.read(.camera, source: extra)
        try await until { model.copyError != nil }
        #expect(!model.copy.safeToUnplug && model.processing && service.jobs.count == 1)
        let db = try history()
        #expect(try await db.pending().filter { $0.copying == true }.count == 1)
        service.onStatus = { _ in PhotoStatus(stage: .rejected) }
        try await until { !model.processing }
        #expect(service.jobs.count == 1 && model.progress.reviewed == 2)
        model.accountChanged(openCamera: false)
        // The test service retains the same owner across the account callback.
        // Finish its wake before simulating a fresh process opening that queue.
        await model.finishSavedWork()
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.pending().isEmpty)
        let restored = ImportModel(service: service, library: library, root: root)
        await restored.finishSavedWork()
        #expect(restored.cardHint != nil && service.jobs.count == 1)
        extra.truncate = nil
        extra.files += [file("another.ARW", 400), file("another.JPG", 400)]
        restored.read(.camera, source: extra)
        try await until { !restored.isRunning }
        #expect(restored.copy.safeToUnplug && restored.copy.copied == 2 && restored.error == nil)
        #expect(extra.downloads == ["late.ARW", "late.ARW", "another.ARW"])
        #expect(service.jobs.count == 3 && service.previews.count == 4)
        #expect(try await db.pending().isEmpty)
    }

    private func failedEdit(_ i: Int, batch: UUID, bytes: Int64 = 123) -> PhotoJob {
        let original = CameraFile(id: "\(i)", name: "\(i).DNG", folder: "Fixture", byteCount: bytes, capturedAt: nil)
        return PhotoJob(shots: [Shot(original: original, companion: nil)], started: true, batch: batch,
                        issue: PhotoJobIssue(kind: .processing, message: "Synthetic failure"))
    }

    @Test func retryAllIsBatchScopedAndOnlyUnresolvedRowsReturn() async throws {
        defer { clean() }
        let db = try history()
        let batch = UUID()
        let jobs = (0..<11).map { failedEdit($0, batch: batch, bytes: $0.isMultiple(of: 2) ? 62_000_000 : 123) }
        let other = failedEdit(12, batch: UUID())
        try await db.enqueue(jobs + [other], source: "Fixture")
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop(); service.onStatus = nil; service.onRetry = nil }
        var requests = [UUID]()
        service.onStatus = { _ in PhotoStatus(stage: .failed) }
        service.onRetry = { id in
            requests.append(id)
            if id == jobs[1].id { throw PhotoServiceError.http(400) }
            return PhotoStatus(stage: id == jobs[2].id ? .failed : .rejected)
        }
        await model.resumeSaved()
        let row = try #require(model.issues.first)
        model.retryAll(in: batch)
        model.retryAll(in: batch)
        model.resolveIssue(row, recovery: .retry)
        try await until { !model.isRunning }
        #expect(requests.count == 11 && Set(requests) == Set(jobs.map(\.id)))
        #expect(Set(model.issues.map(\.id)) == [other.id, jobs[1].id, jobs[2].id])
        #expect(model.error == nil && library.saved.isEmpty && service.cancelled.isEmpty)
        service.onRetry = { id in requests.append(id); return PhotoStatus(stage: .rejected) }
        model.retryAll(in: batch)
        try await until { !model.isRunning }
        #expect(requests.count == 13 && model.issues.map(\.id) == [other.id])
    }

    @Test func retryAllRechecksJournalAndResumesOnlyUnsentWorkForOwner() async throws {
        defer { clean() }
        let db = try history()
        let group = UUID()
        var jobs = (0..<9).map { failedEdit($0, batch: group) }
        jobs[2].issue = .interruptedSave
        jobs[3].issue = PhotoJobIssue(kind: .photos, message: "Denied")
        jobs[4].issue = PhotoJobIssue(kind: .foreground, message: "Locked")
        jobs[5].issue = PhotoJobIssue(kind: .processing, message: "RAW parts differ. Retry cannot replace them.")
        jobs[6].issue = PhotoJobIssue(kind: .processing, message: "RAW verification failed. Retry cannot replace damaged parts.")
        jobs[7].issue = PhotoJobIssue(kind: .processing, message: "Missing local save receipt. Check Photos and keep the originals.")
        jobs[8].batch = UUID()
        try await db.enqueue(jobs, source: "Fixture")
        let ids = Set(jobs.map(\.id))
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.queueRetries(group: group, ids: ids).isEmpty)
        #expect(try await db.queueRetries(group: group, ids: ids) == [jobs[0].id, jobs[1].id])
        #expect(try await db.queueRetries(group: group, ids: ids).isEmpty)
        let reopened = try history()
        #expect(try await reopened.pending().count(where: { $0.retryIntent == .pending }) == 2)
        var requests = [UUID]()
        service.onStatus = { id in PhotoStatus(stage: id == jobs[0].id ? .rejected : .failed) }
        service.onRetry = { id in requests.append(id); return PhotoStatus(stage: .rejected) }
        defer { service.onStatus = nil; service.onRetry = nil }
        let pipeline = CameraImport(service: service, destination: library, history: reopened)
        _ = try await pipeline.run(source: nil) { _ in }
        #expect(requests == [jobs[1].id])
        #expect(try await reopened.issues().count == 7)
        #expect(library.saved.isEmpty && service.cancelled.isEmpty)
    }

    @Test func setupWindowKeepsIndividualRowsAndDoesNotRedirectSkip() async throws {
        defer { clean(); service.onStatus = nil }
        let db = try history()
        let group = UUID()
        let jobs = (0..<3).map { failedEdit($0, batch: group) }
        try await db.enqueue(jobs)
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        service.onStatus = { _ in PhotoStatus(stage: .failed) }
        await model.resumeSaved()
        let rows = model.issues
        try #require(rows.count == 3)
        model.resolveIssue(rows[0], recovery: .skip)
        #expect(model.processing && model.retriesDisabled)
        model.resolveIssue(rows[1], recovery: .retry)
        model.retryAll(in: group)
        #expect(model.issues.contains { $0.id == rows[1].id })
        try await until { !model.isRunning }
        #expect(service.cancelled == [rows[0].id])
        #expect(model.issues.count == 2 && !model.retriesDisabled)
        model.retryAll(in: group)
        try await until { !model.isRunning }
        #expect(model.issues.isEmpty && service.events.count { $0 == "retry" } == 2)
    }

    @Test func lostRetryResponseChecksStatusWithoutRepeatingTheAction() async throws {
        defer { clean(); service.onStatus = nil; service.onRetry = nil }
        let db = try history()
        let group = UUID()
        let jobs = [failedEdit(0, batch: group), failedEdit(1, batch: group)]
        try await db.enqueue(jobs)
        _ = try await db.queueRetries(group: group, ids: Set(jobs.map(\.id)))
        var attempts = [UUID]()
        service.onStatus = { _ in PhotoStatus(stage: .failed) }
        service.onRetry = { id in
            attempts.append(id)
            if attempts.count == 1 { throw URLError(.networkConnectionLost) }
            return PhotoStatus(stage: .rejected)
        }
        let pipeline = CameraImport(service: service, destination: library, history: db,
                                    pollInterval: .zero, retryDelay: .milliseconds(1))
        _ = try await pipeline.run(source: nil) { _ in }
        #expect(attempts.count == 2 && Set(attempts).count == 2)
        #expect(try await db.issues().first?.id == attempts.first)
    }

    @Test func retryAllStopsBeforeDispatchAndNeverCrossesAccountChange() async throws {
        defer { clean() }
        let db = try history()
        let group = UUID()
        try await db.enqueue([failedEdit(0, batch: group), failedEdit(1, batch: group)], source: "Fixture")
        let model = ImportModel(service: service, library: library, root: root)
        await model.resumeSaved()
        model.retryAll(in: group)
        model.stop()
        try await until { !model.isRunning }
        #expect(model.stopped && service.events.isEmpty)
        model.retryAll(in: group)
        #expect(!model.isRunning)
        model.accountChanged(openCamera: false)
        await model.resumeSaved()
        model.retryAll(in: group)
        model.accountChanged(openCamera: false)
        await Task.yield()
        #expect(service.events.isEmpty && model.issues.isEmpty)
        #expect(try await db.issues().count == 2)
    }

    @Test func retryBatchComparisonWhileOtherPartsWaitForIt() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        let card = Card()
        card.files += [file("next.ARW", 90), file("next.JPG", 90)]
        var resumed = false
        service.onStatus = { [service] id in
            if resumed { return PhotoStatus(stage: .rejected) }
            if service.jobs.count < 2 { return PhotoStatus(stage: .selecting) }
            return PhotoStatus(stage: id == service.jobs.first ? .failed : .selecting, detail: "Batch retry")
        }
        service.onRetry = { _ in resumed = true; return PhotoStatus(stage: .rejected) }
        defer { model.stop(); service.onStatus = nil; service.onRetry = nil }
        model.read(.camera, source: card)
        try await until { model.processing && !model.issues.isEmpty && !model.copying }
        let parts = Array(service.parts.values)
        #expect(Set(parts.map { $0.batch }).count == 1)
        #expect(parts.allSatisfy { $0.part.count == 2 } && Set(parts.map { $0.part.index }) == [0,1])
        model.resolveIssue(try #require(model.issues.first), recovery: .retry)
        try await until { !model.processing }
        #expect(resumed && model.issues.isEmpty && model.error == nil && model.copy.safeToUnplug)
        #expect(service.jobs.count == 2 && library.dates.isEmpty)
    }

    @Test func oneFailedBurstDoesNotStopOtherEditsAndCanBeRetried() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        card.files += [file("later.ARW", 100), file("later.JPG", 100)]
        service.onStatus = { [service] id in
            if id == service.jobs.first { return PhotoStatus(stage: .failed, detail: "Unsupported RAW") }
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased())
        }
        defer { service.onStatus = nil }
        model.read(.camera, source: card)
        try await until { !model.isRunning }
        #expect(model.error == nil && model.issues.count == 1)
        #expect(library.dates.count == 1 && service.receipts.count == 1)
        let issue = try #require(model.issues.first)
        #expect(issue.issue.kind == .processing)
        let db = try history()
        #expect(try await db.issues().map(\.id) == [issue.id])
        #expect(try await db.lastReceipt()?.copied == 3)
        #expect(try await db.lastReceipt()?.saved == 1)
        #expect(try await db.lastReceipt()?.issues == 1)
        #expect(try rawFiles().count == 3 && issue.shots == 1)

        model.resolveIssue(issue, recovery: .retry)
        try await until { !model.processing }
        #expect(model.issues.isEmpty && model.error == nil)
        #expect(library.dates.count == 1)
        #expect(try await db.pending().isEmpty)
        #expect(try await db.lastReceipt()?.issues == 0)
    }

    @Test func onlyBestFinishedAutosaveWinsWhileOtherBurstsAndReviewContinue() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        card.files = []
        for i in 0..<3 {
            card.files += [file("burst\(i).ARW", 100 + Double(i) * 0.2),
                           file("burst\(i).JPG", 100 + Double(i) * 0.2)]
        }
        card.files += [file("other.ARW", 50), file("other.JPG", 50)]
        let burst = (0..<3).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        let other = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        let low = burst[0].job, high = burst[1].job, review = burst[2].job
        var releaseHigh = false
        service.shortlist = true
        service.onKeep = { [service] parent, pick in
            let choice = service.formatsByJob[parent]?.count == 3 ? burst[pick] : other
            return PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(choice.job)/raw/0.arw".lowercased())
        }
        service.onStatus = { [service] id in
            if let formats = service.formatsByJob[id] {
                return PhotoStatus(stage: .ranked, choices: formats.count == 3 ? burst : [other], shortlist: true)
            }
            if !service.rawCompleted.contains(id) {
                return PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(id)/raw/0.arw".lowercased())
            }
            let verdict: EditVerdict
            if id == low { verdict = EditVerdict(decision: .save, score: 8, scoreTenths: 82) }
            else if id == high { verdict = EditVerdict(decision: .save, score: 9, scoreTenths: 87) }
            else if id == review { verdict = EditVerdict(decision: .review, score: 9, scoreTenths: 91) }
            else { verdict = EditVerdict(decision: .review, score: 8) } // Old integer, no worthy automatic pick.
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(), verdict: verdict)
        }
        service.onRaw = { id in
            if id == high { while !releaseHigh { try await Task.sleep(for: .milliseconds(10)) } }
        }
        defer { releaseHigh = true; service.onKeep = nil; service.onStatus = nil; service.onRaw = nil }
        model.read(.camera, source: card)
        let db = try history()
        try await until {
            Set(model.suggestions.map(\.id)) == Set([review, other.job]) &&
                FileManager.default.fileExists(atPath: db.deliveryURL(low).path)
        }
        #expect(library.dates.isEmpty && model.processing)
        #expect(model.suggestions.allSatisfy { $0.savedWinner == nil })
        // The slower, higher-rated automatic candidate is not allowed to
        // replace an early save. Nothing has reached Photos yet.
        releaseHigh = true
        try await until { !model.processing }
        #expect(model.error == nil)
        #expect(library.dates == [Date(timeIntervalSince1970: 100.2)])
        #expect(model.suggestions.map(\.id) == [review, low, other.job])
        let comparison = try #require(model.suggestions.first?.savedWinner)
        #expect(comparison.id == high && comparison.rankScore == 87)
        #expect(model.suggestions[1].savedWinner?.id == high && model.suggestions[2].savedWinner == nil)
        #expect(FileManager.default.fileExists(atPath: comparison.preview.path))
        #expect(try await db.pending().isEmpty)
        #expect(service.receipts.count == 4 && Set(service.receipts) == Set([low, high, review, other.job]))
        await model.decide(model.suggestions[0], keep: false)
        #expect(FileManager.default.fileExists(atPath: comparison.preview.path))
        await model.decide(try #require(model.suggestions.first(where: { $0.id == low })), keep: false)
        #expect(!FileManager.default.fileExists(atPath: comparison.preview.path))
        #expect(model.suggestions.map(\.id) == [other.job])
        #expect(library.dates.count == 1)
    }

    @Test func isolatedFailureAndRelaunchCannotElectASecondWinner() async throws {
        defer { clean() }
        let db = try history()
        let parent = UUID()
        let shots = Shot.unprocessed([file("a.ARW", 100), file("b.ARW", 100), file("c.ARW", 100)], excluding: [])
        func candidate(_ index: Int, _ verdict: EditVerdict) -> PhotoJob {
            let choice = PhotoChoice(pick: index, score: nil, auto: nil, job: UUID())
            var job = PhotoJob(id: choice.job, shots: [shots[index]],
                               selection: RankedFrame(parent: parent, rank: index + 1, choice: choice))
            job.singleAutoPerBurst = true
            job.candidate = verdict
            return job
        }
        let first = candidate(0, EditVerdict(decision: .save, score: 8))
        var failed = candidate(1, EditVerdict(decision: .save, score: 10, scoreTenths: 98))
        let second = candidate(2, EditVerdict(decision: .save, score: 8, scoreTenths: 82))
        failed.issue = PhotoJobIssue(kind: .processing, message: "Synthetic edit failure")
        var unfinished = second
        unfinished.candidate = nil
        try await db.enqueue([first, failed, unfinished])
        #expect(try await db.burstDecision(for: first) == nil)
        try await db.store(second)
        let elected = try #require(try await db.burstDecision(for: first))
        #expect(elected.winner == second.id && elected.rankScore == 82)
        // A late retry is better, but the decision was already made and
        // persisted before a Photos operation. Do not elect it as a second auto.
        let reopened = try history()
        failed.issue = nil
        try await reopened.store(failed)
        #expect(try await reopened.burstDecision(for: failed)?.winner == second.id)
        #expect(try await reopened.burstDecision(for: first)?.rankScore == 82)
        let other = try ImportHistory(root: root, owner: UUID())
        try await other.enqueue([failed])
        #expect(try await other.burstDecision(for: failed)?.winner == failed.id)
        #expect(try await reopened.burstDecision(for: failed)?.winner == second.id)
    }

    @Test func retryAfterRestartOffersTheHigherScoringFailedEditWithoutSavingTwice() async throws {
        defer { clean() }
        let first = ImportModel(service: service, library: library, root: root)
        defer { first.stop() }
        let saved = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        let failed = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        var retried = false
        service.shortlist = true
        service.choices = [saved, failed]
        service.onStatus = { [service] id in
            if id == service.jobs.first {
                return PhotoStatus(stage: .ranked, choices: [saved, failed], shortlist: true)
            }
            if id == failed.job && !retried { return PhotoStatus(stage: .failed, detail: "Synthetic failure") }
            let score = id == failed.job ? 9 : 8
            return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                               verdict: EditVerdict(decision: .save, score: score))
        }
        service.onRetry = { id in
            #expect(id == failed.job && !retried)
            retried = true
            return PhotoStatus(stage: .developing, pick: 0)
        }
        defer { service.onStatus = nil; service.onRetry = nil }
        first.read(.camera, source: Card())
        try await until { !first.isRunning }
        #expect(first.issues.map(\.id) == [failed.job])
        #expect(first.workload.edits == 2 && first.workload.edited == 1 && first.workload.automatic == 1)
        #expect(library.dates.count == 1 && service.receipts == [saved.job])
        #expect(first.suggestions.isEmpty)
        let recovered = ImportModel(service: service, library: library, root: root)
        defer { recovered.stop() }
        await recovered.resumeSaved()
        let issue = try #require(recovered.issues.first)
        recovered.resolveIssue(issue, recovery: .retry)
        try await until { !recovered.processing }
        #expect(retried && recovered.error == nil && recovered.issues.isEmpty)
        #expect(recovered.workload.id == first.workload.id)
        #expect(recovered.workload.edited == 2 && recovered.workload.received == 2 && recovered.workload.automatic == 1)
        #expect(recovered.suggestions.map(\.id) == [failed.job])
        #expect(recovered.suggestions.first?.savedWinner?.id == saved.job)
        #expect(service.rawPaths.count == 2 && Set(service.rawPaths).count == 2)
        #expect(service.receipts == [saved.job, failed.job])
        #expect(library.dates.count == 1)
        let db = try history()
        #expect(try await db.pending().isEmpty)
        #expect(try await db.suggestions().first?.savedWinner?.id == saved.job)
        #expect(try await ImportHistory(root: root, owner: UUID()).suggestions().isEmpty)
    }

    @Test func photosPermissionDoesNotBlockOptionalReviewAndCachedSaveNeedsNoDownload() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let card = Card()
        let approved = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        let review = PhotoChoice(pick: 1, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [approved, review]
        library.denyPermission = true
        service.onStatus = { [service] id in
            if id == service.jobs.first {
                return PhotoStatus(stage: .ranked, choices: [approved, review], shortlist: true)
            }
            return PhotoStatus(stage: .ready, pick: 0,
                               result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                               verdict: EditVerdict(decision: id == approved.job ? .save : .review, score: 9))
        }
        defer { service.onStatus = nil }
        model.read(.camera, source: card)
        try await until { !model.isRunning }
        let issue = try #require(model.issues.first)
        #expect(issue.id == approved.job && issue.issue.kind == .photos)
        #expect(try rawFiles().count == 2)
        #expect(model.suggestions.map(\.id) == [review.job])
        #expect(model.suggestions.first?.savedWinner == nil)
        #expect(library.dates.isEmpty && service.receipts == [review.job])
        let db = try history()
        #expect(FileManager.default.fileExists(atPath: db.deliveryURL(approved.job).path))
        #expect(try await db.takeReviewAlert()) // An unresolved save must not delay review.
        let downloads = service.events.count(where: { $0 == "download" })
        library.denyPermission = false
        model.resolveIssue(issue, recovery: .retry)
        try await until { !model.processing }
        #expect(model.issues.isEmpty)
        #expect(model.suggestions.first?.savedWinner?.id == approved.job)
        #expect(library.dates.count == 1 && service.receipts == [review.job, approved.job])
        #expect(service.events.count(where: { $0 == "download" }) == downloads)
        #expect(!FileManager.default.fileExists(atPath: db.deliveryURL(approved.job).path))
        #expect(try await db.lastReceipt()?.saved == 1)
        #expect(try await db.lastReceipt()?.suggestions == 1)

        let relaunched = ImportModel(service: service, library: library, root: root)
        await relaunched.resumeSaved()
        #expect(!relaunched.processing && relaunched.lastReceipt?.copied == 2)
        #expect(relaunched.lastReceipt?.saved == 1 && relaunched.suggestions.count == 1)
        #expect(relaunched.workingBytes > 0)
        #expect(try rawFiles().count == 2)
    }

    @Test func simultaneousResumeWakesOnlySubmitOneManifest() async throws {
        defer { clean() }
        let db = try history()
        let capture = CameraImport(service: service, destination: nil, history: db)
        _ = try await capture.run(source: Card(), copyOnly: true) { _ in }
        service.steps = [.selecting, .rejected]
        let model = ImportModel(service: service, library: library, root: root)
        async let first: Void = model.resumeSaved()
        async let second: Void = model.resumeSaved()
        async let third: Void = model.resumeSaved()
        _ = await (first, second, third)
        try await until { !model.processing }
        #expect(model.error == nil && service.jobs.count == 1)
        #expect(service.previews == [0, 1])
        #expect(try await db.pending().isEmpty)
    }

    @Test func diskFillsAfterFirstOriginalOnlyMissingBytesCountOnReconnect() async throws {
        defer { clean() }
        let card = Card()
        let db = try history()
        var capacity: Int64 = 1_000
        card.beforeRead = { file in
            if file.name == "winner.DNG" {
                capacity = 8
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let copy = CameraImport(service: service, destination: nil, history: db, capacity: { _ in capacity })
        do {
            _ = try await copy.run(source: card, copyOnly: true) { _ in }
            Issue.record("Expected a full disk during the second read")
        } catch ImportFailure.storage(let required, let free) {
            #expect(required == 123 && free == 8)
        }
        let first = try #require(try rawFiles().first)
        let bytes = try Data(contentsOf: first)
        #expect(card.downloads == ["first.ARW"])
        card.beforeRead = nil
        let next = try CameraImport(service: service, destination: nil, history: history(), capacity: { _ in 123 })
        let result = try await next.run(source: card, copyOnly: true) { _ in }
        #expect(result.safeToUnplug && card.downloads == ["first.ARW", "winner.DNG"])
        #expect(try rawFiles().count == 2)
        #expect(try Data(contentsOf: first) == bytes)
    }

    @Test func capacityBlocksOnlyBeforeAnImpossibleCopyAndLeavesCardAlone() async throws {
        defer { clean() }
        let card = Card()
        let db = try history()
        let tooSmall = CameraImport(service: service, destination: library, history: db, capacity: { _ in 10 })
        do {
            _ = try await tooSmall.run(source: card, copyOnly: true) { _ in }
            Issue.record("Storage admission must fail before reading")
        } catch ImportFailure.storage(let required, let free) {
            #expect(required == 246 && free == 10)
        }
        #expect(card.downloads.isEmpty && service.events.isEmpty)
        #expect(try await db.pending().isEmpty)
        let enough = CameraImport(service: service, destination: library, history: db,
                                  capacity: { _ in 10_000 })
        let result = try await enough.run(source: card, copyOnly: true) { _ in }
        #expect(result.safeToUnplug && card.downloads.count == 2)
        #expect(try await db.lastReceipt()?.copied == 2)
        let originals = try rawFiles().map { ($0, try Data(contentsOf: $0)) }
        let extra = Card()
        extra.files = [file("extra.ARW", 99), file("extra.JPG", 99)]
        do {
            _ = try await tooSmall.run(source: extra, copyOnly: true) { _ in }
            Issue.record("Full storage must preserve the first card and leave the second alone")
        } catch ImportFailure.storage(let required, let free) {
            #expect(required == 123 && free == 10)
        }
        #expect(extra.downloads.isEmpty && originals.count == 2)
        for (url, bytes) in originals { #expect(try Data(contentsOf: url) == bytes) }
    }

    @Test func serverWorkloadSurvivesPauseReplugAndRelaunchUntilFreshWorkArrives() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        let card = Card()
        card.files = (0..<4).flatMap { [file("shot\($0).ARW", 5), file("shot\($0).JPG", 5)] }
        let picks = (0..<4).map { PhotoChoice(pick: $0, score: nil, auto: nil, job: UUID()) }
        let first = picks[0].job, active = picks[1].job, queued = picks[2].job, waiting = picks[3].job
        service.shortlist = true
        service.choices = picks
        var finish = false
        service.onRaw = { id in
            if id == waiting { while !finish { try await Task.sleep(for: .milliseconds(5)) } }
        }
        service.onStatus = { [service] id in
            if id == service.jobs.first { return PhotoStatus(stage: .ranked, choices: picks, shortlist: true) }
            if id == first {
                return PhotoStatus(stage: .ready, pick: 0, result: "\(service.userID)/\(id)/result.jpg".lowercased(),
                                   verdict: EditVerdict(decision: .review, score: 9))
            }
            if finish { return PhotoStatus(stage: .rejected) }
            if id == waiting && !service.rawCompleted.contains(id) {
                return PhotoStatus(stage: .needRaw, pick: 0, raw: "\(service.userID)/\(id)/raw/0.arw".lowercased())
            }
            return PhotoStatus(stage: id == active ? .developing : .needRaw, pick: 0)
        }
        defer { model.stop(); service.onStatus = nil; service.onRaw = nil }
        model.read(.camera, source: card)
        try await until { model.suggestions.count == 1 && service.receipts == [first] && service.rawActive == 1 }
        service.queueSnapshot = [first: .edited, active: .active, queued: .queued, waiting: .waiting, UUID(): .active]
        await model.refreshEditQueue()
        let group = try #require(model.workload.id)
        #expect(model.queueCurrent && model.queuedEdits == 1 && model.activeEdits == 1)
        #expect(model.waitingEdits == 1 && model.blockedEdits == 0)
        #expect(model.workload.edited == 1 && model.workload.edits == 4 && model.workload.received == 1)
        #expect(service.queueQueries.last == Set([active, queued, waiting]))
        model.stop()
        try await until { !model.isRunning }
        let resumed = ImportModel(service: service, library: library, root: root)
        defer { resumed.stop() }
        await resumed.resumeSaved()
        #expect(resumed.stopped && resumed.workload.id == group && resumed.workload.edited == 1)
        #expect(resumed.workload.ranked == 1 && resumed.workload.previews == 4)
        service.queueSnapshot[active] = .edited
        await resumed.refreshEditQueue()
        await resumed.refreshEditQueue()
        #expect(!resumed.processing && resumed.activeEdits == 0 && resumed.queuedEdits == 1)
        #expect(resumed.workload.edited == 2 && resumed.workload.received == 1)
        service.offline = true
        await resumed.refreshEditQueue()
        #expect(!resumed.queueCurrent && resumed.queueUnavailable && resumed.workload.edited == 2 && resumed.workload.id == group)
        service.offline = false
        let again = ImportModel(service: service, library: library, root: root)
        defer { again.stop() }
        await again.resumeSaved()
        #expect(again.workload.edited == 2 && again.workload.edits == 4 && again.workload.received == 1)
        let other = try ImportHistory(root: root, owner: UUID())
        #expect(try await other.workload().id == nil)
        again.start(.camera, restored: true)
        try await until { service.rawActive == 1 }
        let second = Card()
        second.files = card.files + [file("added.ARW", 50), file("added.JPG", 50)]
        again.read(.camera, source: second)
        try await until { !again.copying && service.jobs.count == 2 }
        #expect(second.downloads == ["added.ARW"])
        #expect(again.workload.id == group && again.workload.bursts == 2 && again.workload.frames == 5)
        let initial = try #require(service.parts[service.jobs[0]])
        let added = try #require(service.parts[service.jobs[1]])
        #expect(initial.batch != added.batch && initial.part.count == 1 && added.part.count == 1)
        service.pins = [added.batch: [first]]
        await again.refreshFocus()
        #expect(again.suggestions.first?.highlighted == false)
        service.pins = [initial.batch: [first]]
        await again.refreshFocus()
        #expect(again.suggestions.first?.highlighted == true)
        finish = true
        try await until { !again.isRunning }
        #expect(again.error == nil && again.workload.edited == 4 && again.workload.edits == 4)
        #expect(again.workload.received == 1 && again.workload.ranked == 2)
        again.read(.camera, source: second)
        try await until { !again.copying }
        #expect(again.workload.id == group && again.workload.edited == 4)
        let fresh = Card()
        fresh.files = [file("fresh.ARW", 80), file("fresh.JPG", 80)]
        again.read(.camera, source: fresh)
        try await until { !again.isRunning && service.jobs.count == 3 }
        #expect(again.workload.id != group && again.workload.edits == 0 && again.workload.received == 0)
        #expect(again.workload.ranked == 1 && again.workload.frames == 1)
        #expect(again.suggestions.map(\.id) == [first] && service.receipts == [first])
    }

    @Test func finishedImportSummaryYieldsToNewCopyFailureAndPause() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        defer { model.stop() }
        let pick = PhotoChoice(pick: 0, score: nil, auto: nil, job: UUID())
        service.shortlist = true
        service.choices = [pick]
        service.verdicts[pick.job] = EditVerdict(decision: .review, score: 8)
        service.steps = [.ranked, .childReady, .childReady]
        model.read(.camera, source: Card())
        try await until { !model.isRunning && model.progress.stage == .finished }
        #expect(model.suggestions.count == 1 && model.showsImportCompletion)

        let next = Card()
        next.files += [file("next.ARW", 100), file("next.JPG", 100)]
        next.truncate = "next.ARW"
        model.read(.camera, source: next)
        #expect(model.copying && !model.showsImportCompletion)
        try await until { model.copyError != nil }
        #expect(model.progress.stage == .finished && !model.showsImportCompletion)

        model.read(.camera, source: next)
        model.stop()
        #expect(model.stopped && !model.isRunning && !model.showsImportCompletion)
    }

    @Test func explicitPauseSurvivesRelaunchAndResumeDoesNotReupload() async throws {
        defer { clean() }
        let model = ImportModel(service: service, library: library, root: root)
        let card = Card()
        var release = false
        service.onStatus = { _ in PhotoStatus(stage: release ? .rejected : .selecting) }
        defer { service.onStatus = nil }
        model.read(.camera, source: card)
        try await until { model.progress.stage == .selecting }
        model.stop()
        try await until { !model.isRunning }
        #expect(model.stopped)
        model.cameraRemoved()
        model.read(.camera, source: card)
        #expect(!model.copying && !model.processing)
        let next = ImportModel(service: service, library: library, root: root)
        await next.resumeSaved()
        #expect(next.stopped && !next.processing)
        #expect(next.lastReceipt?.copied == 2)
        #expect(try rawFiles().count == 2)
        release = true
        next.start(.camera, restored: true)
        try await until { !next.processing }
        #expect(!next.stopped && service.jobs.count == 1 && service.previews == [0, 1])
        #expect(try rawFiles().count == 2)
        #expect(try await history().pending().isEmpty)
    }

    @Test func refusesUnrelatedStoragePathsAndBrokenResults() async throws {
        defer { clean() }
        service.steps = [.wrongPath, .ready]
        let card = Card()
        await #expect(throws: PhotoServiceError.self) { try await importer().run(source: card) { _ in } }
        #expect(service.rawPaths.isEmpty)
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
    var reads = [String]()
    var failPreview: String?
    var busy = false
    var disconnects = 0
    var truncate: String?
    var onRead: (() -> Void)?
    var beforeRead: ((CameraFile) async throws -> Void)?
    var fixture: [String: URL] = [:]

    func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
        CameraCatalog(name: "Test card", files: files)
    }

    func disconnect() { disconnects += 1 }

    func preview(_ file: CameraFile, to directory: URL) async throws -> URL? {
        #expect(!busy)
        reads.append(file.name)
        if file.name == failPreview { throw USBError.incomplete(file.name) }
        #expect(file.fileExtension == "jpg")
        return Bundle.main.url(forResource: "Sailboat", withExtension: "jpg")
    }

    func download(_ file: CameraFile, to directory: URL) async throws -> URL {
        #expect(!busy)
        busy = true
        defer { busy = false }
        reads.append(file.name)
        onRead?()
        try await beforeRead?(file)
        try Task.checkCancellation()
        await Task.yield()
        downloads.append(file.name)
        let url = directory.appendingPathComponent(file.name)
        if let sample = fixture[file.name] {
            try FileManager.default.copyItem(at: sample, to: url)
            return url
        }
        try Data(repeating: file.name == "winner.DNG" ? 42 : 21, count: file.name == truncate ? 90 : 123).write(to: url)
        return url
    }
}

private enum SaveError: Error { case denied }

@MainActor
private final class Library: PhotoDestination {
    var dates = [Date?]()
    var saved = [URL]()
    var fail = false
    var denyPermission = false
    var cancelAfterSave = false
    var onSave: ((URL) async throws -> Void)?

    func prepare() async throws {
        if denyPermission { throw PhotoLibrary.AccessDenied() }
    }
    func save(_ jpeg: URL, capturedAt: Date?) async throws {
        if fail { throw SaveError.denied }
        try await onSave?(jpeg)
        saved.append(jpeg)
        dates.append(capturedAt)
        if cancelAfterSave { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

@MainActor
private final class Server: PhotoService {
    enum Step {
        case previews, selecting, needRaw, received, developing, ready, failed, saved, wrongPath
        case ranked, childReady, rejected
    }
    var userID = UUID()
    var steps: [Step] = [.selecting, .needRaw, .received, .developing, .ready]
    var jobs = [UUID]()
    var formatsByJob = [UUID: [String]]()
    var choices = [PhotoChoice]()
    var shortlist = false
    var verdicts = [UUID: EditVerdict]()
    var decisions = [UUID: ReviewChoice]()
    var dismissals = [UUID]()
    func pendingChoices(_ jobs: Set<UUID>) async throws -> [UUID: ReviewChoice] {
        if offline { throw URLError(.notConnectedToInternet) }
        return decisions.filter { jobs.contains($0.key) }
    }
    var beforeChoice: (() -> Void)?
    func requestChoice(_ choice: ReviewChoice, job: UUID, batch: UUID) async throws -> String {
        beforeChoice?()
        if offline { throw URLError(.notConnectedToInternet) }
        if receipts.contains(job) && events.contains("verified") { return "saved" }
        if choice == .dismiss && decisions[job] == .keep { throw PhotoServiceError.http(400) }
        decisions[job] = choice
        return "pending"
    }
    var receipts = [UUID]()
    var cancelled = [UUID]()
    var receiptStage = PhotoStatus.Stage.saved
    var events = [String]()
    var formats = [String]()
    var previews = [Int]()
    var rawPaths = [String]()
    var rawActive = 0
    var peakRawUploads = 0
    var rawCompleted = Set<UUID>()
    var offline = false
    var dropPreview = false
    var dropRaw = false
    var dropReceipt = false
    var brokenJPEG = false
    var parts = [UUID: (batch: UUID, part: PhotoBatchPart)]()
    var pins = [UUID: [UUID]]()
    func beginBatch(job: UUID, formats: [String], batch: UUID, part: PhotoBatchPart) async throws -> PhotoStatus {
        parts[job] = (batch, part)
        return try await begin(job: job, formats: formats)
    }
    func reviewFocus(_ batches: Set<UUID>) async throws -> [UUID: [UUID]] { pins }
    var queueSnapshot = [UUID: PhotoEditState]()
    var queueQueries = [Set<UUID>]()
    func editQueue(_ jobs: Set<UUID>) async throws -> [UUID: PhotoEditState] {
        queueQueries.append(jobs)
        if offline { throw URLError(.notConnectedToInternet) }
        return queueSnapshot.filter { jobs.contains($0.key) }
    }
    var onBegin: (() -> Void)?
    var onStatus: ((UUID) throws -> PhotoStatus)?
    var onKeep: ((UUID, Int) -> PhotoStatus)?
    var onRaw: ((UUID) async throws -> Void)?
    var onPreview: ((UUID, Int) async throws -> Void)?
    var previewActive = 0
    var resumeCalls = 0
    var refuseGlobalResume = false
    var usage = PhotoTransferUsage()
    var onDownload: ((String) async throws -> Void)?
    var onReceipt: (() async throws -> Void)?
    var onRetry: ((UUID) throws -> PhotoStatus)?

    func resumeTransfers() async throws {
        resumeCalls += 1
        if refuseGlobalResume { throw URLError(.timedOut) }
    }

    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus {
        onBegin?()
        jobs.append(job)
        formatsByJob[job] = formats
        events.append("begin")
        if offline { throw URLError(.notConnectedToInternet) }
        self.formats = formats
        return PhotoStatus(stage: .previews, missing: Array(formats.indices))
    }

    func keep(job: UUID, pick: Int) async throws -> PhotoStatus {
        events.append("keep\(pick)")
        if let onKeep { return onKeep(job, pick) }
        guard job == jobs.first, formats.indices.contains(pick),
              let choice = choices.first(where: { $0.pick == pick }) else { throw PhotoServiceError.invalidResponse }
        if offline { throw URLError(.notConnectedToInternet) }
        let path = "\(userID)/\(choice.job)/raw/0.\(formats[pick])".lowercased()
        return PhotoStatus(stage: .needRaw, pick: 0, raw: path)
    }

    func status(job: UUID) async throws -> PhotoStatus {
        events.append("status")
        if let onStatus { return try onStatus(job) }
        let prefix = "\(userID)/\(job)/".lowercased()
        guard !steps.isEmpty else { throw PhotoServiceError.invalidResponse }
        switch steps.removeFirst() {
        case .ranked: return PhotoStatus(stage: .ranked, choices: choices, shortlist: shortlist)
        case .childReady: return PhotoStatus(stage: .ready, pick: 0, result: prefix + "result.jpg", verdict: verdicts[job])
        case .rejected: return PhotoStatus(stage: .rejected)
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
        previewActive += 1
        defer { previewActive -= 1 }
        try await onPreview?(job, index)
        usage.previewUploaded += Int64(data.count)
        if index == 0, dropPreview { throw URLError(.networkConnectionLost) }
        usage.confirmed.received(Int64(data.count), start: 1, end: 2, startedOn: 1, finishedOn: 1)
    }

    func uploadRAW(_ url: URL, path: String, remaining: @MainActor (Int64) -> Void) async throws {
        remaining(PhotoTrace.size(url) ?? 0)
        events.append("raw")
        rawPaths.append(path)
        rawActive += 1
        peakRawUploads = max(peakRawUploads, rawActive)
        defer { rawActive -= 1 }
        if choices.isEmpty && onKeep == nil && !shortlist { #expect(try Data(contentsOf: url) == Data(repeating: 42, count: 123)) }
        let id = try #require(UUID(uuidString: String(path.split(separator: "/")[1])))
        try await onRaw?(id)
        if dropRaw { throw URLError(.timedOut) }
        let count = PhotoTrace.size(url) ?? 0
        usage.rawUploaded += count
        usage.confirmed.received(count, start: 2, end: 3, startedOn: 1, finishedOn: 1, raw: true)
        remaining(0)
        rawCompleted.insert(id)
    }

    func download(path: String, to: URL) async throws {
        events.append("download")
        try await onDownload?(path)
        if brokenJPEG { try Data("bad".utf8).write(to: to); return }
        let sample = try #require(Bundle.main.url(forResource: shortlist ? "Peaks" : "Sailboat", withExtension: "jpg"))
        try FileManager.default.copyItem(at: sample, to: to)
        let size = Int64((try? to.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        usage.downloaded += size
        usage.completedEditBytes += size
        usage.completedEdits += 1
    }

    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus {
        events.append(action.rawValue)
        switch action {
        case .available: return PhotoStatus(stage: .ready, choice: decisions[job])
        case .dismissed:
            dismissals.append(job)
            return PhotoStatus(stage: .cancelled)
        case .saved, .verified:
            receipts.append(job)
            try await onReceipt?()
            if dropReceipt { throw URLError(.networkConnectionLost) }
            return PhotoStatus(stage: receiptStage)
        case .retry: return try onRetry?(job) ?? PhotoStatus(stage: .rejected)
        case .cancelled:
            cancelled.append(job)
            return PhotoStatus(stage: .cancelled)
        }
    }
}
