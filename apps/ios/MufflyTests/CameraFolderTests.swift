import Foundation
import Testing
@testable import Muffly

@MainActor
struct CameraFolderTests {
    private func withCard(_ test: (URL, UserDefaults) async throws -> Void) async throws {
        let suite = "CameraFolderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await test(root, defaults)
    }

    @Test func selectionCountsAsThisImportAndRelaunchFindsTheFolderOnce() async throws {
        try await withCard { root, defaults in
            let dcim = root.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            // A local test directory is readable without a Files security scope.
            let initial = CameraFolder(defaults: defaults)
            await initial.remember(dcim)
            #expect(initial.name == "DCIM")
            #expect(await initial.nextConnection() == nil)

            let relaunched = CameraFolder(defaults: defaults)
            #expect(relaunched.availability == .unchecked)
            #expect(relaunched.lastChecked == nil)
            let first = await relaunched.nextConnection()
            #expect(first?.resolvingSymlinksInPath().path == dcim.resolvingSymlinksInPath().path)
            #expect(relaunched.availability == .available)
            #expect(relaunched.checkCount == 1)
            #expect(relaunched.checkingSince == nil)
            #expect(relaunched.lastChecked != nil)
            #expect(await relaunched.nextConnection() == nil)
            #expect(relaunched.availability == .available)
            #expect(relaunched.checkCount == 2)
            relaunched.rearm()
            #expect(relaunched.availability == .unchecked)
            #expect(relaunched.checkCount == 0)
            let rescan = await relaunched.nextConnection()
            #expect(rescan?.resolvingSymlinksInPath().path == dcim.resolvingSymlinksInPath().path)
            #expect(await relaunched.nextConnection() == nil)
        }
    }

    @Test func rememberedFolderBelongsToTheSignedInAccount() async throws {
        try await withCard { root, defaults in
            let owner = UUID()
            let dcim = root.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            await CameraFolder(defaults: defaults, owner: owner).remember(dcim)
            #expect(CameraFolder(defaults: defaults, owner: UUID()).name == nil)
            #expect(CameraFolder(defaults: defaults, owner: owner).name == "DCIM")
        }
    }

    @Test func remembersOnlyCameraFoldersAndForgetsAcrossLaunches() async throws {
        try await withCard { root, defaults in
            let dcim = root.appendingPathComponent("dCiM")
            let nested = dcim.appendingPathComponent("100MSDCF")
            let other = root.appendingPathComponent("DCIM-backup")
            for directory in [nested, other] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let folder = CameraFolder(defaults: defaults)
            await folder.remember(other)
            #expect(folder.name == nil)
            await folder.remember(dcim)
            #expect(folder.name == "dCiM")
            await folder.remember(nested)
            await folder.remember(other)

            let relaunched = CameraFolder(defaults: defaults)
            #expect(relaunched.name == "100MSDCF")
            let restored = await relaunched.nextConnection()
            #expect(restored?.resolvingSymlinksInPath().path == nested.resolvingSymlinksInPath().path)
            relaunched.forget()
            #expect(relaunched.name == nil)
            #expect(relaunched.availability == .unchecked)
            #expect(relaunched.checkCount == 0)
            #expect(relaunched.lastChecked == nil)
            let forgotten = CameraFolder(defaults: defaults)
            #expect(forgotten.name == nil)
            #expect(await forgotten.nextConnection() == nil)
        }
    }

    @Test func missingCardKeepsItsBookmarkAndReconnectionTriggersOnce() async throws {
        try await withCard { root, defaults in
            let dcim = root.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            let folder = CameraFolder(defaults: defaults)
            await folder.remember(dcim)
            try FileManager.default.removeItem(at: dcim)
            #expect(await folder.nextConnection() == nil)
            #expect(folder.availability == .missing)
            #expect(folder.failureDetail?.contains("NSCocoaErrorDomain") == true ||
                    folder.failureDetail?.contains("NSPOSIXErrorDomain") == true)
            #expect(folder.checkCount == 1)
            #expect(folder.checkingSince == nil)
            #expect(folder.lastChecked != nil)
            #expect(CameraFolder(defaults: defaults).name == "DCIM")

            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            let reconnected = await folder.nextConnection()
            #expect(folder.availability == .available)
            #expect(folder.failureDetail == nil)
            #expect(folder.checkCount == 2)
            #expect(reconnected?.resolvingSymlinksInPath().path == dcim.resolvingSymlinksInPath().path)
            #expect(await folder.nextConnection() == nil)
        }
    }

    @Test func distinguishesMissingAndDeniedFromOtherReadErrors() {
        #expect(CameraFolder.Availability.failure(CocoaError(.fileReadNoSuchFile)) == .missing)
        #expect(CameraFolder.Availability.failure(CocoaError(.fileReadNoPermission)) == .denied)
        #expect(CameraFolder.Availability.failure(POSIXError(.EACCES)) == .denied)
        let unknown = NSError(domain: "Other", code: NSFileReadNoPermissionError,
                              userInfo: [NSLocalizedDescriptionKey: "Provider unavailable"])
        #expect(CameraFolder.Availability.failure(unknown) == .unavailable("Provider unavailable"))
    }

    @Test func cancellingAProbeDoesNotCountOrConsumeTheConnection() async throws {
        try await withCard { root, defaults in
            let dcim = root.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            let folder = CameraFolder(defaults: defaults)
            await folder.remember(dcim)
            folder.rearm()
            let probe = Task { await folder.nextConnection() }
            probe.cancel()
            #expect(await probe.value == nil)
            #expect(folder.checkingSince == nil)
            #expect(folder.lastChecked == nil)
            #expect(folder.checkCount == 0)
            #expect(await folder.nextConnection() != nil)
        }
    }

    @Test func waitingAppAutomaticallyScansTheSavedCardWhenItAppears() async throws {
        try await withCard { root, defaults in
            let dcim = root.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            let setup = CameraFolder(defaults: defaults)
            await setup.remember(dcim)
            try FileManager.default.removeItem(at: dcim)

            // An empty test card exercises the real import without requesting Photos access.
            let model = ImportModel(cameraFolder: CameraFolder(defaults: defaults),
                                    service: SimulatedPhotoService(), root: root)
            model.start(.camera)
            #expect(model.waiting)
            let monitor = Task { await model.watchFolder() }
            defer { monitor.cancel() }
            try await Task.sleep(for: .milliseconds(100))
            #expect(model.waiting)
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            for _ in 0..<100 where model.progress.stage != .finished && model.error == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(model.error == nil)
            #expect(model.progress.stage == .finished)
            #expect(model.progress.sourceName == "DCIM")
            #expect(model.progress.total == 0)
        }
    }
}
