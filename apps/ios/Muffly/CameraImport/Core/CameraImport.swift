import Foundation

struct ImportProgress {
    enum Stage: Equatable {
        case connecting, preparing, authorizingPhotos, reading, transferring
        case checking, uploadingPreview, queued, selecting, uploadingRAW, developing
        case downloading, saving, recording, confirming, rejected, offline, failed, finished
    }

    var stage = Stage.connecting
    var sourceName = ""
    var filename: String?
    var fileBytes: Int64 = 0
    var detail: String?
    var rawFiles = 0
    var knownShots = 0
    var recovered = 0
    var total = 0
    var copied = 0
    var timing = CopyTiming()
    var safeToUnplug = false
    var canBackground = false
    var previewsSent = 0
    var previewTotal = 0
    var burstsDone = 0
    var bursts = 0
    var editsDone = 0
    var serverEditsDone = 0
    var previewBurstsInFlight = 0
    var previewBurstsQueued = 0
    var editDownloadsInFlight = 0
    var editDownloadsQueued = 0
    var editDownloadsDone = 0
    var edits = 0
    var rawUploadsInFlight = 0
    var rawUploadsQueued = 0
    var usage = PhotoTransferUsage()
    var remainingUploadBytes: Int64?
    var plannedUploadBytes: Int64 = 0
    var plannedPreviewBytes: Int64 = 0
    var plannedRAWBytes: Int64 = 0
    var estimatedDownloadBytes: Int64 = 0
    var rates = ImportRates()
    var reviewed = 0
    var picked = 0
    var pending = 0
    var skipped = 0
    var failed = 0
    var current: Data?
    var selected: RankedFrame?
    var jobID: UUID?
    var suggestionsAdded = 0
    var previews: [PickPreview] = []

    // Transfers overlap. Keep the measurements, but only show rates for work still in progress.
    func liveRates(running: Bool, workload: ImportWorkload? = nil, activeEditRate: RollingRate? = nil) -> ImportRates {
        var live = ImportRates()
        guard running, ![.finished, .failed, .offline].contains(stage) else { return live }
        if !safeToUnplug && copied < total { live.copy = rates.copy }
        if previewBurstsInFlight > 0 && previewsSent < previewTotal { live.previews = rates.previews }
        if rawUploadsInFlight > 0 { live.raws = rates.raws }
        if editDownloadsInFlight > 0 { live.downloads = rates.downloads }
        if burstsDone < bursts { live.shortlists = rates.shortlists }
        if let workload {
            if workload.previews >= workload.frames { live.previews = .init() }
            if workload.ranked >= workload.bursts { live.shortlists = .init() }
            if workload.edited < workload.edits, let activeEditRate { live.edits = activeEditRate }
        } else if serverEditsDone < edits {
            live.edits = rates.edits
        }
        return live
    }
}

/// Cumulative measurements over a moving sixty-second observation window.
struct RollingRate: Sendable {
    private struct Sample: Sendable { let time: TimeInterval; let value: Int64 }
    private var samples: [Sample] = []

    mutating func observe(_ value: Int64, at now: TimeInterval) {
        if samples.last?.value == value { return }
        samples.append(Sample(time: now, value: value))
        if let first = samples.lastIndex(where: { $0.time <= now - 60 }), first > 0 {
            samples.removeFirst(first)
        }
    }

    func perSecond(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard let last = samples.last, last.time >= now - 60 else { return nil }
        let baseline = samples.last(where: { $0.time <= now - 60 }) ?? samples.first
        guard let baseline, last.value > baseline.value else { return nil }
        let elapsed = now - max(now - 60, baseline.time)
        guard elapsed >= 0.5 else { return nil }
        return Double(last.value - baseline.value) / elapsed
    }
}

struct ImportRates: Sendable {
    var copy = RollingRate()
    var previews = RollingRate()
    var raws = RollingRate()
    var downloads = RollingRate()
    var shortlists = RollingRate()
    var edits = RollingRate()

    mutating func observe(_ state: ImportProgress, at now: TimeInterval) {
        copy.observe(state.timing.bytes, at: now)
        previews.observe(state.usage.previewUploaded, at: now)
        raws.observe(state.usage.rawUploaded, at: now)
        downloads.observe(state.usage.downloaded, at: now)
        shortlists.observe(Int64(state.burstsDone), at: now)
        edits.observe(Int64(state.serverEditsDone), at: now)
    }
}

/// Busy times overlap. A read measures the source request, including writing
/// its temporary file, not the theoretical speed of the USB connection.
struct CopyTiming: Sendable {
    var bytes: Int64 = 0
    var previewBytes: Int64 = 0
    var read: TimeInterval = 0
    var staging: TimeInterval = 0
    var preview: TimeInterval = 0
    var elapsed: TimeInterval = 0
}

struct PickPreview {
    let data: Data
    let filename: String
    let selection: RankedFrame?
}

enum ImportFailure: LocalizedError {
    case needsCard(String), worker(String), photoSave(String), storage(Int64, Int64)

    var errorDescription: String? {
        switch self {
        case .needsCard(let file): "Reconnect the original card to read \(file)."
        case .worker(let detail), .photoSave(let detail): detail
        case .storage(let required, let available):
            "Not enough iPhone storage. Remaining originals need " +
            ByteCountFormatter.string(fromByteCount: required, countStyle: .file) + " plus room for previews. " +
            ByteCountFormatter.string(fromByteCount: available, countStyle: .file) +
            " free. Free space and reconnect. Copied RAWs stay in Muffly and camera originals are untouched."
        }
    }
}

@MainActor
final class CameraImport {
    enum Recovery {
        case retry, cancel, skip
        var discards: Bool { self != .retry }
    }

    // Only the one queue consumer reads this flag. IDs and files live in SQLite.
    var addedWork = false
    private var issueRequests = [UUID: Recovery]()

    func resolve(_ id: UUID, _ recovery: Recovery) {
        issueRequests[id] = recovery
        addedWork = true
    }

    var refreshReview: (() async -> Void)?
    var requestedReview: (() -> Void)?
    var copiedWork: (() -> Void)?
    var readerIsCurrent: (() -> Bool)?
    var savePolicy: (() -> PhotoSavePolicy)?
    var requireSelection = false
    var takeFocusNote: (() -> String?)?
    var restoreFocusNote: (() -> Void)?
    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    var newCameraBatch: ((UUID) -> Void)?
    var detailWindow: ((UUID, String, Bool) -> Void)?
    var evidenceTrial: PhotoEvidenceTrial? {
        didSet { if oldValue !== evidenceTrial { oldValue?.retire() } }
    }
    #endif
    private let processor = PhotoProcessor()
    private let service: PhotoService
    private let destination: (any PhotoDestination)?
    private let history: ImportHistory
    private let pollInterval: Duration
    private let retryDelay: Duration?
    private let recoverJobFailures: Bool
    private let capacity: (URL) -> Int64?
    private var handoffs = [UUID: ContinuousClock.Instant]()
    private var stageIssues: [UUID: PhotoJobIssue] = [:]
    private var missingCards = Set<UUID>()
    private var previewProgress = [UUID: Int]()
    private var editResults = Set<UUID>()
    private var usageBaseline = PhotoTransferUsage()
    private var pendingPreviews = [URL: Int64]()
    private var pendingOriginals = [UUID: Int64]()
    private var checkingOriginals = Set<UUID>()
    private var releasedCopies = Set<UUID>()
    private var completeCopyReads = [UUID: PhotoJob]()
    private var lastUsagePublish: TimeInterval = 0
    private var state = ImportProgress()
    private var update: (ImportProgress) -> Void = { _ in }
    private var source: CameraSource?
    private var available = Set<String>()
    private var resumedSources = [String: Shot]()

