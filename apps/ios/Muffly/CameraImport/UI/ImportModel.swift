import Observation
import UIKit

@MainActor @Observable
final class ImportModel {
    // One queue consumer for the shell, background wakes and USB/Files.
    static let shared = ImportModel()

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
    let account: PhotoAccount
    private(set) var cameraFolder: CameraFolder
    private let testService: PhotoService?
    private let library: any PhotoDestination
    private let root: URL
    private(set) var cardHint: String?
    private var history: ImportHistory?
    private var sampleService: SimulatedPhotoService?
    private(set) var suggestions: [PhotoSuggestion] = []
    private(set) var reviewError: String?
    private(set) var deciding = false

    var canDecide: Bool { !deciding && (!isRunning || waiting) }

    var signedIn: Bool { account.userID != nil || testService != nil }
    var needsSignIn: Bool { !signedIn && input != .sample }
    var previewOnly: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-SampleSave") { return false }
        #endif
        return input == .sample
    }

    init(account: PhotoAccount? = nil, cameraFolder: CameraFolder? = nil, service: PhotoService? = nil,
         library: any PhotoDestination = PhotoLibrary(),
         root: URL = URL.applicationSupportDirectory.appendingPathComponent("Photography")) {
        let account = account ?? PhotoAccount()
        self.account = account
        self.root = root
        self.library = library
        testService = service
        self.cameraFolder = cameraFolder ?? CameraFolder(owner: account.userID)
    }

    func accountChanged(openCamera: Bool) {
        task?.cancel()
        runID = UUID()
        UIApplication.shared.isIdleTimerDisabled = false
        isRunning = false
        isStopping = false
        stopped = false
        error = nil
        cardHint = nil
        progress = ImportProgress()
        cameraFolder = CameraFolder(owner: account.userID)
        history = nil
        suggestions = []
        reviewError = nil
        activity = ImportActivity()
        if openCamera { start(.camera) }
        else { input = .camera }
    }

    /// A background wake or app launch must never start USB discovery or mount Files.
    func resumeSaved() async {
        let id = runID
        guard !isRunning, !deciding, !stopped, error == nil, input != .sample,
              let owner = testService?.userID ?? account.userID else { return }
        do {
            let db = try ImportHistory(root: root, owner: owner)
            let hasWork = try await db.pending().isEmpty == false
            guard id == runID, !deciding else { return }
            history = db
            if hasWork { start(.camera, restored: true) }
            else { await refreshSuggestions(id) }
        } catch {
            if id == runID { self.error = error.localizedDescription }
        }
    }

    func finishSavedWork() async {
        await resumeSaved()
        if !waiting && input != .sample { await task?.value }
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
            if progress.picked == 0 && progress.suggestionsAdded > 0 && !suggestions.isEmpty { return "Ready to review" }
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
        guard !isRunning, progress.stage != .finished, error == nil || stopped,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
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

    private func refreshSuggestions(_ id: UUID) async {
        guard id == runID, let history else { return }
        do {
            let items = try await history.suggestions()
            guard id == runID else { return }
            suggestions = items
            reviewError = nil
            if !items.isEmpty, input != .sample, testService == nil, history.owner == account.userID,
               try await history.takeReviewAlert(), id == runID {
                await PushDevice.shared.reviewReady(for: history.owner, account: account)
            }
        } catch {
            if id == runID { reviewError = error.localizedDescription }
        }
    }

    func decide(_ suggestion: PhotoSuggestion, keep: Bool) async {
        guard canDecide, let history, let item = suggestions.first(where: { $0.id == suggestion.id }),
              history.owner == (input == .sample ? sampleService?.userID : testService?.userID ?? account.userID)
        else { return }
        let id = runID
        deciding = true
        defer { deciding = false }
        do {
            if keep, let edit = item.edit {
                try await PhotoProcessor().validateJPEG(edit)
                if !previewOnly {
                    try await library.prepare()
                    guard id == runID, history.owner == (input == .sample ? sampleService?.userID : testService?.userID ?? account.userID)
                    else { return }
                    try await library.save(edit, capturedAt: item.shot.date)
                }
            }
            try await history.decide(item.id, keep: keep)
            guard id == runID else { return }
            suggestions.removeAll { $0.id == item.id }
            if suggestions.isEmpty && input != .sample && testService == nil { PushDevice.shared.clearReview() }
            reviewError = nil
            if keep && item.edit == nil {
                activity.record("Queued earlier pick " + item.shot.original.name)
                start(.camera, restored: item.onPhone)
            } else {
                if keep { progress.picked += 1 }
                activity.record((keep ? (previewOnly ? "Picked " : "Saved to Photos · ") : "Dismissed ") + item.shot.original.name)
            }
        } catch {
            if id == runID { reviewError = error.localizedDescription }
        }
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
            if !isRunning, !deciding, input != .sample {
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
                    if let url, !deciding { start(.folder(url), restored: true) }
                }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    func start(_ input: Input, restored: Bool = false, recovery: CameraImport.Recovery? = nil) {
        guard !isRunning || waiting else { return }
        let recoveryJob = recovery == nil ? nil : progress.jobID
        let queueOnly = restored && (input == .camera || input == .sample)
        let previous = task
        previous?.cancel()
        let id = UUID()
        runID = id
        if (self.input == .sample) != (input == .sample) {
            if let sampleService {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent(sampleService.userID.uuidString.lowercased())
                try? FileManager.default.removeItem(at: directory)
            }
            sampleService = input == .sample ? SimulatedPhotoService() : nil
            history = nil
            suggestions = []
            reviewError = nil
        }
        self.input = input
        error = nil
        needsSettings = false
        recoveryHint = nil
        stopped = false
        isStopping = false
        progress = ImportProgress()
        if queueOnly { progress.stage = .checking }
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
                    if input != .sample && testService == nil { PhotoBackground.endGrace() }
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
                try await run(input, id: id, recovery: recovery, recoveryJob: recoveryJob, queueOnly: queueOnly)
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
                    } else if progress.stage == .recording && progress.selected?.verdict?.decision != .review &&
                                progress.filename != nil && input != .sample {
                        recoveryHint = "The last edit was saved to Photos. Retrying could save another copy."
                    } else if case .folder = input, [.connecting, .transferring].contains(progress.stage) {
                        recoveryHint = "Check that the card appears in Files, then select the same folder again."
                    }
                    activity.finish("\(error.localizedDescription) (\(underlying.domain) \(underlying.code))", issue: true)
                }
            }
            if progress.suggestionsAdded > 0 || progress.stage == .finished { await refreshSuggestions(id) }
        }
    }

    private func run(_ input: Input, id: UUID, recovery: CameraImport.Recovery?, recoveryJob: UUID?,
                     queueOnly: Bool) async throws {
        let sample = input == .sample
        let service: PhotoService
        if sample {
            guard let sampleService else { throw PhotoServiceError.invalidResponse }
            service = sampleService
        } else if let testService {
            service = testService
        } else {
            guard let owner = account.userID else { throw PhotoAccount.Failure.expired }
            service = SupabasePhotoService(userID: owner, transfers: .shared) { [account] refresh in
                // A rotated refresh token must be writable to the unlocked Keychain.
                while (refresh || account.needsTokenRefresh) && !UIApplication.shared.isProtectedDataAvailable {
                    try await Task.sleep(for: .seconds(2))
                }
                return try await account.token(for: owner, forceRefresh: refresh)
            }
        }

        let history = try ImportHistory(root: sample ? FileManager.default.temporaryDirectory : root,
                                        owner: service.userID)
        self.history = history
        await refreshSuggestions(id)
        try Task.checkCancellation()
        let pipeline = CameraImport(service: service, destination: previewOnly ? nil : library, history: history,
                                    pollInterval: sample ? .milliseconds(650) : .seconds(3))
        let report: (ImportProgress) -> Void = { [self] state in
            guard id == runID else { return }
            activity.update(from: progress, to: state, preview: previewOnly)
            if !sample && testService == nil {
                if state.safeToUnplug && !progress.safeToUnplug { PhotoBackground.schedule() }
                if state.stage == .finished { PhotoBackground.cancel() }
            }
            UIApplication.shared.isIdleTimerDisabled = !state.canBackground && ![.finished, .offline].contains(state.stage)
            progress = state
        }

        // A finished JPEG or lost receipt should never have to wait for the card to mount.
        if input == .camera || queueOnly {
            do {
                let result = try await pipeline.run(source: nil, recovery: recovery, recoveryJob: recoveryJob, update: report)
                if result.stage == .finished { return }
            } catch ImportFailure.needsCard(let file) {
                cardHint = "Reconnect the original card for " + file + "."
                activity.record(cardHint ?? "")
            }
            try Task.checkCancellation()
            progress.stage = .connecting
            UIApplication.shared.isIdleTimerDisabled = false
            if queueOnly { return }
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

    @discardableResult
    func pauseCameraIfNeeded() -> Bool {
        guard isRunning, !progress.safeToUnplug,
              [.connecting, .preparing, .reading, .transferring].contains(progress.stage) else { return false }
        stop()
        return true
    }

    func stop() {
        guard isRunning else { return }
        isStopping = true
        if input != .sample && testService == nil { PhotoBackground.cancel() }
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
