import Observation
import UIKit
import UserNotifications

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
    private(set) var copy = ImportProgress()
    private(set) var sourceEvent: SourceActivity?
    private(set) var copyError: String?
    private(set) var copying = false
    private var reader: Task<Void, Never>?
    private var readerID = UUID()
    private var usb: USBCameraSource?
    private var consumer: CameraImport?
    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    private(set) var detailAccess: PhotoDetailAccess?
    private var detailCandidate: (owner: UUID, batch: UUID, reader: UUID, until: ContinuousClock.Instant)?
    #endif
    private(set) var processing = false
    var isRunning: Bool { processing || copying || queuingRetries }
    var canSwitchApps: Bool { processing && !copying && !queuingRetries && progress.canBackground && consumer?.addedWork != true }
    private(set) var manualKeeps = 0
    private(set) var workload = ImportWorkload()
    private(set) var editRate = RollingRate()
    private var reviewPins = [UUID: [UUID]]()
    private var queueSnapshot = [UUID: PhotoEditState]()
    private var queueChecked: Date?
    private(set) var queueUnavailable = false
    var waitingEdits: Int { workload.outstanding.count { queueSnapshot[$0] == .waiting } }
    var blockedEdits: Int { workload.outstanding.count { queueSnapshot[$0] == .blocked } }
    var queuedEdits: Int { workload.outstanding.count { queueSnapshot[$0] == .queued } }
    var activeEdits: Int { workload.outstanding.count { queueSnapshot[$0] == .active } }
    var queueCurrent: Bool {
        guard let queueChecked, Date().timeIntervalSince(queueChecked) < 12 else { return false }
        return true
    }
    private(set) var issues: [PhotoIssue] = []
    private(set) var queuingRetries = false
    var retriesDisabled: Bool {
        queuingRetries || stopped || isStopping || changingPhotoNetwork || (processing && consumer == nil)
    }
    private(set) var lastReceipt: ImportReceipt?
    private(set) var inbox = [InboxReceipt]()
    private(set) var videos: VideoInbox?
    private(set) var videoError: String?
    private(set) var inboxError: String?
    private(set) var inboxProgress: String?
    private var takingInbox = false
    private(set) var workingBytes: Int64 = 0
    private(set) var allowsCellularPhotos = false
    private(set) var savePolicy = PhotoSavePolicy()
    private(set) var requireCameraSelection = false
    private(set) var selectionBatches = [CameraReview.Batch]()
    private var committingSelection: Task<Void, Error>?
    private(set) var selectionRevision = 0
    private(set) var nextFocus = ""
    private var choosingReprocess = false
    private(set) var changingPhotoNetwork = false
    private var networkChangeID = UUID()
    var waitingForUnlock: Bool {
        processing && account.needsTokenRefresh && !UIApplication.shared.isProtectedDataAvailable
    }
    var waitingForWiFi: Bool {
        input != .sample && processing &&
            PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowsCellularPhotos, wifiOrWired: PhotoConnectivity.shared.wifiOrWired)
    }
    var presentingUI = false
    private(set) var isStopping = false
    private(set) var activity = ImportActivity()
    private var cameraDenied = false
    private var photosDenied = false
    var needsSettings: Bool { cameraDenied || photosDenied || issues.contains { $0.issue.kind == .photos } }
    private(set) var recoveryHint: String?
    private(set) var stopped = false
    private var task: Task<Void, Never>?
    private var resumeWake: (id: UUID, task: Task<Void, Never>)?
    private var resumeAgain = false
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
    private(set) var reviewsPending = false
    private var syncing: ImportHistory?
    private var syncAgain = false

    var canDecide: Bool { !deciding && !isStopping }

    var signedIn: Bool { account.userID != nil || testService != nil }
    var needsSignIn: Bool { !signedIn && input != .sample }
    var previewOnly: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-SampleSave") { return false }
        #endif
        return input == .sample
    }

    var latestSelection: CameraReview.Batch? {
        guard input != .sample, let batch = lastReceipt?.batch else { return nil }
        return selectionBatches.first { $0.id == batch && $0.protected }
    }

    var reviewStatus: (text: String, hasResults: Bool) {
        if let batch = latestSelection, let receipt = lastReceipt {
            if batch.locked { return ("\(receipt.saved) saved · Selection locked", true) }
            return ("\(receipt.suggestions) edited · Review required", true)
        }
        let ready = suggestions.count { $0.edit != nil }
        let count = input == .sample ? progress.picked : workload.automatic
        let label = input == .sample ? (previewOnly ? "picked" : "saved") : "auto-saved"
        return ("\(count) \(label) · \(ready) ready", count + ready > 0)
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
        restorePhotoPreferences()
    }

    func accountChanged(openCamera: Bool) {
        committingSelection?.cancel()
        committingSelection = nil
        selectionBatches = []
        #if DEBUG || MUFFLY_EVIDENCE_CANARY
        detailCandidate = nil
        detailAccess?.invalidate()
        detailAccess = nil
        consumer?.evidenceTrial = nil
        #endif
        choosingReprocess = false
        if let prior = videos {
            prior.detach()
            Task { await PhotoTransfers.shared.cancelVideos(owner: prior.store.owner) }
        }
        videos = nil
        videoError = nil
        PhoneInbox.setOwner(account.userID)
        inbox = []
        inboxError = nil
        inboxProgress = nil
        takingInbox = false
        cancelResume()
        networkChangeID = UUID()
        changingPhotoNetwork = false
        restorePhotoPreferences()
        stopReader()
        task?.cancel()
        consumer = nil
        runID = UUID()
        processing = false
        copyError = nil
        manualKeeps = 0
        cameraDenied = false
        photosDenied = false
        isStopping = false
        stopped = false
        error = nil
        cardHint = nil
        showWorkload(ImportWorkload())
        progress = ImportProgress()
        cameraFolder = CameraFolder(owner: account.userID)
        history = nil
        suggestions = []
        reviewsPending = false
        syncing = nil
        reviewPins = [:]
        issues = []
        queuingRetries = false
        lastReceipt = nil
        workingBytes = 0
        reviewError = nil
        activity = ImportActivity()
        input = .camera
        restorePause()
        if openCamera && !stopped { activate() }
        else { Task { await resumeSaved() } }
    }

    /// A background wake or app launch must never start USB discovery or mount Files.
    /// Coalesce overlapping foreground, notification and account callbacks; a
    /// caller that joins an existing wake waits for it (including BGTask callers).
    func resumeSaved() async {
        if let wake = resumeWake {
            resumeAgain = true
            await wake.task.value
            return
        }
        let wakeID = UUID()
        let wake = Task {
            while resumeWake?.id == wakeID && !Task.isCancelled {
                resumeAgain = false
                await resumeSavedOnce()
                if !resumeAgain { break }
            }
            if resumeWake?.id == wakeID { resumeWake = nil }
        }
        resumeWake = (wakeID, wake)
        await wake.value
    }

    private func cancelResume() {
        resumeWake?.task.cancel()
        resumeWake = nil
        resumeAgain = false
    }

    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    // A fresh login or foreground wake must reconcile even an empty queue.
    // Only the original account can retry a stop. Never replay an approval.
    private func reconcileDetailStop(_ history: ImportHistory) {
        guard let client = try? service() as? SupabasePhotoService,
              client.userID == history.owner, client.canExchangeEvidence else { return }
        if let access = detailAccess, !access.sample {
            if access.phase == .retryStop { Task { await access.stop() } }
            if [.requesting, .allowed, .retryStop, .stopping].contains(access.phase) { return }
        }
        guard let access = PhotoDetailAccess(recovering: EvidenceStopJournal(history), client: client) else { return }
        detailAccess = access
        Task { await access.stop() }
    }
    #endif

    private func resumeSavedOnce() async {
        let id = runID
        guard !deciding, input != .sample,
              let owner = testService?.userID ?? account.userID else { return }
        restorePause()
        do {
            let db = try queue(owner)
            #if DEBUG || MUFFLY_EVIDENCE_CANARY
            reconcileDetailStop(db)
            #endif
            if testService == nil { resumeVideos() }
            if !takingInbox, testService == nil {
                PhoneInbox.setOwner(owner)
                takingInbox = true
                do {
                    if try await PhoneInbox.recover(db, group: PhoneInbox.group), owns(db) {
                        if processing { consumer?.addedWork = true }
                        if !stopped { PhotoBackground.schedule() }
                    }
                } catch { if owns(db) { inboxError = error.localizedDescription } }
                guard owns(db) else { return }
                takingInbox = false
            }
            // An upgrade may reconnect tasks queued by an older version that
            // allowed cellular. Cancel only those requests, not safe existing work.
            if !allowsCellularPhotos && testService == nil {
                await PhotoTransfers.shared.cancel(owner: owner, onlyCellularEligible: true)
                guard id == runID, !Task.isCancelled else { return }
            }
            // Returning to the foreground or granting Photos access should restart
            // only the affected saves, not rerun edited photos or other failed jobs.
            if !stopped && testService == nil && PhotoLibrary.canRetry {
                try Task.checkCancellation()
                let retried = try await db.retryPhotoSaves()
                guard id == runID, !Task.isCancelled else { return }
                if retried > 0 && processing && !stopped { consumer?.addedWork = true }
            }
            let jobs = try await db.pending()
            let hasWork = jobs.contains { $0.copying != true && $0.issue == nil }
            guard id == runID, !deciding, !Task.isCancelled else { return }
            if !copying, let interrupted = jobs.first(where: { $0.copying == true }) {
                if !hasWork { progress.jobID = interrupted.id }
                cardHint = "Reconnect the card for " + interrupted.shots[0].original.name + "."
            }
            // A cold launch from a review alert needs the suggestions before
            // navigation, even if this launch also restarts another upload.
            await refreshSuggestions(id, storage: true)
            if id == runID, hasWork, !stopped, error == nil, !processing, !changingPhotoNetwork, !Task.isCancelled { drain() }
            if owns(db) && !Task.isCancelled { await syncReviews() }
        } catch {
            if id == runID, !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func finishSavedWork() async {
        await resumeSaved()
        if !waiting && input != .sample { await task?.value }
    }

    var waiting: Bool {
        signedIn && input != .sample && !isRunning && !stopped && error == nil && progress.stage == .connecting
    }

    var cameraStatus: String {
        if input == .sample { return "Sample" }
        if stopped { return "Paused" }
        if cameraDenied { return "Camera access denied" }
        if copying {
            if case .scanning = sourceEvent { return "Scanning folder" }
            if sourceEvent != nil { return "Connecting" }
            if case .folder = input { return "Reading Files" }
            return copy.sourceName.isEmpty ? "Connecting" : copy.sourceName + " connected"
        }
        if copyError != nil { return "Copy interrupted" }
        if let name = cameraFolder.name {
            switch cameraFolder.availability {
            case .denied: return "Folder access denied"
            case .missing: return "Saved folder not found"
            case .unavailable: return "Folder check failed"
            case .available: return "\(name) accessible"
            case .unchecked: return "Checking saved folder"
            }
        }
        if case .folder = input { return "Folder import" }
        if sourceEvent == .browsing { return "No USB camera detected" }
        if sourceEvent == .authorizing { return "Checking camera access" }
        if !copy.sourceName.isEmpty { return copy.sourceName + " connected" }
        return "Connection unknown"
    }

    var cameraDiagnostic: String {
        if stopped { return "Import paused by you. Resume to check the camera and any saved work again." }
        if cameraDenied { return "iOS denied camera access. Open Muffly in Settings to allow access, then reconnect." }
        if let copyError {
            return copyError + "\n\nCheck the camera power and cable. If the card appears in Files, choose the same folder again. Already copied originals remain on this iPhone."
        }
        if let name = cameraFolder.name {
            let detail = cameraFolder.failureDetail.map { "\n\nDetails: " + $0 } ?? ""
            switch cameraFolder.availability {
            case .denied:
                return "Files denied access to the saved folder \(name). Select it again from Files to renew permission." + detail
            case .missing:
                return "Files cannot find the saved folder \(name). The card may be disconnected or the folder may have moved. Check Files, reconnect the camera, or select its DCIM folder again." + detail
            case .unavailable:
                return "Files could not check the saved folder \(name). Muffly cannot tell whether the camera is disconnected, the saved location is inaccessible, or the provider failed. Open Files to check the card, then reconnect or select DCIM again." + detail
            case .available:
                return "Files confirmed the saved folder \(name) is accessible. This confirms folder access, not the physical USB connection."
            case .unchecked:
                return "Muffly has not yet confirmed access to the saved folder \(name). Keep the camera connected in Mass Storage mode, or select the folder in Files."
            }
        }
        if sourceEvent == .browsing { return "USB discovery is listening, but no supported camera is detected. Check the data cable, camera power and USB mode. If the card appears in Files, choose its DCIM folder." }
        if sourceEvent == .authorizing { return "Waiting for iOS to authorize camera access." }
        if let sourceEvent { return sourceEvent.title + (sourceEvent.detail.map { "\n" + $0 } ?? "") }
        if copying || !copy.sourceName.isEmpty { return copy.sourceName.isEmpty ? "Connecting to camera." : copy.sourceName + " was detected by Muffly." }
        return "Muffly has not yet confirmed a camera connection. Check the cable or use Files to select a camera folder."
    }

    var title: String {
        if needsSignIn { return "Sign in to import" }
        if isStopping { return "Pausing import" }
        if stopped { return "Import paused" }
        if copying { return sourceEvent?.title ?? copy.operation }
        if error != nil { return "Import paused" }
        if copyError != nil && !processing { return "Camera paused" }
        if !processing && !issues.isEmpty { return "Finished available work" }
        if waiting, let name = cameraFolder.name {
            switch cameraFolder.availability {
            case .unchecked, .available: return "Checking \(name)"
            case .missing: return "Waiting for \(name)"
            case .denied: return "Folder access denied"
            case .unavailable: return "Can’t open \(name)"
            }
        }
        if progress.stage == .finished {
            if !issues.isEmpty { return "Finished available work" }
            if progress.total == 0 && progress.rawFiles == 0 { return "No RAW photos" }
            if progress.total == 0 { return "Up to date" }
            if input != .sample && selectionBatches.contains(where: { $0.protected && !$0.locked }) {
                return "Review final selection"
            }
            if progress.picked == 0 && progress.suggestionsAdded > 0 && !suggestions.isEmpty { return "Ready to review" }
            if progress.picked == 0 { return previewOnly ? "No picks" : "No photos saved" }
            let count = progress.picked
            return "\(count) \(count == 1 ? "photo" : "photos") " + (previewOnly ? "picked" : "saved")
        }
        return waiting ? cameraStatus : progress.operation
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
        restorePause()
        guard !isStopping, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        #if targetEnvironment(simulator)
        // Keep the results visible when coming back from the simulated Photos app.
        guard input != .sample || progress.stage != .finished else { return }
        if ProcessInfo.processInfo.arguments.contains("-SamplePreview") || ProcessInfo.processInfo.arguments.contains("-SampleSave") {
            start(.sample)
            return
        }
        #endif
        guard input != .sample, signedIn else { return }
        if !stopped && !choosingReprocess && reader == nil && usb == nil && cameraFolder.name == nil { read(.camera) }
        Task { await resumeSaved() }
    }

    private func showWorkload(_ current: ImportWorkload) {
        if workload.id != current.id {
            queueChecked = nil
            queueSnapshot = [:]
            queueUnavailable = false
            editRate = RollingRate()
        }
        workload = current
        editRate.observe(Int64(current.edited), at: ProcessInfo.processInfo.systemUptime)
    }

    // One read-only snapshot while Photos is visible. The transfer consumer
    // can pause, wait on an edit or retry independently of this status check.
    func refreshEditQueue() async {
        guard let db = history, input != .sample, db.owner == (testService?.userID ?? account.userID),
              processing || copying || !workload.outstanding.isEmpty else { return }
        do {
            let current = try await db.workload()
            guard db === history, !Task.isCancelled else { return }
            showWorkload(current)
            guard !current.outstanding.isEmpty, !changingPhotoNetwork,
                  testService != nil || !PhotoNetworkPolicy.waitsForWiFi(
                    allowsCellular: allowsCellularPhotos, wifiOrWired: PhotoConnectivity.shared.wifiOrWired)
            else { queueChecked = nil; queueUnavailable = true; return }
            let snapshot = try await service().editQueue(current.outstanding)
            guard db === history, !Task.isCancelled else { return }
            let completed = Set(snapshot.compactMap { $0.value == .edited ? $0.key : nil })
            let revised = try await db.workload(edited: completed)
            guard db === history, !Task.isCancelled else { return }
            showWorkload(revised)
            guard revised.id == current.id else { return }
            if !queueCurrent { editRate = RollingRate() }
            editRate.observe(Int64(revised.edited), at: ProcessInfo.processInfo.systemUptime)
            queueSnapshot = snapshot
            queueChecked = Date()
            queueUnavailable = false
        } catch {
            // Progress is optional. Never turn a failed check into a failed import.
            if db === history && !Task.isCancelled { queueChecked = nil; queueUnavailable = true }
        }
    }

    private func focused(_ items: [PhotoSuggestion]) -> [PhotoSuggestion] {
        items.map { item in
            var next = item
            next.highlighted = item.batch.flatMap { reviewPins[$0]?.contains(item.id) } == true
            return next
        }.sorted { $0.precedes($1) }
    }

    // Recommendations can reorder existing alternatives only. Local Keep
    // and Dismiss remain final even when a delayed response arrives.
    func refreshFocus() async {
        let batches = Set(suggestions.compactMap(\.batch))
        guard !batches.isEmpty, input != .sample, let db = history,
              db.owner == (testService?.userID ?? account.userID), !changingPhotoNetwork,
              testService != nil || !PhotoNetworkPolicy.waitsForWiFi(
                allowsCellular: allowsCellularPhotos, wifiOrWired: PhotoConnectivity.shared.wifiOrWired)
        else { return }
        guard let pins = try? await service().reviewFocus(batches), db === history, !Task.isCancelled else { return }
        reviewPins = pins
        suggestions = focused(suggestions)
    }

    private func refreshSuggestions(_ id: UUID, storage: Bool = false) async {
        guard id == runID, let history else { return }
        do {
            let items = try await history.suggestions()
            let selections = try await history.selectionBatches()
            let failed = try await history.issues()
            let receipt = try await history.lastReceipt()
            let batches = try await history.inboxReceipts()
            let bytes = storage ? await history.workingBytes() : workingBytes
            let current = try await history.workload()
            guard id == runID else { return }
            showWorkload(current)
            suggestions = focused(items)
            selectionBatches = selections
            issues = failed.filter {
                !($0.issue.kind == .interrupted && processing && progress.stage == .saving && progress.jobID == $0.id)
            }
            lastReceipt = receipt
            inbox = batches
            if testService == nil, account.userID == history.owner {
                for batch in batches where batch.processed && !batch.notified {
                    let settings = await UNUserNotificationCenter.current().notificationSettings()
                    guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus),
                          owns(history), try await history.takeInboxAlert(batch.id) else { continue }
                    do {
                        try await PushDevice.shared.inboxReady(batch, for: history.owner, account: account)
                    } catch {
                        try await history.retryInboxAlert(batch.id)
                    }
                }
                guard id == runID else { return }
            }
            workingBytes = bytes
            if !copying {
                let queued = try await history.pending()
                guard id == runID else { return }
                if let interrupted = queued.first(where: { $0.copying == true }) {
                    cardHint = "Reconnect the card for " + interrupted.shots[0].original.name + "."
                    if !processing { progress.jobID = interrupted.id }
                } else { cardHint = nil }
            }
            if items.isEmpty { reviewError = nil }
            if !items.isEmpty, input != .sample, testService == nil, history.owner == account.userID {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                if [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus),
                   id == runID, try await history.takeReviewAlert(), id == runID {
                    await PushDevice.shared.reviewReady(for: history.owner, account: account)
                }
            }
        } catch {
            if id == runID { reviewError = error.localizedDescription }
        }
    }

    private func owns(_ db: ImportHistory) -> Bool {
        db === history && db.owner == (input == .sample ? sampleService?.userID : testService?.userID ?? account.userID)
    }

    // Authored views never receive an asset URL or a Photos capability.
    // The stable owner/job identity survives removal of the originating view.
    func photoChoice(owner: UUID, job: UUID, choice: String, batch: UUID) async throws -> String {
        guard input != .sample, owner == (testService?.userID ?? account.userID),
              let choice = ReviewChoice(rawValue: choice) else { throw PhotoServiceError.invalidResponse }
        let db = try queue(owner)
        let request = try await db.request(job, choice: choice, batch: batch)
        guard owns(db) else { throw PhotoServiceError.invalidResponse }
        if request.confirmed { return request.receipt }
        if request.state == .queued, canDecide {
            let items = try await db.suggestions()
            if let item = items.first(where: { $0.id == job }), owns(db) {
                await finishReview(item, request: request, db: db)
            }
        }
        guard owns(db) else { throw PhotoServiceError.invalidResponse }
        scheduleReviewSync()
        return try await db.reviewRequest(job)?.receipt ?? "pending"
    }

    func decide(_ suggestion: PhotoSuggestion, keep: Bool) async {
        guard canDecide, !keep || suggestion.edit != nil || !isRunning, let db = history, owns(db),
              let item = suggestions.first(where: { $0.id == suggestion.id }) else { return }
        do {
            if item.edit == nil {
                // A legacy preview-only choice is already atomic in decide().
                try await db.decide(item.id, keep: keep)
                guard owns(db) else { return }
                suggestions.removeAll { $0.id == item.id }
                if keep {
                    activity.record("Queued earlier pick " + item.shot.original.name)
                    start(.camera, restored: item.onPhone)
                }
                return
            }
            let request = try await db.request(item.id, choice: keep ? .keep : .dismiss)
            guard owns(db) else { return }
            await finishReview(item, request: request, db: db)
            if item.directed && owns(db) { scheduleReviewSync() }
        } catch {
            if owns(db) { reviewError = error.localizedDescription }
        }
    }

    /// The add-only Photos API cannot query a prior asset after a process
    /// death during performChanges. Never blindly repeat such a write.
    func retryInterruptedKeep(_ item: PhotoSuggestion) async {
        guard canDecide, let db = history, owns(db), item.pending?.state == .writing else { return }
        do {
            let trace = PhotoTrace(db, item.id, item.batch, .retry)
            await trace.log(.tap)
            await trace.log(.interrupted)
            guard owns(db), canDecide else { return }
            try await db.markWriting(item.id, writing: false)
            guard owns(db) else { return }
            await decide(item, keep: true)
        } catch {
            if owns(db) { reviewError = error.localizedDescription }
        }
    }

    func verifyInterruptedKeep(_ item: PhotoSuggestion) async {
        guard let db = history, let request = item.pending, request.choice == .keep,
              suggestions.contains(where: { $0.id == item.id && $0.pending?.state == .writing }) else { return }
        await finishReview(item, request: request, db: db, verified: true)
        if item.directed && owns(db) { scheduleReviewSync() }
    }

    private func finishReview(_ item: PhotoSuggestion, request: ReviewRequest, db: ImportHistory,
                              verified: Bool = false) async {
        guard owns(db), canDecide, request.state == (verified ? .writing : .queued), let edit = item.edit else { return }
        deciding = true
        defer { deciding = false }
        let keep = request.choice == .keep
        do {
            var exported = false
            if keep && !verified {
                try await PhotoTrace(db, item.id, item.batch, .cache).run {
                    if item.originalCopy { try await PhotoProcessor().validateSupplied(edit, original: item.shot.original) }
                    else { try await PhotoProcessor().validateResult(edit) }
                }
                guard owns(db) else { return }
                if !previewOnly {
                    try await PhotoTrace(db, item.id, item.batch, .access).run { try await library.prepare() }
                    guard owns(db), !Task.isCancelled else { return }
                    let snapshot: URL?
                    if request.selectionBatch != nil {
                        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
                        snapshot = scratch.appendingPathComponent(edit.lastPathComponent)
                    } else { snapshot = nil }
                    defer { if let snapshot { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) } }
                    try await db.markWriting(item.id, writing: true, snapshot: snapshot)
                    do {
                        guard owns(db), !Task.isCancelled else { throw CancellationError() }
                        try await library.save(snapshot ?? edit, shot: item.shot)
                        exported = item.shot.original.isRAW
                    } catch {
                        try await db.markWriting(item.id, writing: false)
                        await PhotoTrace(db, item.id, item.batch, .save).log(.failure(error))
                        throw error
                    }
                }
            }
            // A confirmed choice removes both sample files from disk.
            var samplePreview: Data?
            if keep && input == .sample {
                samplePreview = (try? Data(contentsOf: item.preview)) ?? (try? Data(contentsOf: edit))
            }
            // Checkpoint even if the originating view or account disappeared during the write.
            do { try await db.decide(item.id, keep: keep, verified: verified, exported: exported) }
            catch {
                await PhotoTrace(db, item.id, item.batch, .checkpoint).log(.failure(error))
                throw error
            }
            await PhotoTrace(db, item.id, item.batch, .checkpoint).log(.ok)
            guard owns(db) else { return }
            if verified && request.selectionBatch != nil {
                activity.record("Manually checked · No Photos receipt for " + item.shot.original.name)
                await refreshSuggestions(runID)
                return
            }
            suggestions.removeAll { $0.id == item.id }
            if suggestions.isEmpty && input != .sample && testService == nil { PushDevice.shared.clearReview() }
            reviewError = nil
            if keep {
                manualKeeps += 1
                progress.picked += 1
                if let samplePreview {
                    progress.previews.append(PickPreview(data: samplePreview, filename: item.shot.original.name, selection: item.frame))
                }
            }
            let label = verified ? "Confirmed in Photos · " : (previewOnly ? "Picked " : "Saved to Photos · ")
            activity.record((keep ? label : "Dismissed ") + item.shot.original.name)
            await refreshSuggestions(runID, storage: true)
        } catch {
            guard owns(db) else { return }
            await refreshSuggestions(runID)
            if owns(db) { reviewError = error.localizedDescription }
        }
    }

    private func scheduleReviewSync() {
        reviewsPending = true
        if testService == nil { PhotoBackground.schedule() }
        Task { await syncReviews(pull: false) }
    }

    // Resume, an incoming web request on a delivered job, and local choices
    // drive synchronization. No repeating watcher or view-specific outbox.
    func syncReviews(pull: Bool = true) async {
        guard input != .sample, let db = history, owns(db) else { return }
        if syncing === db { syncAgain = true; return }
        syncing = db
        defer { if syncing === db { syncing = nil } }
        var pullNeeded = pull
        repeat {
            syncAgain = false
            do {
                // A slow acknowledgement must never hold up the next
                // locked local export. Dispatch all queued keeps first.
                let locked = try await db.pendingReviews().filter { $0.selectionBatch != nil && $0.state == .queued }
                if !locked.isEmpty {
                    let items = try await db.suggestions()
                    for entry in locked {
                        guard owns(db), !Task.isCancelled else { return }
                        if canDecide, let item = items.first(where: { $0.id == entry.id }) {
                            await finishReview(item, request: entry, db: db)
                        }
                    }
                    guard owns(db) else { return }
                    selectionRevision += 1
                }
                let remote = try service()
                let online = testService != nil || (!changingPhotoNetwork &&
                    !PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowsCellularPhotos,
                                                     wifiOrWired: PhotoConnectivity.shared.wifiOrWired))
                if pullNeeded && online {
                    let ids = Set(suggestions.filter { $0.directed && $0.pending == nil }.map(\.id))
                    if !ids.isEmpty, let choices = try? await remote.pendingChoices(ids), owns(db) {
                        for (job, choice) in choices { try await db.receiveRemoteChoice(job, choice: choice) }
                    }
                }
                for entry in try await db.pendingReviews() {
                    guard owns(db), !Task.isCancelled else { return }
                    if entry.selectionBatch != nil && !entry.confirmed { continue }
                    if entry.state == .queued, canDecide,
                       let item = try await db.suggestions().first(where: { $0.id == entry.id }) {
                        await finishReview(item, request: entry, db: db)
                    }
                    guard online, let batch = entry.batch, let request = try await db.reviewRequest(entry.id),
                          owns(db), !request.synced else { continue }
                    do {
                        let status = try await PhotoTrace(db, entry.id, batch, .receipt).run {
                            try await remote.requestChoice(request.choice, job: entry.id, batch: batch)
                        }
                        guard owns(db) else { return }
                        if status == "pending" && request.confirmed {
                            let keep = request.choice == .keep
                            let saved: PhotoAction = request.verified == true ? .verified : .saved
                            try await PhotoTrace(db, entry.id, batch, .receipt).run {
                                let result = try await remote.action(job: entry.id, action: keep ? saved : .dismissed)
                                guard result.stage == (keep ? .saved : .cancelled) else { throw PhotoServiceError.invalidResponse }
                            }
                        }
                        if request.confirmed || request.state == .remote { try await db.acknowledge(request) }
                    } catch PhotoServiceError.http(400) where request.choice == .dismiss {
                        if owns(db), try await remote.pendingChoices([request.id])[request.id] == .keep {
                            if try await db.receiveRemoteChoice(request.id, choice: .keep) { syncAgain = true }
                        } else { throw PhotoServiceError.invalidResponse }
                    } catch {
                        // The local receipt (or intent) remains durable across a lost reply.
                        if owns(db) { reviewError = "Photo choices are queued on this iPhone. Reopen Muffly to sync." }
                    }
                }
                let pending = try await db.pendingReviews()
                guard owns(db) else { return }
                reviewsPending = !pending.isEmpty
                if !inbox.isEmpty { await refreshSuggestions(runID) }
                if reviewsPending && testService == nil { PhotoBackground.schedule() }
            } catch {
                if owns(db) { reviewError = error.localizedDescription }
            }
            // A foreground event may have joined a local-only sync.
            pullNeeded = true
        } while syncAgain && owns(db) && !Task.isCancelled
    }

    func forgetFolder() {
        cameraFolder.forget()
        activity.record("Saved folder removed")
        if !copying { read(.camera) }
    }

    func pickerFailed(_ error: Error) {
        activity.record("Files · " + error.localizedDescription, issue: true)
    }

    // SwiftUI cancels this task when the app leaves the foreground or the picker opens.
    // A card may mount several seconds after the phone notices a USB connection.
    func watchFolder() async {
        while !Task.isCancelled, signedIn, cameraFolder.name != nil {
            if !copying, !stopped, !isStopping, input != .sample {
                let previous = cameraFolder.availability
                let id = readerID
                let url = await cameraFolder.nextConnection()
                guard !Task.isCancelled else { return }
                if id == readerID, let name = cameraFolder.name {
                    let status = cameraFolder.availability
                    if previous != status {
                        if case .unavailable(let reason) = status {
                            activity.record("\(name) · \(reason)", issue: true)
                        } else {
                            activity.record("\(name) · \(status.label)", issue: status == .denied)
                        }
                    }
                    if status != .available { copy = ImportProgress() }
                    if let url, !stopped, !isStopping { read(.folder(url), restored: true) }
                }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func queue(_ owner: UUID) throws -> ImportHistory {
        let db: ImportHistory
        if let history, history.owner == owner { db = history }
        else {
            db = try ImportHistory(root: input == .sample ? FileManager.default.temporaryDirectory : root, owner: owner)
            history = db
        }
        if input != .sample && testService == nil {
            Task { [weak self, db] in
                let send = PhotoDiagnostic.scoped(to: owner, active: { [weak self, weak db] in
                    guard let self, let db, self.owns(db), self.input != .sample, self.testService == nil else { return nil }
                    return self.account.userID
                }) { [weak self] events in
                    guard let self else { throw CancellationError() }
                    return try await self.photoClient(owner).sendDiagnostics(events)
                }
                await db.enableDiagnostics(send)
            }
        }
        return db
    }

    private func service() throws -> PhotoService {
        if input == .sample, let sampleService { return sampleService }
        if let testService { return testService }
        guard let owner = account.userID else { throw PhotoAccount.Failure.expired }
        return photoClient(owner)
    }

    func resumeVideos() {
        guard let owner = account.userID, input != .sample else { return }
        if videos == nil {
            do {
                let store = try VideoStore(root: root.appendingPathComponent("Videos"), owner: owner)
                let service = photoClient(owner)
                videos = try VideoInbox(store: store, media: VideoMedia(), active: { [account] in
                    account.userID == owner
                }, add: { [account] url, date in
                    try await VideoMedia.save(url, captured: date, owner: owner, account: account)
                }, review: { batch, packet, close in
                    try await service.videoReview(batch: batch, packet: packet, close: close)
                })
                videoError = nil
            } catch { videoError = error.localizedDescription }
        }
        videos?.resume()
    }

    private func photoClient(_ owner: UUID) -> SupabasePhotoService {
        SupabasePhotoService(userID: owner, transfers: .shared,
            allowCellular: { [weak self] in self?.allowsCellularPhotos ?? false },
            wifiOrWired: { PhotoConnectivity.shared.wifiOrWired }) { [account] refresh in
            while (refresh || account.needsTokenRefresh) && !UIApplication.shared.isProtectedDataAvailable {
                try await Task.sleep(for: .seconds(2))
            }
            return try await account.token(for: owner, forceRefresh: refresh)
        }
    }

    private var photoNetworkKey: String? {
        (testService?.userID ?? account.userID).map { "photo-cellular-enabled." + $0.uuidString }
    }

    private var savePolicyKey: String? {
        (testService?.userID ?? account.userID).map { "photo-save-policy." + $0.uuidString }
    }

    func setSavePolicy(_ value: PhotoSavePolicy) {
        guard let key = savePolicyKey, (10...100).contains(value.threshold) else { return }
        savePolicy = value
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private var finalSelectionKey: String? {
        (testService?.userID ?? account.userID).map { "photo-final-selection." + $0.uuidString }
    }

    func setRequireCameraSelection(_ value: Bool) {
        guard let key = finalSelectionKey else { return }
        requireCameraSelection = value
        UserDefaults.standard.set(value, forKey: key)
    }

    func reviewCameraBatch(_ batch: CameraReview.Batch) async throws -> CameraReview {
        guard let db = history, input != .sample, owns(db), batch.owner == db.owner else {
            throw CameraSelection.Failure.stale
        }
        let review = try await db.cameraReview(batch.id)
        guard owns(db), !Task.isCancelled else { throw CancellationError() }
        return review
    }

    func lockCameraSelection(_ plan: CameraSelection) async throws {
        guard let db = history, canDecide, committingSelection == nil, input != .sample,
              owns(db), plan.owner == db.owner, !Task.isCancelled else { throw CameraSelection.Failure.stale }
        let work = Task { try await db.lockSelection(plan) }
        committingSelection = work
        defer { if owns(db) { committingSelection = nil } }
        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
        guard owns(db) else { return }
        await refreshSuggestions(runID)
        guard owns(db) else { return }
        if plan.entries.contains(where: { $0.choice == .save }) { scheduleReviewSync() }
    }

    private var focusKey: String? {
        (testService?.userID ?? account.userID).map { "photo-next-focus." + $0.uuidString }
    }

    func setNextFocus(_ value: String) {
        guard let key = focusKey else { return }
        nextFocus = value
        if value.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(value, forKey: key) }
    }

    // Only a new, nonempty selection claims the draft. Reconnected parts carry
    // their original note, even if a new draft is waiting.
    private func takeFocus(owner: UUID) -> String? {
        guard owner == (testService?.userID ?? account.userID) else { return nil }
        defer { setNextFocus("") }
        return BatchNote.clean(nextFocus)
    }

    private func restoreFocus(_ note: String?, owner: UUID) {
        guard let note, nextFocus.isEmpty, (testService?.userID ?? account.userID) == owner else { return }
        setNextFocus(note)
    }

    private func restorePhotoPreferences() {
        requireCameraSelection = finalSelectionKey.map { UserDefaults.standard.bool(forKey: $0) } ?? false
        nextFocus = focusKey.flatMap { UserDefaults.standard.string(forKey: $0) } ?? ""
        allowsCellularPhotos = photoNetworkKey.map { UserDefaults.standard.bool(forKey: $0) } ?? false
        savePolicy = savePolicyKey.flatMap { UserDefaults.standard.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(PhotoSavePolicy.self, from: $0) } ?? PhotoSavePolicy()
    }

    func importArchive(owner: UUID) async throws -> ImportArchive {
        guard owner == (testService?.userID ?? account.userID), input != .sample else { throw PhotoAccount.Failure.expired }
        choosingReprocess = true
        if !copying { stopReader() }
        let archive = try await queue(owner).archive()
        guard owner == (testService?.userID ?? account.userID) else { throw PhotoAccount.Failure.expired }
        return archive
    }

    func finishChoosingReprocess() {
        guard choosingReprocess else { return }
        choosingReprocess = false
        activate()
    }

    func setAllowsCellularPhotos(_ enabled: Bool) {
        guard input != .sample, let owner = testService?.userID ?? account.userID,
              let key = photoNetworkKey, enabled != allowsCellularPhotos else { return }
        allowsCellularPhotos = enabled
        UserDefaults.standard.set(enabled, forKey: key)
        let id = UUID()
        networkChangeID = id
        changingPhotoNetwork = true
        let previous = task
        // An existing background request retains its previous cellular policy.
        // Cancel just this account's photo requests and then reconcile each
        // exact storage object under the new setting. Never stop camera ingest.
        previous?.cancel()
        Task {
            if testService == nil { await PhotoTransfers.shared.cancel(owner: owner) }
            await previous?.value
            guard id == networkChangeID, owner == (testService?.userID ?? account.userID) else { return }
            changingPhotoNetwork = false
            videos?.refresh()
            if !stopped { await resumeSaved() }
        }
    }

    private var pauseKey: String? {
        (testService?.userID ?? account.userID).map { "photo-import-paused." + $0.uuidString }
    }

    private func restorePause() {
        if input != .sample, let key = pauseKey {
            stopped = UserDefaults.standard.bool(forKey: key)
        }
    }

    private func recordControl(_ stage: PhotoDiagnostic.Stage, _ code: PhotoDiagnostic.Code,
                               id: UUID?, reason: PhotoJobIssue.Kind? = nil, blocked: Bool = false) {
        guard let db = history, owns(db) else { return }
        let occurred = Date()
        Task {
            let jobs = try? await db.pending()
            let job = jobs?.first { id == nil || $0.id == id }
            let trace = PhotoTrace(db, id ?? job?.id ?? UUID(), job?.batch, stage, local: job?.started != true)
            await trace.log(code, occurred: occurred)
            if let reason {
                switch reason {
                case .processing: await trace.log(.processing)
                case .photos: await trace.log(.permission)
                case .foreground: await trace.log(.foreground)
                case .interrupted: await trace.log(.interrupted)
                }
            }
            if blocked { await trace.log(.blocked) }
        }
    }

    private func setPaused(_ value: Bool) {
        if stopped != value { recordControl(.queue, value ? .paused : .resumed, id: progress.jobID) }
        stopped = value
        if input != .sample, let key = pauseKey { UserDefaults.standard.set(value, forKey: key) }
    }

    func retryAll(in group: UUID) {
        guard !retriesDisabled, let db = history, owns(db) else { return }
        let targets = issues.filter { $0.retryGroup == group && $0.canRetryTogether }
        guard !targets.isEmpty else { return }
        queuingRetries = true
        let occurred = Date()
        let ids = Set(targets.map(\.id))
        Task {
            guard owns(db) else { return }
            defer { if db === history { queuingRetries = false } }
            guard !stopped, !isStopping, !changingPhotoNetwork else { return }
            do {
                let queued = try await db.queueRetries(group: group, ids: ids, occurred: occurred)
                guard owns(db) else { return }
                issues.removeAll { queued.contains($0.id) }
                guard !queued.isEmpty else { await refreshSuggestions(runID); return }
                guard !stopped, !isStopping, !changingPhotoNetwork else { return }
                if processing { consumer?.addedWork = true }
                else { drain() }
                activity.record("\(queued.count) of \(ids.count) queued on this iPhone for retry")
            } catch {
                if owns(db) { self.error = "Couldn’t queue retries. " + error.localizedDescription }
            }
        }
    }

    func resolveIssue(_ issue: PhotoIssue, recovery: CameraImport.Recovery) {
        let allowed = !retriesDisabled && issues.contains(where: { $0.id == issue.id })
        if recovery == .retry {
            recordControl(.retry, .tap, id: issue.id, reason: issue.issue.kind, blocked: !allowed)
        }
        guard allowed else { return }
        if issue.issue.kind == .interrupted { issues.removeAll { $0.id == issue.id } }
        if processing { consumer?.resolve(issue.id, recovery) }
        else { drain(recovery: recovery, target: issue.id) }
    }

    func verifyAutomaticSave(_ issue: PhotoIssue) async {
        guard !isStopping, !stopped, let db = history, owns(db), issue.issue.kind == .interrupted,
              issues.contains(where: { $0.id == issue.id }) else { return }
        issues.removeAll { $0.id == issue.id }
        do {
            try await db.verifyAutomaticSave(issue.id)
            guard owns(db) else { return }
            recordControl(.queue, .verified, id: issue.id)
            activity.record("Confirmed in Photos · " + issue.name)
            if testService == nil { PhotoBackground.schedule() }
            if processing { consumer?.addedWork = true }
            else if !stopped { drain() }
        } catch {
            if owns(db) { await refreshSuggestions(runID) }
        }
    }

    func start(_ input: Input, restored: Bool = false, recovery: CameraImport.Recovery? = nil) {
        if recovery == .retry {
            recordControl(.retry, .tap, id: progress.jobID, blocked: isStopping || copying || processing || changingPhotoNetwork)
        }
        guard !isStopping, !copying else { return }
        if input == .sample || self.input == .sample {
            guard !processing, !deciding, !takingInbox else { return }
            cancelResume()
            stopReader()
            if let sampleService {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent(sampleService.userID.uuidString.lowercased())
                try? FileManager.default.removeItem(at: directory)
            }
            runID = UUID()
            sampleService = input == .sample ? SimulatedPhotoService() : nil
            history = nil
            showWorkload(ImportWorkload())
            suggestions = []
            issues = []
            lastReceipt = nil
            workingBytes = 0
            reviewError = nil
            progress = ImportProgress()
        }
        if input != .sample {
            if self.input == .sample { self.input = .camera }
            setPaused(false)
        } else { stopped = false }
        if input == .sample {
            self.input = .sample
            drain(sample: true)
        } else if signedIn {
            if self.input == .sample { self.input = .camera }
            if recovery != nil || (restored && input == .camera) {
                drain(recovery: recovery)
                return
            }
            if input == .camera {
                if error != nil { drain() }
                else { Task { await resumeSaved() } }
                if cameraFolder.name != nil {
                    copy = ImportProgress()
                    copyError = nil
                    cameraFolder.rearm()
                    return
                }
            }
            read(input, restored: restored)
        } else {
            self.input = .camera
        }
    }

    // Reading is foreground only. Closing a device must never cancel the queue consumer.
    struct Rerun {
        let owner: UUID
        let ids: Set<String>
        var policy = PhotoSavePolicy.reviewFirst
        var focusNote: String?
    }

    func read(_ input: Input, restored: Bool = false, source: CameraSource? = nil, rerun: Rerun? = nil) {
        guard signedIn, !copying, !isStopping, !stopped, input != .sample, self.input != .sample else { return }
        if let rerun {
            guard rerun.owner == (testService?.userID ?? account.userID) else { return }
            choosingReprocess = false
            if case .folder = input { cameraFolder.useForRerun() }
        } else if choosingReprocess { return }
        let previous = reader
        stopReader()
        let id = readerID
        self.input = input
        cameraDenied = false
        copyError = nil
        copying = source != nil || input != .camera
        if case .folder(let url) = input { copy.sourceName = url.lastPathComponent }
        if !processing { activity.begin("Checking camera") }
        reader = Task {
            await previous?.value
            guard id == readerID else { return }
            defer {
                if id == readerID {
                    reader = nil
                    copying = false
                }
            }
            do {
                if case .folder(let url) = input, !restored, rerun == nil { await cameraFolder.remember(url) }
                try Task.checkCancellation()
                let service = try service()
                let db = try queue(service.userID)
                let capture = CameraImport(service: service, destination: nil, history: db)
                capture.readerIsCurrent = { [weak model = self] in
                    guard let model else { return false }
                    return id == model.readerID && model.owns(db) && !model.stopped
                }
                #if DEBUG || MUFFLY_EVIDENCE_CANARY
                // Only a new foreground camera import in this signed-in session.
                // No authorization is reconstructed from old jobs on wake.
                if let client = service as? SupabasePhotoService, client.canExchangeEvidence {
                    capture.newCameraBatch = { [weak model = self] batch in
                        guard let model, model.readerID == id, model.owns(db), !model.stopped,
                              UIApplication.shared.applicationState == .active else { return }
                        // Match the server's two-minute offer window even if copying
                        // stalls before a server request exists. Never renew on resume.
                        model.detailCandidate = (db.owner, batch, id, .now.advanced(by: .seconds(120)))
                    }
                }
                #endif
                capture.requireSelection = requireCameraSelection && rerun == nil
                capture.savePolicy = { [weak model = self] in rerun?.policy ?? model?.savePolicy ?? .reviewFirst }
                var claimed: String?
                capture.takeFocusNote = { [weak model = self] in
                    if let rerun { return rerun.focusNote }
                    claimed = model?.takeFocus(owner: service.userID)
                    return claimed
                }
                capture.restoreFocusNote = { [weak model = self] in
                    model?.restoreFocus(claimed, owner: service.userID)
                }
                capture.copiedWork = { [weak model = self] in
                    guard let model, id == model.readerID, !model.stopped else { return }
                    if model.testService == nil { PhotoBackground.schedule() }
                    if model.processing { model.consumer?.addedWork = true }
                    else if model.error == nil && !model.changingPhotoNetwork { Task { await model.resumeSaved() } }
                }
                let device = source ?? self.source(for: input, id: id, reprocess: rerun?.ids ?? [])
                let result = try await capture.run(source: device, copyOnly: true, reprocess: rerun?.ids) { [self] state in
                    guard id == readerID else { return }
                    copying = true
                    sourceEvent = nil
                    activity.update(from: copy, to: state, preview: false)
                    copy = state
                }
                guard id == readerID else { return }
                cardHint = nil
                await refreshSuggestions(runID, storage: true)
                guard id == readerID else { return }
                if result.total > 0 || result.recovered > 0 {
                    if testService == nil { PhotoBackground.schedule() }
                    if processing { consumer?.addedWork = true }
                    else if error == nil { await resumeSaved() }
                } else if !processing && error == nil && progress.stage != .finished {
                    progress = result
                    progress.stage = .finished
                    activity.finish("No new RAWs")
                }
            } catch {
                guard id == readerID, !Task.isCancelled else { return }
                if case USBError.accessDenied = error { cameraDenied = true }
                copyError = error.localizedDescription
                sourceEvent = nil
                activity.record("Camera · " + error.localizedDescription, issue: true)
            }
        }
    }

    private func source(for input: Input, id: UUID, reprocess: Set<String>) -> CameraSource {
        let report: @MainActor @Sendable (SourceActivity) -> Void = { [weak self] event in
            guard let self, id == self.readerID else { return }
            self.sourceEvent = event
            self.copying = event != .authorizing && event != .browsing
            self.activity.receive(event)
        }
        if case .folder(let directory) = input {
            return FolderSource(directory: directory, reprocess: reprocess, onActivity: report)
        }
        let device = USBCameraSource(onActivity: report)
        device.onRemoval = { [weak self] in
            guard let self, id == self.readerID else { return }
            self.cameraRemoved()
            self.read(.camera)
        }
        usb = device
        return device
    }

    func cameraRemoved() {
        if copying && !copy.safeToUnplug { cardHint = "Copy interrupted. Reconnect this card." }
        activity.record("USB camera disconnected")
        stopReader()
        sourceEvent = .browsing
    }

    private func stopReader() {
        #if DEBUG || MUFFLY_EVIDENCE_CANARY
        detailCandidate = nil
        #endif
        readerID = UUID()
        reader?.cancel()
        reader = nil
        usb?.stopWatching()
        usb = nil
        copying = false
        sourceEvent = nil
        copy = ImportProgress()
    }

    // Exactly one consumer owns remote operations, including retries and PhotoKit receipts.
    private func drain(sample: Bool = false, recovery: CameraImport.Recovery? = nil, target: UUID? = nil) {
        guard !processing, !isStopping, !changingPhotoNetwork else { return }
        let recoveryJob = recovery == nil ? nil : target ?? progress.jobID
        let previous = task
        let id = UUID()
        runID = id
        processing = true
        error = nil
        recoveryHint = nil
        photosDenied = false
        manualKeeps = 0
        progress = ImportProgress()
        progress.stage = .checking
        activity.begin(sample ? "Starting sample preview" : "Processing saved queue")
        #if DEBUG && targetEnvironment(simulator)
        if sample && ProcessInfo.processInfo.arguments.contains("-SampleDetailChecks") {
            detailAccess = PhotoDetailAccess()
        }
        #endif
        task = Task {
            await previous?.value
            guard id == runID else { return }
            defer {
                if id == runID {
                    #if DEBUG || MUFFLY_EVIDENCE_CANARY
                    if !sample {
                        detailAccess?.finishImport()
                        consumer?.evidenceTrial = nil
                        if detailAccess?.phase != .retryStop && detailAccess?.phase != .stopping {
                            detailAccess?.invalidate()
                            detailAccess = nil
                        }
                    }
                    #endif
                    consumer = nil
                    processing = false
                    isStopping = false
                    task = nil
                    if !sample && testService == nil { PhotoBackground.endGrace() }
                }
            }
            do {
                try Task.checkCancellation()
                let service = try service()
                let db = try queue(service.userID)
                let pipeline = CameraImport(service: service, destination: previewOnly ? nil : library, history: db,
                    pollInterval: sample ? .milliseconds(650) : (testService == nil ? .seconds(3) : .milliseconds(10)))
                consumer = pipeline
                #if DEBUG || MUFFLY_EVIDENCE_CANARY
                if !sample, let client = service as? SupabasePhotoService, client.canExchangeEvidence {
                    reconcileDetailStop(db)
                    pipeline.detailWindow = { [weak model = self, weak pipeline] batch, filename, open in
                        guard let model, let pipeline, id == model.runID, model.consumer === pipeline else { return }
                        if model.detailAccess?.batch == batch {
                            if !open { model.detailAccess?.windowClosed() }
                            return
                        }
                        guard let candidate = model.detailCandidate, candidate.batch == batch,
                              candidate.owner == client.userID else { return }
                        guard open, model.detailAccess == nil, model.owns(db), !model.stopped,
                              UIApplication.shared.applicationState == .active else {
                            model.detailCandidate = nil
                            return
                        }
                        let access = PhotoDetailAccess(batch: batch, filename: filename, client: client,
                                                       pipeline: pipeline, history: db) {
                            [weak model, weak pipeline] in
                            guard let model, let pipeline else { return false }
                            return model.runID == id && model.consumer === pipeline && !model.stopped &&
                                (model.testService?.userID ?? model.account.userID) == client.userID
                        }
                        model.detailAccess = access
                        Task { [weak model] in
                            await access.allow {
                                model?.detailCandidate?.batch == batch && model?.readerID == candidate.reader &&
                                    ContinuousClock.now < candidate.until
                            }
                            if model?.detailCandidate?.batch == batch { model?.detailCandidate = nil }
                        }
                    }
                }
                #endif
                pipeline.refreshReview = { [weak model = self] in await model?.refreshSuggestions(id) }
                pipeline.requestedReview = { [weak model = self] in
                    if let model, model.owns(db) { model.scheduleReviewSync() }
                }
                await refreshSuggestions(id)
                var action = recovery
                repeat {
                    pipeline.addedWork = false
                    _ = try await pipeline.run(source: sample ? SimulatedCameraSource() : nil,
                                              recovery: action, recoveryJob: recoveryJob) { [self] state in
                        guard id == runID else { return }
                        var next = state
                        next.picked += manualKeeps
                        if sample && manualKeeps > 0 {
                            // A suggestion can be kept before the pipeline finishes.
                            next.previews += progress.previews.filter { $0.selection?.verdict?.decision == .review }
                        }
                        activity.update(from: progress, to: next, preview: previewOnly, reading: copying)
                        progress = next
                    }
                    action = nil
                    await refreshSuggestions(id, storage: true)
                } while pipeline.addedWork && !Task.isCancelled
                if !sample && testService == nil && !copying && !reviewsPending { PhotoBackground.cancel() }
            } catch {
                guard id == runID else { return }
                if Task.isCancelled {
                    if sample { self.error = "The preview was paused." }
                    else if stopped { self.error = "Resume to continue. Work already on the server may finish while paused." }
                    activity.finish(changingPhotoNetwork ? "Applying network preference" : "Import paused")
                } else if case ImportFailure.needsCard(let file) = error {
                    if let job = progress.jobID { try? await history?.needsCard(job) }
                    guard id == runID else { return }
                    cardHint = "Reconnect the original card for " + file + "."
                    progress.stage = .connecting
                    activity.record(cardHint ?? "")
                } else {
                    if error is PhotoLibrary.AccessDenied { photosDenied = true }
                    self.error = error.localizedDescription
                    let underlying = error as NSError
                    if underlying.domain == NSCocoaErrorDomain && underlying.code == NSFileWriteOutOfSpaceError {
                        recoveryHint = "Free up storage on your iPhone and retry."
                    } else if progress.stage == .recording && progress.selected?.verdict?.decision != .review &&
                                progress.filename != nil && !sample {
                        recoveryHint = "The last edit was saved to Photos. Retrying could save another copy."
                    }
                    activity.finish(error.localizedDescription, issue: true)
                }
                await refreshSuggestions(id, storage: true)
            }
        }
    }

    @discardableResult
    func pauseCameraIfNeeded() -> Bool {
        #if DEBUG || MUFFLY_EVIDENCE_CANARY
        detailCandidate = nil
        #endif
        guard input != .sample, reader != nil || usb != nil || cameraFolder.name != nil else { return false }
        if copying && !copy.safeToUnplug {
            cardHint = "Copy interrupted. Reopen Muffly and reconnect the same card to continue."
        }
        stopReader()
        if cameraFolder.name != nil { cameraFolder.rearm() }
        return true
    }

    func stop() {
        guard isRunning || reader != nil || resumeWake != nil else { return }
        cancelResume()
        stopReader()
        #if DEBUG || MUFFLY_EVIDENCE_CANARY
        detailAccess?.finishImport()
        #endif
        setPaused(true)
        isStopping = processing
        if input != .sample && testService == nil { PhotoBackground.cancel() }
        activity.record("Pause requested")
        task?.cancel()
    }
}

extension ImportModel {
    func acceptStills(owner: UUID, count: Int, policy: PhotoSavePolicy? = nil, focusNote: String? = nil,
                      copyItem: @MainActor (_ index: Int, _ directory: URL) async throws -> URL) async {
        guard owner == (testService?.userID ?? account.userID), input != .sample, count > 0 else { return }
        guard !takingInbox else { inboxError = "Another selection is still copying. Try again when it finishes."; return }
        takingInbox = true
        inboxError = nil
        let token = UUID()
        inboxProgress = "Copying 0 of \(count)"
        defer {
            if (testService?.userID ?? account.userID) == owner {
                inboxProgress = nil
                takingInbox = false
            }
        }
        // Freeze the note before the first provider can suspend. A draft
        // typed while iCloud is copying belongs to the following selection.
        let note = policy == nil ? takeFocus(owner: owner) : focusNote
        var stored = false
        defer { if !stored && policy == nil { restoreFocus(note, owner: owner) } }
        do {
            let db = try queue(owner)
            var batch = PhoneBatch(id: token, owner: owner, expected: count, created: Date().timeIntervalSince1970,
                                   files: [], autoSaveTenths: (policy ?? savePolicy).cutoff, focusNote: note)
            try await db.beginInbox(batch)
            let folder = db.phoneDirectory(token)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<count {
                try Task.checkCancellation()
                guard owns(db) else { return }
                let url = try await PhotoTrace(db, UUID(), token, .copy, local: true).run {
                    try await copyItem(index, folder)
                }
                guard owns(db) else { return }
                batch.files.append(url.lastPathComponent)
                inboxProgress = "Copying \(index + 1) of \(count)"
            }
            // The manifest is a commit marker. Partial picker selections never
            // reach Dot. A complete manifest can finish preparation on relaunch.
            try batch.save(in: folder)
            stored = true
            inboxProgress = "Preparing \(count) stills"
            try await PhoneInbox.prepare(batch, in: db)
            guard owns(db) else { return }
            if !stopped {
                if testService == nil { PhotoBackground.schedule() }
                if processing { consumer?.addedWork = true }
                else if !changingPhotoNetwork && error == nil { drain() }
            }
        } catch {
            guard (testService?.userID ?? account.userID) == owner else { return }
            inboxError = stored ? "Selection stored. Reopen to retry preparation. " + error.localizedDescription :
                "Nothing queued from this selection. " + error.localizedDescription
        }
        await refreshSuggestions(runID, storage: true)
    }

    func keepOriginals(_ id: UUID) async {
        guard let history, owns(history), !takingInbox else { return }
        do {
            try await history.keepOriginals(id)
            if owns(history) { inboxError = nil; await refreshSuggestions(runID, storage: true) }
        } catch { if owns(history) { inboxError = error.localizedDescription } }
    }
}