    init(service: PhotoService, destination: (any PhotoDestination)?, history: ImportHistory,
         pollInterval: Duration = .seconds(3), retryDelay: Duration? = .seconds(8),
         recoverJobFailures: Bool = true,
         capacity: @escaping (URL) -> Int64? = { url in
             #if os(iOS)
             try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
             #else
             (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
             #endif
         }) {
        self.service = service
        self.destination = destination
        self.history = history
        self.pollInterval = pollInterval
        self.retryDelay = retryDelay
        self.recoverJobFailures = recoverJobFailures
        self.capacity = capacity
    }

    /// Passing no source drains work that can finish without the camera, including pending receipts.
    func run(source: CameraSource?, copyOnly: Bool = false, recovery: Recovery? = nil, recoveryJob: UUID? = nil,
             reprocess: Set<String>? = nil,
             update: @escaping (ImportProgress) -> Void) async throws -> ImportProgress {
        guard service.userID == history.owner else { throw PhotoServiceError.invalidResponse }
        if reprocess != nil && (!copyOnly || source == nil) { throw PhotoServiceError.invalidResponse }
        self.update = update
        self.source = source
        state = ImportProgress()
        handoffs.removeAll()
        stageIssues.removeAll()
        missingCards.removeAll()
        previewProgress.removeAll()
        editResults.removeAll()
        usageBaseline = service.usage
        pendingPreviews.removeAll()
        pendingOriginals.removeAll()
        checkingOriginals.removeAll()
        releasedCopies.removeAll()
        completeCopyReads.removeAll()
        lastUsagePublish = 0
        let baseline = state
        state.rates.observe(baseline, at: ProcessInfo.processInfo.systemUptime)
        service.onUsage = { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // The upload callback reconciles the matching pending object
            // immediately after its acknowledgement. Publish both together.
            if now - lastUsagePublish >= 0.5,
               service.usage.confirmed.bytes - usageBaseline.confirmed.bytes == state.usage.confirmed.bytes {
                lastUsagePublish = now
                publish()
            }
        }
        defer {
            #if DEBUG || MUFFLY_EVIDENCE_CANARY
            evidenceTrial?.stop()
            #endif
            self.source?.disconnect()
            self.source = nil
            if state.rawUploadsInFlight != 0 || state.rawUploadsQueued != 0 ||
                state.previewBurstsInFlight != 0 || state.previewBurstsQueued != 0 ||
                state.editDownloadsInFlight != 0 || state.editDownloadsQueued != 0 {
                state.previewBurstsInFlight = 0
                state.previewBurstsQueued = 0
                state.editDownloadsInFlight = 0
                state.editDownloadsQueued = 0
                state.rawUploadsInFlight = 0
                state.rawUploadsQueued = 0
                publish()
            }
            service.onUsage = nil
            self.update = { _ in }
            available.removeAll()
            resumedSources.removeAll()
        }

        var jobs = copyOnly ? [] : try await history.pending()
        if source == nil {
            let first = jobs.first
            jobs.removeAll { job in
                let target = recovery != nil && job.id == recoveryJob
                return (job.copying == true && !(target && recovery?.discards == true)) ||
                    (job.issue != nil && !target && recovery == nil)
            }
            if jobs.isEmpty, let first, first.copying == true && !recoverJobFailures {
                state.jobID = first.id
                announce(.checking)
                throw ImportFailure.needsCard(first.shots[0].original.name)
            }
        }
        // Other bursts may also be in flight. Retry/cancel the *displayed*
        // edit even if its parent was replaced after the others were queued.
        if recovery != nil, let recoveryJob {
            guard let index = jobs.firstIndex(where: { $0.id == recoveryJob }) else {
                if recovery == .retry { await history.diagnose(recoveryJob, nil, .retry, .blocked, local: true) }
                throw PhotoServiceError.invalidResponse
            }
            let target = jobs.remove(at: index)
            jobs.insert(target, at: 0)
        }
        if recoverJobFailures && !copyOnly {
            let target = recovery == nil ? nil : jobs.first?.id
            jobs.removeAll { $0.issue != nil && $0.id != target }
            if recovery == .retry, let first = jobs.first, first.issue != nil {
                jobs[0].issue = nil
                try await history.store(jobs[0])
            }
        }
        if let source {
            let known = try await history.skippableMetadata()
            try Task.checkCancellation()
            let batch = UUID()
            let scan = PhotoTrace(history, UUID(), batch, .source, local: true)
            let catalog = try await scan.run { try await source.connect(skippingMetadataFor: known) }
            try Task.checkCancellation()
            state.sourceName = catalog.name
            state.rawFiles = catalog.files.count(where: \.isRAW)
            announce(.preparing)
            let snapshot = try await history.catalogState()
            if let reprocess {
                try await history.validateReprocess(reprocess)
            }
            let index = try await history.rawIndex(known: snapshot.known)
            let files = try await Self.prepare(catalog, source: source, known: snapshot.known,
                                              index: index, history: history, reprocess: reprocess) { [self] file in
                announce(.preparing, file)
            }
            if let reprocess {
                let found = files.jobs.flatMap { $0.shots.map(\.original.id) }
                guard found.count == reprocess.count, Set(found) == Set(reprocess.map(RAWFingerprint.sourceID)) else {
                    await scan.log(.missing)
                    throw ImportFailure.worker("Couldn’t match every selected RAW. Reconnect the original card using the same USB or Files method, or choose fewer shots. No new batch started.")
                }
            } else if copyOnly {
                jobs = snapshot.interrupted.filter { job in
                    // A staged sibling cannot authorize a different generation
                    // of a missing file. Leave that burst waiting for its bytes.
                    let waiting = job.shots.map(\.original.historyID).filter(index.waiting.contains)
                    if !waiting.isEmpty { return waiting.allSatisfy { files.resume[$0] != nil } }
                    return job.shots.contains { files.ids.contains($0.original.id) }
                }
            }
            resumedSources = files.resume
            available = files.ids
            state.knownShots = files.known
            if reprocess == nil {
                do { try await recover(files.matches, index: index) }
                catch { await scan.log(.failure(error)); throw error }
            }
            try checkReader()
            if files.jobs.isEmpty && jobs.isEmpty { await scan.log(files.known > 0 ? .processed : .noEligible) }
            jobs += files.jobs
            if copyOnly {
                do { try await checkSpace(jobs) }
                catch { await scan.log(.failure(error)); throw error }
                // Reconnected parts keep their own original import. Only new shots
                // from this scan join the new editorial batch.
                let protect = requireSelection && reprocess == nil && !files.jobs.isEmpty
                let cutoff = protect ? 0 : (savePolicy?() ?? (reprocess == nil ? PhotoSavePolicy() : .reviewFirst)).cutoff
                let firstNew = jobs.count - files.jobs.count
                let note = files.jobs.isEmpty ? nil : takeFocusNote?()
                for i in jobs.indices {
                    jobs[i].copying = true
                    if i >= firstNew {
                        jobs[i].batch = batch
                        jobs[i].part = PhotoBatchPart(index: i - firstNew, count: files.jobs.count,
                                                     autoSaveTenths: cutoff, focusNote: note)
                    }
                }
                do { try await history.enqueue(jobs, source: catalog.name, reviewBatch: protect ? batch : nil) }
                catch {
                    await scan.log(.storage)
                    if note != nil { restoreFocusNote?() }
                    throw error
                }
                #if DEBUG || MUFFLY_EVIDENCE_CANARY
                if reprocess == nil && !files.jobs.isEmpty { newCameraBatch?(batch) }
                #endif
            } else {
                try await history.enqueue(files.jobs)
            }
            for job in jobs { await PhotoTrace(history, job, .queue).log(.queued) }
        } else if jobs.isEmpty {
            return state
        } else {
            state.sourceName = "Saved queue"
        }

        state.total = jobs.reduce(0) { $0 + $1.shots.count }
        state.pending = jobs.count
        // Nothing on the network may hold the camera open. Validate the entire
        // manifest (including later bursts) before promising it can go away.
        if recovery?.discards != true {
            let start = ProcessInfo.processInfo.systemUptime
            do {
                try await stage(jobs, releaseDuringCopy: copyOnly)
            } catch {
                // Another app or the preview cache can consume the headroom
                // after admission. Recount only slots that still need a copy.
                if copyOnly, (error as? CocoaError)?.code == .fileWriteOutOfSpace ||
                    (error as? POSIXError)?.code == .ENOSPC {
                    try await checkSpace(jobs, interrupted: true)
                }
                throw error
            }
            try Task.checkCancellation()
            for i in jobs.indices {
                if let issue = stageIssues[jobs[i].id] {
                    jobs[i].issue = issue
                    jobs[i].retryIntent = nil
                }
                if missingCards.contains(jobs[i].id) { jobs[i].copying = true }
            }
            self.source?.disconnect()
            self.source = nil
            available.removeAll()
            if copyOnly {
                // A released burst may already have been ranked, saved or
                // removed by the independent consumer. Never write its old
                // capture manifest again.
                var remaining = jobs.filter { !releasedCopies.contains($0.id) }
                for i in remaining.indices where !missingCards.contains(remaining[i].id) { remaining[i].copying = nil }
                try await history.enqueue(remaining, copied: true)
                if !remaining.isEmpty { copiedWork?() }
            }
            state.timing.elapsed = ProcessInfo.processInfo.systemUptime - start
            state.safeToUnplug = (state.total > 0 || state.recovered > 0) && state.copied == state.total
            state.jobID = nil
            state.selected = nil
            if state.safeToUnplug || copyOnly { announce(.checking) }
            if copyOnly { return state }
            if recoverJobFailures {
                try await history.enqueue(jobs.filter { $0.issue != nil || $0.copying == true })
                state.failed += jobs.filter { $0.issue != nil }.reduce(0) { $0 + $1.shots.count }
                jobs.removeAll { $0.issue != nil || $0.copying == true }
                state.pending = jobs.count
            }
        }

        count(jobs)
        if !recoverJobFailures && jobs.contains(where: \.started) { try await service.resumeTransfers() }
        let choice = recovery
        var initial = [UUID: PhotoStatus]()
        if state.safeToUnplug && !recoverJobFailures {
            // Give iOS every burst's previews before waiting for a single ranking.
            initial = try await submit(&jobs)
            jobs.removeAll { $0.issue != nil || $0.copying == true }
            state.pending = jobs.count
        }
        if recoverJobFailures {
            // All new originals and manifests are durable; background transfer
            // workers can hand files to iOS as slots become available.
            state.canBackground = true
            publish()
        }
        // The queue consumer alone mutates the journal. Up to three independent
        // RAW transfers run in the system background URLSession while the same
        // consumer polls other ranks/edits and handles completed transfers.
        try await withThrowingTaskGroup(of: Void.self) { group in
            let rawPool = TransferPool()
            let previews = TransferPool()
            let downloads = TransferPool()
            defer { rawPool.close(); previews.close(); downloads.close() }
            for _ in 0..<Self.rawConcurrency {
                group.addTask { @MainActor [self, rawPool] in await transferWorker(rawPool) }
            }
            for _ in 0..<2 {
                group.addTask { @MainActor [self, previews] in await transferWorker(previews) }
            }
            for _ in 0..<2 {
                group.addTask { @MainActor [self, downloads] in await transferWorker(downloads) }
            }
            try await drain(jobs, initial: initial, recovery: choice, rawPool: rawPool, previews: previews, downloads: downloads)
            rawPool.close()
            previews.close()
            downloads.close()
            try await group.waitForAll()
        }
        try Task.checkCancellation()
        state.current = nil
        state.selected = nil
        state.jobID = nil
        announce(.finished)
        return state
    }

    private struct TransferWork: Sendable {
        enum Kind: Sendable { case raw(URL, String), previews([PreviewUpload]), edit(URL, String) }
        let job: PhotoJob
        let kind: Kind
        var isRAW: Bool { if case .raw = kind { return true }; return false }
        var isEdit: Bool { if case .edit = kind { return true }; return false }
    }

    private struct TransferResult: Sendable {
        let work: TransferWork
        let error: Error?
    }

    private func download(_ job: PhotoJob, _ path: String, _ url: URL) async throws {
        let trace = PhotoTrace(history, job, .download)
        try await trace.run {
            try await service.download(path: path, to: url)
            trace.bytes = PhotoTrace.size(url)
        }
    }

    private func transferWorker(_ pool: TransferPool) async {
        while let work = await pool.next() {
            let error: Error?
            do {
                try Task.checkCancellation()
                switch work.kind {
                case .raw(let url, let path):
                    try await PhotoTrace(history, work.job, .original, bytes: PhotoTrace.size(url)).run {
                        try await uploadOriginal(url, path: path, id: work.job.id)
                    }
                case .previews(let files):
                    let bytes = files.reduce(Int64(0)) { $0 + (PhotoTrace.size($1.url) ?? 0) }
                    try await PhotoTrace(history, work.job, .preview, bytes: bytes).run {
                        try await uploadPreviews(files, uploaded: { [self] in
                            markPreview(work.job, count: (previewProgress[work.job.id] ?? 0) + 1)
                        }) {}
                    }
                case .edit(let url, let path):
                    try await download(work.job, path, url)
                    do { try await PhotoTrace(history, work.job, .cache).run { try await processor.validateResult(url) } }
                    catch PhotoProcessor.ProcessingError.invalidResult {
                        try? FileManager.default.removeItem(at: url)
                        throw PhotoProcessor.ProcessingError.invalidResult
                    }
                }
                error = nil
            } catch let failure { error = failure }
            pool.complete(TransferResult(work: work, error: error))
        }
    }

    private func markPreview(_ job: PhotoJob, count: Int) {
        let next = min(job.shots.count, max(previewProgress[job.id] ?? 0, count))
        let previous = previewProgress[job.id] ?? 0
        guard next != previous else { return }
        previewProgress[job.id] = next
        state.previewsSent += next - previous
        publish()
    }

    /// Worker slots pull their next file immediately, even while the queue
    /// consumer is awaiting an unrelated ranking or edit download.
    @MainActor private final class TransferPool {
        private var waiting = [TransferWork]()
        private var workers = [CheckedContinuation<TransferWork?, Never>]()
        private var active = Set<UUID>()
        private var completed = [TransferResult]()
        private var closed = false

        var inFlight: Int { active.count }
        var queued: Int { waiting.count }
        var pending: Int { active.count + waiting.count + completed.count }
        var ids: Set<UUID> {
            active.union(waiting.map { $0.job.id }).union(completed.map { $0.work.job.id })
        }

        func enqueue(_ upload: TransferWork) {
            guard !closed else { return }
            if workers.isEmpty { waiting.append(upload) }
            else {
                active.insert(upload.job.id)
                workers.removeFirst().resume(returning: upload)
            }
        }

        func next() async -> TransferWork? {
            guard !closed, !Task.isCancelled else { return nil }
            if !waiting.isEmpty {
                let upload = waiting.removeFirst()
                active.insert(upload.job.id)
                return upload
            }
            return await withCheckedContinuation { workers.append($0) }
        }

        func complete(_ result: TransferResult) {
            active.remove(result.work.job.id)
            completed.append(result)
        }

        func takeCompleted() -> [TransferResult] {
            defer { completed.removeAll(keepingCapacity: true) }
            return completed
        }

        func close() {
            closed = true
            waiting.removeAll()
            workers.forEach { $0.resume(returning: nil) }
            workers.removeAll()
        }
    }

    private static let rawConcurrency = 3

    private func drain(_ input: [PhotoJob], initial statuses: [UUID: PhotoStatus], recovery: Recovery?,
                       rawPool: TransferPool, previews: TransferPool, downloads: TransferPool) async throws {
        var jobs = Array(input.reversed())
        var initial = statuses
        var choice = input.isEmpty ? nil : recovery
        var submitted = [PhotoJob]()
        var submitting = true
        var retries: [(job: PhotoJob, due: ContinuousClock.Instant, raw: Bool)] = []
        var nextPoll: ContinuousClock.Instant?
        let tick = max(.milliseconds(10), min(.milliseconds(200), pollInterval))

        while !jobs.isEmpty || !submitted.isEmpty || rawPool.pending > 0 || previews.pending > 0 || downloads.pending > 0 || !retries.isEmpty || addedWork || !issueRequests.isEmpty {
            try Task.checkCancellation()

            for result in rawPool.takeCompleted() + previews.takeCompleted() + downloads.takeCompleted() {
                try Task.checkCancellation()
                if let error = result.error {
                    if recoverJobFailures, let issue = jobIssue(error) {
                        var job = result.work.job
                        job.issue = issue
                        job.retryIntent = nil
                        try await history.store(job)
                        state.failed += job.shots.count
                        if job.selection == nil { state.burstsDone += 1 } else { state.editsDone += 1 }
                        await refreshReview?()
                    } else if retryable(error), let delay = retryWait(error) {
                        // The request may have reached Storage despite a lost
                        // response. Re-enter through photo_status after backoff.
                        await PhotoTrace(history, result.work.job, .queue).log(.backoff)
                        retries.append((result.work.job, ContinuousClock.now.advanced(by: delay), result.work.isRAW))
                        announce(.offline, detail: error.localizedDescription + " Transfer queued on this iPhone.")
                    } else { throw error }
                } else {
                    if result.work.isEdit {
                        try await history.markReceived(result.work.job.id)
                        state.editDownloadsDone += 1
                    } else if !result.work.isRAW {
                        try await history.markPreviews(result.work.job, sent: result.work.job.shots.count)
                    }
                    submitted.append(result.work.job)
                }
            }
            let now = ContinuousClock.now
            let dueRetries = retries.filter { $0.due <= now }.map(\.job)
            retries.removeAll { $0.due <= now }
            jobs.append(contentsOf: dueRetries.reversed())

            let pending = jobs.count + submitted.count + rawPool.pending + previews.pending + downloads.pending + retries.count
            let rawQueued = rawPool.queued + retries.count(where: \.raw)
            if state.rawUploadsInFlight != rawPool.inFlight || state.rawUploadsQueued != rawQueued ||
                state.previewBurstsInFlight != previews.inFlight || state.previewBurstsQueued != previews.queued ||
                state.editDownloadsInFlight != downloads.inFlight || state.editDownloadsQueued != downloads.queued ||
                state.pending != pending {
                state.previewBurstsInFlight = previews.inFlight
                state.previewBurstsQueued = previews.queued
                state.editDownloadsInFlight = downloads.inFlight
                state.editDownloadsQueued = downloads.queued
                state.rawUploadsInFlight = rawPool.inFlight
                state.rawUploadsQueued = rawQueued
                state.pending = pending
                publish()
            }

            // Do not insert new work ahead of an explicit Retry or Skip.
            if addedWork && choice == nil {
                addedWork = false
                let known = Set((jobs + submitted).map(\.id))
                    .union(rawPool.ids).union(previews.ids).union(downloads.ids).union(retries.map { $0.job.id })
                var extra = try await history.pending().filter { $0.copying != true && $0.issue == nil && !known.contains($0.id) }
                if !extra.isEmpty {
                    if !recoverJobFailures { state.canBackground = false }
                    count(extra)
                    state.total += extra.reduce(0) { $0 + $1.shots.count }
                    state.pending += extra.count
                    if !recoverJobFailures {
                        initial.merge(try await submit(&extra)) { _, new in new }
                        extra.removeAll { $0.issue != nil || $0.copying == true }
                    }
                    jobs.append(contentsOf: extra.reversed())
                    state.pending = jobs.count + submitted.count + rawPool.pending + previews.pending + downloads.pending + retries.count
                    submitting = true
                }
            }

            // A failed comparison can hold the other parts of its own import.
            // Resolve the actual blocked job without stopping unrelated transfers.
            if choice == nil, let request = issueRequests.first {
                issueRequests.removeValue(forKey: request.key)
                if var blocked = try await history.pending().first(where: { $0.id == request.key && $0.issue != nil }) {
                    if request.value == .retry {
                        blocked.issue = nil
                        try await history.store(blocked)
                    }
                    jobs.append(blocked)
                    choice = request.value
                } else if request.value == .retry {
                    await history.diagnose(request.key, nil, .retry, .blocked, local: true)
                }
            }

            if jobs.isEmpty {
                // Keep the fill loop responsive while uploads run, without
                // increasing the server's normal status-polling cadence.
                if submitted.isEmpty {
                    if rawPool.pending > 0 || previews.pending > 0 || downloads.pending > 0 || !retries.isEmpty {
                        try await Task.sleep(for: tick)
                    }
                    continue
                }
                if !submitting {
                    nextPoll = nextPoll ?? ContinuousClock.now.advanced(by: pollInterval)
                    if let nextPoll, nextPoll > ContinuousClock.now {
                        try await Task.sleep(for: min(tick, ContinuousClock.now.duration(to: nextPoll)))
                        continue
                    }
                }
                nextPoll = nil
                jobs = submitted.reversed()
                submitted.removeAll()
                submitting = false
            }

            var job = jobs.removeLast()
            try Task.checkCancellation()
            state.current = nil
            state.selected = job.selection
            state.jobID = job.id
            let directory = history.directory.appendingPathComponent(job.id.uuidString.lowercased())
            var status = initial.removeValue(forKey: job.id)
            let requested = choice
            var outcome: Outcome?
            while outcome == nil {
                try Task.checkCancellation()
                do {
                    outcome = try await process(&job, recovery: &choice, initial: status, submitting: submitting)
                } catch {
                    try Task.checkCancellation()
                    status = nil
                    if recoverJobFailures, let issue = jobIssue(error) {
                        job.issue = issue
                        job.retryIntent = nil
                        try await history.store(job)
                        state.failed += job.shots.count
                        outcome = .blocked
                    } else if recoverJobFailures, case ImportFailure.needsCard = error {
                        job.copying = true
                        try await history.store(job)
                        outcome = .blocked
                    } else if recoverJobFailures, requested == nil, retryable(error), let delay = retryWait(error) {
                        // Ordinary status/selection/download failures should not
                        // monopolize the journal consumer. Explicit Retry/Skip
                        // keeps its existing targeted recovery semantics.
                        await PhotoTrace(history, job, .queue).log(.backoff)
                        retries.append((job, ContinuousClock.now.advanced(by: delay), false))
                        announce(.offline, detail: error.localizedDescription + " Retrying this job automatically.")
                        outcome = .deferred
                    } else {
                        try await retry(error)
                    }
                }
            }
            guard let outcome else { continue }
            switch outcome {
            case .transfer(let work):
                if work.isRAW { rawPool.enqueue(work) }
                else if work.isEdit { downloads.enqueue(work) }
                else { previews.enqueue(work) }
                choice = nil
                continue
            case .deferred:
                choice = nil
                continue
            case .submitted:
                submitted.append(job)
                continue
            case .blocked:
                // Keep the manifest and files for Retry or Skip. Other jobs continue.
                if job.selection == nil { state.burstsDone += 1 } else { state.editsDone += 1 }
                choice = nil
                await refreshReview?()
                continue
            case .children(let children):
                state.burstsDone += 1
                state.edits += children.count
                jobs.append(contentsOf: children.reversed())
                state.reviewed += job.shots.count - children.count
            case .finished, .cancelled:
                let discarded: Bool
                if case .cancelled = outcome { discarded = true } else { discarded = requested?.discards == true }
                try await history.remove(job, discarded: discarded, rememberCopied: requested == .skip)
                if job.selection == nil { state.burstsDone += 1 } else { state.editsDone += 1 }
                state.reviewed += job.shots.count
            }
            // Some RAWs have no embedded thumbnail. Keep the existing
            // card previews for reviewing omitted frames in armed imports.
            if (try? await history.requiresSelection(job.batch)) == false {
                try? FileManager.default.removeItem(at: directory)
            }
            await refreshReview?()
            choice = nil
        }
        state.rawUploadsInFlight = 0
        state.rawUploadsQueued = 0
        state.pending = 0
    }

    private func publish() {
        state.usage = service.usage.since(usageBaseline)
        let raw = pendingOriginals.values.reduce(0, +)
        let previews = pendingPreviews.values.reduce(0, +)
        let confirmed = state.usage.confirmed
        state.remainingUploadBytes = checkingOriginals.isEmpty ? raw + previews : nil
        state.plannedRAWBytes = raw + confirmed.rawBytes
        state.plannedPreviewBytes = previews + confirmed.bytes - confirmed.rawBytes
        state.plannedUploadBytes = raw + previews + confirmed.bytes
        let average = state.usage.completedEdits > 0 ?
            state.usage.completedEditBytes / Int64(state.usage.completedEdits) : 8_000_000
        state.estimatedDownloadBytes = state.usage.downloaded + Int64(max(0, state.edits - state.editsDone)) * average
        let snapshot = state
        state.rates.observe(snapshot, at: ProcessInfo.processInfo.systemUptime)
        update(state)
    }

    // Only schedule objects the server still needs. On an ambiguous failure,
    // remove the attempt and let the next status check reconstruct the plan.
    private func planPreview(_ files: [PreviewUpload]) {
        for file in files {
            pendingPreviews[file.url] = PhotoTrace.size(file.url)
        }
    }

    private func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor () -> Void,
                                queued: @escaping @MainActor () -> Void) async throws {
        defer { for file in files { pendingPreviews[file.url] = nil } }
        try await service.uploadPreviews(files, uploaded: { [self] file in
            pendingPreviews[file.url] = nil
            uploaded()
        }, queued: queued)
    }

