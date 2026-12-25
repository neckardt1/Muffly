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
    private let processor = PhotoProcessor()
    let cameraFolder: CameraFolder

    init(cameraFolder: CameraFolder? = nil) {
        self.cameraFolder = cameraFolder ?? CameraFolder()
    }

    var waiting: Bool {
        guard input == .camera, progress.stage == .connecting, error == nil else { return false }
        switch activity.source {
        case .opening, .cataloging, .scanning: return false
        default: return true
        }
    }

    var title: String {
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
            if progress.supportedFiles == 0 { return "No supported photos" }
            if progress.total == 0 { return "Up to date" }
            if progress.picked == 0 { return input == .sample ? "No picks" : "No photos saved" }
            let count = progress.picked
            return "\(count) \(count == 1 ? "photo" : "photos") " + (input == .sample ? "picked" : "saved")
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
        guard cameraFolder.name != nil || progress.stage != .finished else { return }
        if ProcessInfo.processInfo.arguments.contains("-SamplePreview") {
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
        while !Task.isCancelled, cameraFolder.name != nil {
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

    func start(_ input: Input, restored: Bool = false) {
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
        // Use one path per card. USB and Files have different identifiers for the same photo.
        if input == .camera, let name = cameraFolder.name {
            activity.begin("Watching saved folder · " + name)
            cameraFolder.rearm()
            isRunning = false
            task = nil
            return
        }
        switch input {
        case .camera: activity.begin("Starting camera import")
        case .sample: activity.begin("Starting sample preview")
        case .folder(let url):
            progress.sourceName = url.lastPathComponent
            activity.begin((restored ? "Reopened " : "Selected ") + url.lastPathComponent)
        }
        #if targetEnvironment(simulator)
        if input == .camera && ProcessInfo.processInfo.arguments.contains("-WaitForCamera") {
            activity.receive(.browsing)
            isRunning = false
            return
        }
        #endif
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
                let history: ImportHistory
                if input == .sample {
                    history = try ImportHistory()
                } else {
                    let root = try FileManager.default.url(
                        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
                    )
                    history = try ImportHistory(url: root.appendingPathComponent("imports.sqlite"))
                }
                let pipeline = CameraImport(
                    processor: processor, destination: input == .sample ? nil : PhotoLibrary(), history: history
                )
                _ = try await pipeline.run(source: source(for: input, run: id)) { state in
                    // A write to Photos can finish between Stop and cancellation.
                    guard id == runID else { return }
                    activity.update(from: progress, to: state, preview: input == .sample)
                    UIApplication.shared.isIdleTimerDisabled = state.stage != .finished
                    progress = state
                }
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
            #if targetEnvironment(simulator)
            return SimulatedCameraSource()
            #else
            return USBCameraSource(onActivity: report)
            #endif
        case .folder(let directory): return FolderSource(directory: directory, onActivity: report)
        case .sample: return SimulatedCameraSource()
        }
    }
}
