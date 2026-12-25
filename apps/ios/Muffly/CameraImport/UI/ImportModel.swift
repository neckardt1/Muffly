import Observation
import UIKit

@MainActor @Observable
final class ImportModel {
    enum Input: Equatable {
        case camera, sample, folder(URL)
    }

    private(set) var progress = ImportProgress()
    private(set) var input = Input.camera
    private(set) var error: String?
    private(set) var isRunning = false
    private(set) var isStopping = false
    private(set) var activity = ImportActivity()
    private(set) var needsSettings = false
    private(set) var recoveryHint: String?
    private(set) var stopped = false
    private var task: Task<Void, Never>?
    private var runID = UUID()
    let account = PhotoAccount()
    private(set) var cameraFolder: CameraFolder
    private let testService: PhotoService?
    private let root: URL
    private(set) var cardHint: String?
    var signedIn: Bool { account.userID != nil || testService != nil }
    var needsSignIn: Bool { !signedIn && input != .sample }
    var previewOnly: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-SampleSave") { return false }
        #endif
        return input == .sample
    }

    init(cameraFolder: CameraFolder? = nil, service: PhotoService? = nil,
         root: URL = URL.applicationSupportDirectory.appendingPathComponent("Photography")) {
        self.root = root
        testService = service
        self.cameraFolder = cameraFolder ?? CameraFolder(owner: account.userID)
    }

    func accountChanged() {
        task?.cancel()
        runID = UUID()
        UIApplication.shared.isIdleTimerDisabled = false
        isRunning = false
        cameraFolder = CameraFolder(owner: account.userID)
        activity = ImportActivity()
        start(.camera)
    }

    var waiting: Bool {
        guard signedIn, input == .camera, progress.stage == .connecting, error == nil else { return false }
        switch activity.source {
        case .opening, .cataloging, .scanning: return false
        default: return true
        }
    }

    var title: String {
        if needsSignIn { return "Sign in to import" }
        if isStopping { return "Stopping import" }
        if stopped { return "Import stopped" }
        if error != nil { return "Import paused" }
        if waiting, let name = cameraFolder.name {
            switch cameraFolder.availability {
            case .unchecked, .available: return "Checking \(name)"
            case .missing: return "Waiting for \(name)"
            case .denied: return "Folder access denied"
            case .unavailable: return "Can’t open \(name)"
            }
        }
        if progress.stage == .finished {
            if progress.total == 0 && progress.rawFiles == 0 { return "No RAW photos" }
            if progress.total == 0 { return "Up to date" }
            if progress.picked == 0 { return previewOnly ? "No picks" : "No photos saved" }
            let count = progress.picked
            return "\(count) \(count == 1 ? "photo" : "photos") " + (previewOnly ? "picked" : "saved")
        }
        return activity.source?.title ?? progress.operation
    }

    // A quiet USB browser is normal. Only time operations that owe us a response.
    func delay(at now: Date) -> Int? {
        if waiting, cameraFolder.name != nil {
            guard let started = cameraFolder.checkingSince else { return nil }
            return activity.delay(at: now, checkingSince: started)
        }
        return isRunning ? activity.delay(at: now) : nil
    }

    func activate() {
        guard !isRunning, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        #if targetEnvironment(simulator)
        // Keep the results visible when coming back from the simulated Photos app.
        guard input != .sample || progress.stage != .finished else { return }
        if ProcessInfo.processInfo.arguments.contains("-SamplePreview") || ProcessInfo.processInfo.arguments.contains("-SampleSave") {
            start(.sample)
            return
        }
        #endif
        start(.camera)
    }

    func forgetFolder() {
        cameraFolder.forget()
        activity.record("Saved folder removed")
        if waiting { start(.camera) }
    }

    func pickerFailed(_ error: Error) {
        activity.record("Files · " + error.localizedDescription, issue: true)
    }

    // SwiftUI cancels this task when the app leaves the foreground or the picker opens.
    // A card may mount several seconds after the phone notices a USB connection.
    func watchFolder() async {
        while !Task.isCancelled, signedIn, cameraFolder.name != nil {
            if !isRunning, input != .sample {
                let previous = cameraFolder.availability
                let id = runID
                let url = await cameraFolder.nextConnection()
                guard !Task.isCancelled else { return }
                if id == runID, let name = cameraFolder.name {
                    let status = cameraFolder.availability
                    if previous != status {
                        if case .unavailable(let reason) = status {
                            activity.record("\(name) · \(reason)", issue: true)
                        } else {
                            activity.record("\(name) · \(status.label)", issue: status == .denied)
                        }
                    }
                    if let url { start(.folder(url), restored: true) }
                }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    func start(_ input: Input, restored: Bool = false, recovery: CameraImport.Recovery? = nil) {
        guard !isRunning || waiting else { return }
        let previous = task
        previous?.cancel()
        let id = UUID()
        runID = id
        self.input = input
        error = nil
        needsSettings = false
        recoveryHint = nil
        stopped = false
        isStopping = false
        progress = ImportProgress()
        cardHint = nil
        if needsSignIn {
            isRunning = false
            task = nil
            activity.finish("Sign in to resume your private import queue")
            return
        }
        switch input {
        case .camera: activity.begin("Starting camera import")
        case .sample: activity.begin("Starting sample preview")
        case .folder(let url):
            progress.sourceName = url.lastPathComponent
            activity.begin((restored ? "Reopened " : "Selected ") + url.lastPathComponent)
        }
        isRunning = true
        task = Task {
            // Finish closing any open USB session before starting another import.
            await previous?.value
            guard id == runID else { return }
            defer {
                if id == runID {
                    UIApplication.shared.isIdleTimerDisabled = false
                    isRunning = false
                    isStopping = false
                    task = nil
                }
            }
            do {
                try Task.checkCancellation()
                if case .folder(let url) = input {
                    UIApplication.shared.isIdleTimerDisabled = true
                    if !restored { await cameraFolder.remember(url) }
                    try Task.checkCancellation()
                }
                try await run(input, id: id, recovery: recovery)
            } catch {
                guard id == runID else { return }
                if Task.isCancelled {
                    stopped = true
                    self.error = input == .sample ? "The preview was canceled." : "Start again to continue with the remaining shots."
                    activity.finish("Import stopped")
                } else {
                    if case USBError.accessDenied = error { needsSettings = true }
                    if error is PhotoLibrary.AccessDenied { needsSettings = true }
                    self.error = error.localizedDescription
                    let underlying = error as NSError
                    if underlying.domain == NSCocoaErrorDomain && underlying.code == NSFileWriteOutOfSpaceError {
                        recoveryHint = "Free up storage on your iPhone and retry."
                    } else if progress.stage == .recording && progress.filename != nil && input != .sample {
                        recoveryHint = "The last edit was saved to Photos. Retrying could save another copy."
                    } else if case .folder = input, [.connecting, .transferring].contains(progress.stage) {
                        recoveryHint = "Check that the card appears in Files, then select the same folder again."
                    }
                    activity.finish("\(error.localizedDescription) (\(underlying.domain) \(underlying.code))", issue: true)
                }
            }
        }
    }

    private func run(_ input: Input, id: UUID, recovery: CameraImport.Recovery?) async throws {
        let sample = input == .sample
        let service: PhotoService
        if sample {
            service = SimulatedPhotoService()
        } else if let testService {
            service = testService
        } else {
            guard let owner = account.userID else { throw PhotoAccount.Failure.expired }
            service = SupabasePhotoService(userID: owner) { [account] refresh in
                try await account.token(for: owner, forceRefresh: refresh)
            }
        }

        let history = try ImportHistory(root: sample ? FileManager.default.temporaryDirectory : root,
                                        owner: service.userID)
        defer { if sample { try? FileManager.default.removeItem(at: history.directory) } }
        let pipeline = CameraImport(service: service, destination: previewOnly ? nil : PhotoLibrary(), history: history,
                                    pollInterval: sample ? .milliseconds(650) : .seconds(3))
        let report: (ImportProgress) -> Void = { [self] state in
            guard id == runID else { return }
            activity.update(from: progress, to: state, preview: previewOnly)
            UIApplication.shared.isIdleTimerDisabled = ![.finished, .offline].contains(state.stage)
            progress = state
        }

        // A finished JPEG or lost receipt should never have to wait for the card to mount.
        if input == .camera {
            do {
                let result = try await pipeline.run(source: nil, recovery: recovery, update: report)
                if result.stage == .finished { return }
            } catch ImportFailure.needsCard(let file) {
                cardHint = "Reconnect the original card for " + file + "."
                activity.record(cardHint ?? "")
            }
            try Task.checkCancellation()
            progress.stage = .connecting
            UIApplication.shared.isIdleTimerDisabled = false
            if let name = cameraFolder.name {
                activity.record("Watching saved folder · " + name)
                cameraFolder.rearm()
                return
            }
            #if targetEnvironment(simulator)
            activity.receive(.browsing)
            return
            #endif
        }
        _ = try await pipeline.run(source: source(for: input, run: id), update: report)
    }

    func stop() {
        isStopping = true
        activity.record("Stop requested")
        task?.cancel()
    }

    private func source(for input: Input, run id: UUID) -> CameraSource {
        let report: @MainActor @Sendable (SourceActivity) -> Void = { [weak self] event in
            guard let self, id == self.runID, !self.isStopping else { return }
            self.activity.receive(event)
            if !self.waiting { UIApplication.shared.isIdleTimerDisabled = true }
        }
        switch input {
        case .camera:
            return USBCameraSource(onActivity: report)
        case .folder(let directory): return FolderSource(directory: directory, onActivity: report)
        case .sample: return SimulatedCameraSource()
        }
    }
}
