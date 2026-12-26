import Foundation
import Testing
@testable import Muffly

struct FolderTests {
    @MainActor
    @Test func readsNestedCardFoldersAndLeavesOriginalsAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("DCIM/100MSDCF")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var activity: [SourceActivity] = []
        let source = FolderSource(directory: root) { activity.append($0) }
        defer { source.disconnect() }

        let camera = SimulatedCameraSource()
        defer { camera.disconnect() }
        let files = try await camera.connect().files
        for file in files {
            _ = try await camera.download(file, to: folder)
        }
        try Data().write(to: folder.appendingPathComponent("VIDEO.MP4"))
        let catalog = try await source.connect()
        let shots = Shot.unprocessed(catalog.files, excluding: [])
        #expect(catalog.files.count == 6)
        #expect(activity.first == .scanning(files: 0, filename: nil))
        #expect(activity.last == .scanning(files: 6, filename: nil))
        let filenames = activity.compactMap { event -> String? in
            if case .scanning(_, let filename) = event { return filename }
            return nil
        }
        #expect(!filenames.isEmpty)
        #expect(Set(filenames).isSubset(of: Set(catalog.files.map(\.name))))
        #expect(Shot.bursts(shots).map(\.count) == [3])
        let pair = try #require(shots.first { $0.original.isRAW })
        #expect(pair.companion != nil)
        let copy = try await source.download(pair.original, to: root)
        let original = folder.appendingPathComponent(pair.original.name)
        #expect(copy != original)
        #expect(FileManager.default.contentsEqual(atPath: copy.path, andPath: original.path))

        // On reconnect, a known RAW must still suppress its unreviewed companion.
        let reconnect = FolderSource(directory: root)
        defer { reconnect.disconnect() }
        let known = Set([pair.original.id])
        let second = try await reconnect.connect(skippingMetadataFor: known)
        let cached = try #require(second.files.first { $0.id == pair.original.id })
        #expect(cached.capturedAt == nil)
        #expect(second.files.contains { $0.capturedAt != nil })
        let remaining = Shot.unprocessed(second.files, excluding: known)
        #expect(Set(remaining.flatMap(\.ids)).isDisjoint(with: pair.ids))
    }

    @MainActor
    @Test func selectingDifferentCardFolderDepthsDoesNotReimportKnownFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dcim = root.appendingPathComponent("DCIM")
        let subfolder = dcim.appendingPathComponent("100MSDCF")
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let original = subfolder.appendingPathComponent("DSC01234.ARW")
        try Data([1, 2, 3]).write(to: original)

        let card = FolderSource(directory: root)
        let first = try #require(try await card.connect().files.first)
        card.disconnect()
        for folder in [dcim, subfolder] {
            let selected = FolderSource(directory: folder)
            let catalog = try await selected.connect(skippingMetadataFor: [first.id])
            selected.disconnect()
            #expect(catalog.files.first?.id == first.id)
            #expect(Shot.unprocessed(catalog.files, excluding: [first.id]).isEmpty)
        }
    }
}