    private func uploadOriginal(_ url: URL, path: String, id: UUID) async throws {
        defer {
            checkingOriginals.remove(id)
            pendingOriginals[id] = nil
        }
        try await service.uploadRAW(url, path: path) { [self] remaining in
            checkingOriginals.remove(id)
            pendingOriginals[id] = remaining
            publish()
        }
    }

    private func count(_ jobs: [PhotoJob]) {
        for job in jobs {
            if job.saved { state.picked += 1 }
            if job.selection != nil { state.edits += 1 }
            else {
                state.bursts += 1
                state.previewTotal += job.shots.count
            }
        }
    }

    private nonisolated static func prepare(_ catalog: CameraCatalog, source: CameraSource, known: Set<String>,
                                            index: RAWIndex, history: ImportHistory, reprocess: Set<String>?,
                                            checking: @MainActor (CameraFile) -> Void) async throws
        -> (jobs: [PhotoJob], known: Int, ids: Set<String>, resume: [String: Shot], matches: [String: CameraFile]) {
        let paired = Shot.selection(catalog.files, excluding: []).shots
        let counts = Dictionary(grouping: paired, by: \.original.byteCount)
        var digests = index.digests
        var matches = [String: CameraFile]()
        var legacySizes = [Int64: Bool]()
        var resume = [String: Shot]()
        var shots = [Shot]()
        let requested = Dictionary(grouping: reprocess ?? [], by: RAWFingerprint.sourceID)
        for shot in paired {
            try Task.checkCancellation()
            var file = shot.original
            if reprocess != nil && requested[file.id] == nil { continue }
            if PreviousRAW(file.id) == nil {
                // Non-card sources (including the scripted sample) own their identities.
                if reprocess != nil || known.isDisjoint(with: shot.ids) { shots.append(shot) }
                continue
            }
            if let targets = requested[file.id] {
                guard targets.count == 1, let id = targets.first else { continue }
                await checking(file)
                let digest = try await source.rawDigest(file)
                if let expected = index.byID[id], digest != expected { continue }
                // A legacy rerun identifies today's bytes only. Leave the
                // original metadata-only archive entry untouched.
                let version = index.byID[id] == nil ? "sha256:\(digest)|\(file.id)" : id
                file.fingerprint = RAWFingerprint(id: version, sha256: digest)
            } else {
                let legacy = known.contains(file.id) && !index.sources.contains(file.id)
                if legacy && index.resume.isEmpty {
                    // A metadata-only key may now name a renamed original. Only
                    // probe when its bytes could repair a separate, bound slot.
                    let size = file.byteCount
                    if legacySizes[size] == nil {
                        legacySizes[size] = false
                        for slot in index.retained.values.joined() where size <= 0 || size == slot.file.byteCount {
                            if try await history.needsRepair(slot) { legacySizes[size] = true; break }
                        }
                    }
                    guard legacySizes[size] == true else { continue }
                }
                if file.byteCount <= 0 || counts[0] != nil || index.sizes.contains(0) ||
                    index.sizes.contains(file.byteCount) || (counts[file.byteCount]?.count ?? 0) > 1 ||
                    index.sources.contains(file.id) {
                    await checking(file)
                    let digest = try await source.rawDigest(file)
                    if index.retained[digest] != nil { matches[digest] = file }
                    if let pending = index.resume[digest] {
                        for id in pending { resume[id] = shot }
                        continue
                    }
                    guard !legacy, digests.insert(digest).inserted else { continue }
                    let version = index.sources.contains(file.id) ? "sha256:\(digest)|\(file.id)" : file.id
                    file.fingerprint = RAWFingerprint(id: version, sha256: digest)
                } else if legacy { continue }
            }
            shots.append(Shot(original: file, companion: shot.companion))
        }
        return (Shot.bursts(shots).map { PhotoJob(shots: $0) }, reprocess == nil ? paired.count - shots.count : 0,
                Set(catalog.files.map(\.id)), resume, matches)
    }

    private func recover(_ matches: [String: CameraFile], index: RAWIndex) async throws {
        var repairs = [(RetainedRAW, CameraFile)]()
        for (digest, file) in matches {
            for slot in index.retained[digest] ?? [] {
                try checkReader()
                announce(.preparing, file, detail: "Checking retained original")
                if try await history.needsRepair(slot) { repairs.append((slot, file)) }
            }
        }
        var remaining = repairs.reduce(Int64(0)) { $0 + $1.0.file.byteCount }
        for (slot, file) in repairs {
            try checkReader()
            if let free = capacity(history.directory), remaining > free {
                throw ImportFailure.storage(remaining, free)
            }
            announce(.transferring, file, detail: "Recovering retained original")
            let scratch = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: scratch) }
            let copy = try await read(file, to: scratch)
            try checkReader()
            if try await history.restore(slot, from: copy, in: scratch) { state.recovered += 1 }
            remaining -= slot.file.byteCount
        }
    }

    private func checkReader() throws {
        try Task.checkCancellation()
        guard service.userID == history.owner, readerIsCurrent?() != false else { throw CancellationError() }
    }

    private func checkSpace(_ jobs: [PhotoJob], interrupted: Bool = false) async throws {
        guard let available = capacity(history.directory) else { return }
        var required: Int64 = 0
        for job in jobs {
            for i in job.shots.indices where await history.staged(job, i) == nil {
                required += max(0, job.shots[i].original.byteCount)
            }
        }
        if interrupted || required > available { throw ImportFailure.storage(required, available) }
    }

    private func jobIssue(_ error: Error) -> PhotoJobIssue? {
        let kind: PhotoJobIssue.Kind
        switch error {
        case is PhotoLibrary.AccessDenied: kind = .photos
        case is PhotoLibrary.NeedsForeground: kind = .foreground
        case is InboxError, CameraSelection.Failure.unexpectedResult,
             ImportFailure.worker, ImportFailure.photoSave, PhotoServiceError.invalidRAW,
             PhotoServiceError.rawPartsUnavailable, PhotoServiceError.invalidPreview,
             PhotoServiceError.http(413), is PhotoProcessor.ProcessingError:
            kind = .processing
        default: return nil
        }
        return PhotoJobIssue(kind: kind, message: error.localizedDescription)
    }

    private func retryable(_ error: Error) -> Bool {
        (error as? PhotoServiceError)?.retryable == true ||
            (error as? URLError).map {
                [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cancelled,
                 .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed].contains($0.code)
            } == true
    }

    private func retryWait(_ error: Error) -> Duration? {
        if case PhotoServiceError.transferSettled = error { return .milliseconds(200) }
        return retryDelay
    }

    private func retry(_ error: Error) async throws {
        try Task.checkCancellation()
        guard retryable(error), let retryDelay = retryWait(error) else { throw error }
        announce(.offline, detail: error.localizedDescription + " Queued on this iPhone. Retrying automatically.")
        try await Task.sleep(for: retryDelay)
        // Re-enter through status, even when an upload appeared to fail.
    }

    private func open(_ job: inout PhotoJob) async throws -> PhotoStatus {
        try Task.checkCancellation()
        if job.started { return try await PhotoTrace(history, job, .status).run { try await service.status(job: job.id) } }
        let status = try await PhotoTrace(history, job, .manifest).run {
            if let selected = job.selection {
                return try await service.keep(job: selected.parent, pick: selected.choice.pick)
            } else if let batch = job.batch, let part = job.part {
                return try await service.beginBatch(job: job.id, formats: job.formats, batch: batch, part: part)
            }
            return try await service.begin(job: job.id, formats: job.formats)
        }
        job.started = true
        try await history.store(job)
        return status
    }

    private func submit(_ jobs: inout [PhotoJob]) async throws -> [UUID: PhotoStatus] {
        while true {
            do { return try await upload(&jobs) }
            catch { try await retry(error) }
        }
    }

    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    private func updateDetailWindow(_ job: PhotoJob, _ status: PhotoStatus) {
        guard let detailWindow, let batch = job.batch, job.part != nil, status.directed == true,
              job.selection == nil, let first = job.shots.first, job.shots.allSatisfy({ $0.original.isRAW }),
              status.stage != .previews || !status.missing.isEmpty else { return }
        detailWindow(batch, first.original.name, status.stage == .previews)
    }
    #endif

    private func upload(_ jobs: inout [PhotoJob]) async throws -> [UUID: PhotoStatus] {
        var known = [UUID: PhotoStatus]()
        var files = [PreviewUpload]()
        for i in jobs.indices where jobs[i].selection == nil && !jobs[i].saved {
            state.jobID = jobs[i].id
            announce(.checking, detail: "Preparing burst \(i + 1) of \(jobs.count)")
            do {
                let status = try await open(&jobs[i])
                #if DEBUG || MUFFLY_EVIDENCE_CANARY
                updateDetailWindow(jobs[i], status)
                #endif
                if status.stage == .previews && !status.missing.isEmpty {
                    files += try previews(jobs[i], missing: status.missing)
                } else {
                    known[jobs[i].id] = status
                }
            } catch {
                try Task.checkCancellation()
                if recoverJobFailures, let issue = jobIssue(error) {
                    jobs[i].issue = issue
                    try await history.store(jobs[i])
                    state.failed += jobs[i].shots.count
                    state.previewTotal -= jobs[i].shots.count
                    state.burstsDone += 1
                } else if recoverJobFailures, case ImportFailure.needsCard = error {
                    jobs[i].copying = true
                    try await history.store(jobs[i])
                } else { throw error }
            }
        }
        state.jobID = nil
        state.previewsSent = state.previewTotal - files.count
        if !files.isEmpty {
            planPreview(files)
            state.current = try Data(contentsOf: files[0].url)
            announce(.uploadingPreview, detail: "\(files.count) previews")
            try await uploadPreviews(files, uploaded: { [self] in
                state.previewsSent += 1
                publish()
            }) { [self] in
                state.canBackground = true
                announce(.uploadingPreview, detail: "\(files.count) queued with iOS")
            }
            state.current = nil
        }
        state.canBackground = true
        return known
    }

    private func previews(_ job: PhotoJob, missing: [Int]) throws -> [PreviewUpload] {
        guard Set(missing).count == missing.count, missing.allSatisfy(job.shots.indices.contains) else {
            throw PhotoServiceError.invalidResponse
        }
        return try missing.map { index in
            let url = previewURL(job, index)
            guard FileManager.default.fileExists(atPath: url.path) else {
                if job.shots[index].original.isPhoneStill { throw InboxError.incomplete }
                throw ImportFailure.needsCard(job.shots[index].original.name)
            }
            return PreviewUpload(job: job.id, index: index, url: url)
        }
    }

    private enum Outcome { case children([PhotoJob]), transfer(TransferWork), deferred, submitted, blocked, cancelled, finished }

    private func process(_ job: inout PhotoJob, recovery: inout Recovery?,
                         initial: PhotoStatus?, submitting: Bool) async throws -> Outcome {
        // A batch on Dot's desk needs only one status check per interval.
        // Another card must still be able to transfer, edit and finish.
        if recovery == nil, job.retryIntent == nil, let batch = job.batch, let due = handoffs[batch], due > .now {
            return .submitted
        }
        announce(.checking, job.selection == nil ? nil : job.shots.first?.original, detail: job.selection?.label)
        if recovery == .cancel, !job.delivered, try await history.hasLocalRAW(job) {
            // Pausing must leave the server job resumable. A later Skip
            // ends processing but leaves the camera copy in custody.
            throw ImportFailure.worker("Paused with originals on this iPhone. Retry to continue or Skip to stop processing.")
        }
        if recovery?.discards == true, job.copying == true, !job.started, job.part == nil {
            state.skipped += job.shots.count
            return .finished
        }
        let discardRequested = recovery?.discards == true
        var status: PhotoStatus
        if let initial { status = initial }
        else { status = try await open(&job) }
        // Only a pending intent can retry. A dispatch interrupted before a
        // response follows ordinary status handling, including visible failure.
        if job.retryIntent == .pending, recovery == nil { recovery = .retry }
        if job.retryIntent == .dispatching { job.retryIntent = nil }
        if recovery?.discards == true, !job.delivered {
            // Ranking may have finished while the phone was offline. That parent is already terminal.
            if status.stage == .ranked && job.part == nil {
                state.skipped += job.shots.count
                return .finished
            }
            if status.stage != .cancelled { status = try await service.action(job: job.id, action: .cancelled) }
        } else if recovery == .retry, status.stage == .failed {
            if let detail = status.detail, PhotoJobIssue(kind: .processing, message: detail).damagedParts {
                throw ImportFailure.worker(detail)
            }
            recovery = nil
            let retry = PhotoTrace(history, job, .retry)
            await retry.log(.workerRetry) // Intent only. The request result records acceptance or failure.
            let id = job.id
            let pending = job.retryIntent == .pending
            var dispatched = false
            defer { if dispatched { job.retryIntent = nil } }
            do {
                status = try await retry.run {
                    try await service.retry(job: id) { [history] in
                        try Task.checkCancellation()
                        if pending { try await history.transitionRetry(id, to: .dispatching) }
                        dispatched = true
                    }
                }
            } catch is RetryCancelledBeforeSend {
                if pending { try await history.transitionRetry(id, to: .pending) }
                throw CancellationError()
            } catch let PhotoServiceError.http(code) where [400, 404, 422].contains(code) {
                throw ImportFailure.worker(PhotoServiceError.http(code).localizedDescription)
            }
        } else if recovery == .retry {
            if job.retryIntent == .pending {
                job.retryIntent = nil
                try await history.store(job)
            }
            await PhotoTrace(history, job, .retry).log(.localRetry)
        }
        recovery = nil

        let prefix = job.prefix(owner: service.userID)
        while true {
            try Task.checkCancellation()
            if job.selection != nil && [.ranked, .previews, .selecting].contains(status.stage) {
                throw PhotoServiceError.invalidResponse
            }
            // A server decision precedes download, Photos permission and the delivery receipt.
            if job.selection != nil, [.ready, .saved, .rejected].contains(status.stage) {
                if editResults.insert(job.id).inserted {
                    try await history.markEdited(job.id)
                    state.serverEditsDone = editResults.count
                }
            }
            #if DEBUG || MUFFLY_EVIDENCE_CANARY
            updateDetailWindow(job, status)
            #endif
            if recoverJobFailures && job.selection == nil {
                let previous = previewProgress[job.id]
                switch status.stage {
                case .previews: markPreview(job, count: max(0, job.shots.count - status.missing.count))
                case .selecting, .ranked, .rejected, .needRaw, .developing, .ready, .saved:
                    markPreview(job, count: job.shots.count)
                default: break
                }
                if let sent = previewProgress[job.id], previous != sent {
                    try await history.markPreviews(job, sent: sent)
                }
            }
            if let batch = job.batch, let waiting = status.waiting,
               status.stage == .selecting || status.stage == .developing {
                let now = ContinuousClock.now
                let due = now.advanced(by: pollInterval * 10)
                handoffs[batch] = due
                #if DEBUG || MUFFLY_EVIDENCE_CANARY
                if waiting == "previews_ready", status.stage == .selecting, status.directed == true,
                   let trial = evidenceTrial, let client = service as? SupabasePhotoService {
                    trial.start(client: client, batch: batch, history: history, processor: processor, expedite: { [weak self] in
                        // A late response must not change a subsequent handoff.
                        guard let self, handoffs[batch] == due else { return }
                        handoffs[batch] = now.advanced(by: pollInterval)
                    }) { [weak self] in
                        guard let self else { return false }
                        return state.rawUploadsInFlight == 0 && state.previewBurstsInFlight == 0 &&
                            state.editDownloadsInFlight == 0 && pendingOriginals.isEmpty
                    }
                }
                #endif
                announce(.queued, detail: waiting == "edits_ready" ? "Waiting for Dot’s final picks" : "Waiting for Dot’s shortlist")
                return .submitted
            }
            if let batch = job.batch {
                #if DEBUG || MUFFLY_EVIDENCE_CANARY
                evidenceTrial?.stop(batch: batch)
                #endif
                handoffs[batch] = nil
            }
            let index = status.pick
            let picked = index.flatMap { job.shots.indices.contains($0) ? job.shots[$0] : nil }
            var wait = true
            switch status.stage {
            case .previews:
                if status.missing.isEmpty {
                    announce(.queued, detail: job.part != nil ? "Waiting for the batch shortlist." :
                             "All previews received. Waiting for a shortlist.")
                } else {
                    let files = try previews(job, missing: status.missing)
                    planPreview(files)
                    announce(.uploadingPreview, detail: "\(files.count) remaining")
                    if recoverJobFailures {
                        return .transfer(TransferWork(job: job, kind: .previews(files)))
                    }
                    state.previewsSent = state.previewTotal - files.count
                    try await uploadPreviews(files, uploaded: { [self] in
                        state.previewsSent += 1
                        publish()
                    }) {}
                    wait = false
                }
            case .selecting:
                announce(.selecting, detail: status.detail)
            case .ranked:
                guard let choices = status.choices else { throw PhotoServiceError.invalidResponse }
                if choices.isEmpty {
                    announce(.rejected)
                    try await history.record(job.ids)
                    return .finished
                }
                if try await history.requiresSelection(job.batch), status.directed != true || status.shortlist != true {
                    throw CameraSelection.Failure.unexpectedResult
                }
                let children = try await history.rank(job, choices: choices, shortlist: status.shortlist == true,
                                                      singleAutoPerBurst: recoverJobFailures, directed: status.directed == true)
                state.suggestionsAdded += choices.count - children.count
                return .children(children)
            case .needRaw:
                guard let index, let picked else { throw PhotoServiceError.invalidResponse }
                state.current = nil
                if let path = status.raw {
                    let file = picked.original
                    guard path == prefix + "raw/\(index).\(file.fileExtension)" else { throw PhotoServiceError.invalidResponse }
                    let limit = file.isRAW && job.selection != nil ? RawParts.maximum : RawParts.singleLimit
                    let trace = PhotoTrace(history, job, .original, bytes: file.byteCount)
                    guard file.byteCount <= Int64(limit) else {
                        await trace.log(.oversized)
                        throw PhotoServiceError.invalidRAW
                    }
                    guard let original = await history.staged(job, index) else {
                        await trace.log(.missing)
                        if file.isPhoneStill { throw InboxError.incomplete }
                        throw ImportFailure.needsCard(file.name)
                    }
                    // A large file can have any subset of parts outstanding.
                    // Avoid a speculative ETA until storage returns its manifest.
                    if file.byteCount > 0 && file.byteCount <= Int64(RawParts.singleLimit) {
                        pendingOriginals[job.id] = file.byteCount
                    } else { checkingOriginals.insert(job.id) }
                    announce(.uploadingRAW, file, detail: job.selection?.label)
                    if job.shortlisted {
                        // Ready child is persisted by open() before transferring.
                        return .transfer(TransferWork(job: job, kind: .raw(original, path)))
                    }
                    let jobID = job.id
                    try await trace.run { try await uploadOriginal(original, path: path, id: jobID) }
                    wait = false
                } else {
                    announce(.queued, picked.original, detail: "Original received. Waiting for processing.")
                }
                if submitting && job.shortlisted { return .submitted }
            case .developing:
                announce(.developing, picked?.original, detail: status.detail)
                if submitting && job.shortlisted { return .submitted }
            case .ready:
                let edition = status.edition ?? 0
                let name = edition == 0 ? "result" : "result-\(edition)"
                guard edition >= 0, let index, let picked, let result = status.result,
                      let format = PhotoResultFormat.allCases.first(where: { result == prefix + name + "." + $0.rawValue })
                else { throw PhotoServiceError.invalidResponse }
                // Armed imports can acknowledge only availability here,
                // including on a replay of an already offered result.
                if try await history.requiresSelection(job.batch) {
                    guard job.directed == true, status.directed == true, !job.saved, job.verified != true,
                          status.verdict?.decision == .review,
                          !job.delivered || (job.resultFormat == format && job.resultEdition == edition &&
                            job.selection?.verdict?.decision == .review) else { throw CameraSelection.Failure.unexpectedResult }
                }
                job.resultFormat = format
                if !job.delivered {
                    job.resultEdition = edition
                    if job.shortlisted {
                        guard let verdict = status.verdict, (1...10).contains(verdict.score), verdict.decision != .reject
                        else { throw PhotoServiceError.invalidResponse }
                        if verdict.decision == .save, let cutoff = job.selection?.autoSaveTenths,
                           cutoff == 0 || verdict.rankScore < cutoff {
                            throw PhotoServiceError.invalidResponse
                        }
                    } else if status.verdict != nil { throw PhotoServiceError.invalidResponse }
                    if picked.original.isPhoneStill {
                        guard job.directed == true, let unchanged = status.original_copy else {
                            throw PhotoServiceError.invalidResponse
                        }
                        job.originalCopy = unchanged
                    }
                    if recoverJobFailures && job.originalCopy != true {
                        let cached = history.deliveryURL(job.id, format: format, edition: edition)
                        if !FileManager.default.fileExists(atPath: cached.path) {
                            announce(.downloading, picked.original)
                            return .transfer(TransferWork(job: job, kind: .edit(cached, result)))
                        }
                    }
                    var verdict = status.verdict
                    if job.singleAutoPerBurst == true, let judged = verdict {
                        // Only hold confident autosave candidates. Optional
                        // review-only edits are available immediately and never
                        // compete with the automatic winner.
                        if job.candidate != judged {
                            let file = history.deliveryURL(job.id, format: format, edition: edition)
                            do { try await PhotoTrace(history, job, .cache).run { try await processor.validateResult(file) } }
                            catch PhotoProcessor.ProcessingError.invalidResult {
                                try? FileManager.default.removeItem(at: file)
                                throw PhotoProcessor.ProcessingError.invalidResult
                            }
                            job.candidate = judged
                            try await history.store(job)
                        }
                        if judged.decision == .save {
                            guard let elected = try await history.burstDecision(for: job) else {
                                announce(.queued, picked.original, detail: "Comparing finished burst edits")
                                return .submitted
                            }
                            if elected.winner != job.id {
                                verdict = EditVerdict(decision: .review, score: judged.score, scoreTenths: judged.scoreTenths)
                            }
                        }
                    }
                    job = try await receive(result, index: index, job: job, verdict: verdict)
                } else if destination != nil, (try? await history.missingWinnerPreview(for: job)) == true,
                          let thumbnail = try? await processor.preview(history.deliveryURL(job.id, format: format, edition: edition)) {
                    // A crash after the Photos receipt but before the thumbnail
                    // write can recover the comparison without another save.
                    try? await history.cacheSavedWinner(job, preview: thumbnail)
                }
                try await history.record(job.ids)
                try Task.checkCancellation()
                announce(.confirming, picked.original)
                if job.directed == true && !job.saved {
                    let receipt = try await PhotoTrace(history, job, .receipt).run {
                        let response = try await service.action(job: job.id, action: .available)
                        guard [.ready, .saved, .cancelled].contains(response.stage) else { throw PhotoServiceError.invalidResponse }
                        return response
                    }
                    if let choice = receipt.choice, receipt.stage == .ready {
                        try await history.receiveRemoteChoice(job.id, choice: choice)
                    }
                    if try await history.reviewRequest(job.id)?.state == .queued { requestedReview?() }
                } else {
                    let verified = job.directed == true && job.verified == true
                    try await PhotoTrace(history, job, .receipt).run {
                        let receipt = try await service.action(job: job.id, action: verified ? .verified : .saved)
                        guard receipt.stage == .saved else { throw PhotoServiceError.invalidResponse }
                    }
                }
                return .finished
            case .rejected, .saved:
                if status.stage == .saved, !job.delivered {
                    await PhotoTrace(history, job, .checkpoint).log(.missing)
                    // A remote terminal flag alone does not prove a local Photos write.
                    throw ImportFailure.photoSave("Missing local save receipt. Check Photos and keep the originals.")
                }
                if status.stage == .rejected {
                    try await history.markUnedited(job)
                    announce(.rejected)
                }
                try await history.record(job.ids)
                return .finished
            case .failed:
                await PhotoTrace(history, job, .worker).log(.failed)
                announce(.failed, picked?.original ?? job.shots.first?.original)
                throw ImportFailure.worker(status.detail ?? "Photo processing failed. Retry or cancel this burst.")
            case .cancelled:
                guard discardRequested || job.delivered || job.shots.first?.original.isRAW != true else {
                    throw ImportFailure.worker("The server canceled this work. The original is still on this iPhone. Check the card before skipping.")
                }
                state.skipped += job.shots.count
                return .cancelled
            }
            if wait {
                // Yield a polling slot to freshly staged bursts, without
                // cancelling the server job or starting a second consumer.
                if addedWork || state.pending > 1 { return .submitted }
                try await Task.sleep(for: pollInterval)
                if addedWork { return .submitted }
            }
            status = try await PhotoTrace(history, job, .status).run { try await service.status(job: job.id) }
        }
    }

    private func receive(_ result: String, index: Int, job: PhotoJob, verdict: EditVerdict?) async throws -> PhotoJob {
        let shot = job.shots[index]
        var delivered = job
        delivered.selection?.verdict = verdict
        state.selected = delivered.selection
        let scratch = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let format = job.resultFormat ?? .jpeg
        let downloaded = scratch.appendingPathComponent("Muffly." + format.rawValue)
        let file = shot.original
        let durable = recoverJobFailures ? history.deliveryURL(job.id, format: format, edition: job.resultEdition ?? 0) : nil
        let output: URL
        if job.originalCopy == true {
            guard file.isPhoneStill, let supplied = await history.staged(job, 0) else {
                await PhotoTrace(history, job, .cache).log(.missing)
                throw InboxError.incomplete
            }
            output = supplied
            try await PhotoTrace(history, job, .cache).run { try await processor.validateSupplied(output, original: file) }
        } else {
            output = durable ?? downloaded
        }
        if job.originalCopy != true && FileManager.default.fileExists(atPath: output.path) {
            do { try await PhotoTrace(history, job, .cache).run { try await processor.validateResult(output) } }
            catch PhotoProcessor.ProcessingError.invalidResult {
                try FileManager.default.removeItem(at: output)
                if durable != nil { throw PhotoProcessor.ProcessingError.invalidResult }
            }
        }
        if job.originalCopy != true && !FileManager.default.fileExists(atPath: output.path) {
            announce(.downloading, file)
            try await download(job, result, output)
            try await PhotoTrace(history, job, .cache).run { try await processor.validateResult(output) }
        }
        if job.originalCopy != true { try await history.markReceived(job.id) }
        if verdict?.decision == .review {
            let preview = try await processor.preview(output)
            try Task.checkCancellation()
            try await PhotoTrace(history, job, .cache).run {
                try await history.offer(delivered, image: output, preview: preview)
            }
            state.suggestionsAdded += 1
            await refreshReview?()
            announce(.recording, file)
            return delivered
        }
        let thumbnail = state.previews.count < 12 || job.singleAutoPerBurst == true ?
            try? await processor.preview(output) : nil
        try Task.checkCancellation()
        if let destination {
            announce(.authorizingPhotos)
            try await PhotoTrace(history, job, .access).run { try await destination.prepare() }
            announce(.saving, file)
            // An add-only library cannot tell us whether a write completed
            // across process death. Only an explicit check can retry it.
            var writing = job
            writing.issue = .interruptedSave
            try await history.store(writing)
            do {
                try Task.checkCancellation()
                try await destination.save(output, shot: shot)
            } catch {
                try await history.store(job) // Known failure. A normal retry is safe.
                await PhotoTrace(history, job, .save).log(.failure(error))
                try Task.checkCancellation()
                if recoverJobFailures { throw ImportFailure.photoSave(error.localizedDescription) }
                throw error
            }
        } else if !(service is SimulatedPhotoService) {
            throw ImportFailure.photoSave("Missing Photos destination. The original is still on this iPhone.")
        }
        // Checkpoint immediately, even if Stop was tapped while PhotoKit was writing.
        delivered.saved = true
        delivered.savedAt = Date()
        state.picked += 1
        if let thumbnail, state.previews.count < 12 {
            state.previews.append(PickPreview(data: thumbnail, filename: file.name, selection: delivered.selection))
        }
        announce(.recording, file)
        do {
            if destination != nil && file.isRAW { try await history.checkpointExport(delivered, index: index) }
            else { try await history.store(delivered) }
        }
        catch {
            await PhotoTrace(history, job, .checkpoint).log(.failure(error))
            throw error
        }
        await PhotoTrace(history, job, .checkpoint).log(.ok)
        // Never claim a comparison was saved for a simulated result or an
        // unsuccessful PhotoKit write. The save receipt above is independent
        // of best-effort comparison-cache storage.
        if destination != nil, let thumbnail { try? await history.cacheSavedWinner(delivered, preview: thumbnail) }
        return delivered
    }

    private func previewURL(_ job: PhotoJob, _ index: Int) -> URL {
        let file = job.shots[index].original
        if file.isPhoneStill, let batch = job.batch {
            return history.phoneDirectory(batch).appendingPathComponent(file.name + ".preview")
        }
        return history.directory.appendingPathComponent(job.id.uuidString.lowercased()).appendingPathComponent("\(index).jpg")
    }

    private struct Preview: Sendable {
        let job: UUID
        let shot: Shot
        let original: URL
        let output: URL
        let companion: CameraFile?

        // Measure only time on the encoder, excluding the wait behind another
        // preview. A missing embedded image asks the serial reader for assistance.
        func encode(_ file: URL, on processor: isolated PhotoProcessor, lastChance: Bool = false) -> PreviewResult {
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let data: Data
                if let jpeg = try? processor.preview(file, requireDetail: !lastChance && companion != nil) {
                    data = jpeg
                } else if lastChance {
                    data = try processor.preview(original)
                } else {
                    return .fallback(self, ProcessInfo.processInfo.systemUptime - start)
                }
                try Task.checkCancellation()
                try data.write(to: output, options: .atomic)
                return .saved(ProcessInfo.processInfo.systemUptime - start)
            } catch { return .failed(self, error) }
        }
    }

    private enum PreviewResult: Sendable {
        case saved(TimeInterval)
        case fallback(Preview, TimeInterval)
        case failed(Preview, Error)
    }

    /// ImageCaptureCore has one outstanding request. While it or Files reads
    /// the next original, encode one local preview, even across burst boundaries.
    private func stage(_ jobs: [PhotoJob], releaseDuringCopy: Bool = false) async throws {
        try await withThrowingTaskGroup(of: PreviewResult.self) { group in
            for job in jobs where !job.delivered {
                if recoverJobFailures && source == nil && !job.started {
                    var incomplete = false
                    for i in job.shots.indices where await history.staged(job, i) == nil { incomplete = true }
                    if incomplete {
                        await PhotoTrace(history, job, .copy).log(.missing)
                        if job.shots.first?.original.isPhoneStill == true {
                            stageIssues[job.id] = PhotoJobIssue(kind: .processing, message: InboxError.incomplete.localizedDescription)
                        } else { missingCards.insert(job.id) }
                        continue
                    }
                }
                let directory = history.directory.appendingPathComponent(job.id.uuidString.lowercased())
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for i in job.shots.indices {
                    try Task.checkCancellation()
                    state.jobID = job.id
                    state.selected = job.selection
                    let shot = job.shots[i]
                    let sourceShot = resumedSources[shot.original.historyID] ?? shot
                    let original: URL
                    if let saved = await history.staged(job, i) {
                        original = saved
                    } else if source == nil && job.started {
                        // Pre-upgrade jobs may already be on the server.
                        continue
                    } else {
                        announce(.transferring, shot.original)
                        let scratch = try temporaryDirectory()
                        defer { try? FileManager.default.removeItem(at: scratch) }
                        original = try await PhotoTrace(history, job, .copy, bytes: shot.original.byteCount).run {
                            let copy = try await read(sourceShot.original, to: scratch)
                            try Task.checkCancellation()
                            let start = ProcessInfo.processInfo.systemUptime
                            let staged = try await history.stage(copy, from: scratch, job: job, index: i)
                            state.timing.staging += ProcessInfo.processInfo.systemUptime - start
                            return staged
                        }
                    }
                    state.copied += 1
                    // Any fallback also needs the camera. Join only after the read.
                    try await finishPreviews(&group)
                    let output = previewURL(job, i)
                    guard job.selection == nil, stageIssues[job.id] == nil,
                          !FileManager.default.fileExists(atPath: output.path) else { continue }
                    let companion = sourceShot.companion.flatMap { available.contains($0.id) ? $0 : nil }
                    let work = Preview(job: job.id, shot: sourceShot, original: original, output: output, companion: companion)
                    group.addTask { [self] in await encodeAndRelease(work, input: original, lastChance: shot.original.isPhoneStill) }
                }
                if releaseDuringCopy {
                    completeCopyReads[job.id] = job
                    try await releaseReadyCopy(job.id)
                }
            }
            while !group.isEmpty { try await finishPreviews(&group) }
            if releaseDuringCopy {
                for id in Array(completeCopyReads.keys) { try await releaseReadyCopy(id) }
            }
        }
    }

    // The last preview encoder publishes its completed burst directly even
    // while the next camera read is suspended. Only a fully read manifest
    // can be released. Claim it before awaiting SQLite so simultaneous
    // encoder/reader completions cannot overwrite a consuming network job.
    private func releaseReadyCopy(_ id: UUID) async throws {
        guard var job = completeCopyReads[id], !missingCards.contains(id) else { return }
        let complete = job.selection != nil || stageIssues[id] != nil ||
            job.shots.indices.allSatisfy { FileManager.default.fileExists(atPath: previewURL(job, $0).path) }
        guard complete else { return }
        try Task.checkCancellation()
        completeCopyReads.removeValue(forKey: id)
        job.copying = nil
        if let issue = stageIssues[id] { job.issue = issue }
        try await history.enqueue([job], copied: true)
        releasedCopies.insert(id)
        copiedWork?()
    }

    private func encodeAndRelease(_ work: Preview, input: URL, lastChance: Bool = false) async -> PreviewResult {
        let result = await work.encode(input, on: processor, lastChance: lastChance)
        if case .saved = result {
            do { try await releaseReadyCopy(work.job) }
            catch { return .failed(work, error) }
        }
        return result
    }

    private func read(_ file: CameraFile, to scratch: URL) async throws -> URL {
        let camera = try camera(for: file)
        let start = ProcessInfo.processInfo.systemUptime
        let url = try await camera.download(file, to: scratch)
        accountRead(url, since: start, preview: !file.isRAW)
        return url
    }

    private func accountRead(_ url: URL?, since start: TimeInterval, preview: Bool) {
        state.timing.read += ProcessInfo.processInfo.systemUptime - start
        if let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            state.timing.bytes += Int64(size)
            if preview { state.timing.previewBytes += Int64(size) }
        }
    }

    /// Only touch the camera again for a missing or undersized embedded image.
    private func finishPreviews(_ group: inout ThrowingTaskGroup<PreviewResult, Error>) async throws {
        // One embedded preview and at most one prior companion can be queued.
        // Only the embedded one can request a fallback.
        var missing: Preview?
        while let result = try await group.next() {
            try Task.checkCancellation()
            switch result {
            case .saved(let duration): state.timing.preview += duration
            case .fallback(let work, let duration):
                state.timing.preview += duration
                missing = work
            case .failed(let work, let error):
                // The failed write can belong to the previous burst.
                state.jobID = work.job
                state.selected = nil
                announce(.reading, work.shot.original)
                if recoverJobFailures, error is PhotoProcessor.ProcessingError, let issue = jobIssue(error) {
                    stageIssues[work.job] = issue
                    try await releaseReadyCopy(work.job)
                } else { throw error }
            }
        }
        guard let work = missing else { return }
        try Task.checkCancellation()
        state.jobID = work.job
        state.selected = nil
        let file = work.companion ?? work.shot.original
        announce(.reading, file)
        if recoverJobFailures && source == nil {
            missingCards.insert(work.job)
            return
        }
        let camera = try camera(for: file)
        let scratch = try temporaryDirectory()
        var handedOff = false
        defer { if !handedOff { try? FileManager.default.removeItem(at: scratch) } }
        let start = ProcessInfo.processInfo.systemUptime
        let thumbnail = try await camera.preview(file, to: scratch)
        accountRead(thumbnail, since: start, preview: true)
        if let thumbnail {
            let decoding = ProcessInfo.processInfo.systemUptime
            defer { state.timing.preview += ProcessInfo.processInfo.systemUptime - decoding }
            if let data = try? await processor.preview(thumbnail) {
                try data.write(to: work.output, options: .atomic)
                try await releaseReadyCopy(work.job)
                return
            }
        }
        try Task.checkCancellation()
        let input = file.isRAW ? work.original : try await read(file, to: scratch)
        handedOff = true
        group.addTask { [self] in
            defer { try? FileManager.default.removeItem(at: scratch) }
            return await encodeAndRelease(work, input: input, lastChance: true)
        }
    }

    private func camera(for file: CameraFile) throws -> CameraSource {
        guard let source, available.contains(file.id) else { throw ImportFailure.needsCard(file.name) }
        return source
    }

    private func announce(_ stage: ImportProgress.Stage, _ file: CameraFile? = nil, detail: String? = nil) {
        state.stage = stage
        state.filename = file?.name
        state.fileBytes = [.transferring, .uploadingRAW].contains(stage) ? file?.byteCount ?? 0 : 0
        state.detail = detail
        publish()
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
