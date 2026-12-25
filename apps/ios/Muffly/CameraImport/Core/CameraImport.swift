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
    var total = 0
    var reviewed = 0
    var picked = 0
    var pending = 0
    var skipped = 0
    var current: Data?
    var selected: RankedFrame?
    var suggestionsAdded = 0
    var previews: [PickPreview] = []
}

struct PickPreview {
    let data: Data
    let selection: RankedFrame?
}

enum ImportFailure: LocalizedError {
    case needsCard(String), worker(String)

    var errorDescription: String? {
        switch self {
        case .needsCard(let file): "Reconnect the original card to read \(file)."
        case .worker(let detail): detail
        }
    }
}

@MainActor
final class CameraImport {
    enum Recovery { case retry, cancel }

    private let processor = PhotoProcessor()
    private let service: PhotoService
    private let destination: (any PhotoDestination)?
    private let history: ImportHistory
    private let pollInterval: Duration
    private let retryDelay: Duration?
    private var state = ImportProgress()
    private var update: (ImportProgress) -> Void = { _ in }
    private var source: CameraSource?
    private var available = Set<String>()

    init(service: PhotoService, destination: (any PhotoDestination)?, history: ImportHistory,
         pollInterval: Duration = .seconds(3), retryDelay: Duration? = .seconds(8)) {
        self.service = service
        self.destination = destination
        self.history = history
        self.pollInterval = pollInterval
        self.retryDelay = retryDelay
    }

    /// Passing no source drains work that can finish without the camera, including pending receipts.
    func run(source: CameraSource?, recovery: Recovery? = nil,
             update: @escaping (ImportProgress) -> Void) async throws -> ImportProgress {
        guard service.userID == history.owner else { throw PhotoServiceError.invalidResponse }
        self.update = update
        self.source = source
        state = ImportProgress()
        defer {
            source?.disconnect()
            self.source = nil
            self.update = { _ in }
            available.removeAll()
        }

        var jobs = try await history.pending()
        if let source {
            let known = try await history.processed()
            try Task.checkCancellation()
            let catalog = try await source.connect(skippingMetadataFor: known)
            try Task.checkCancellation()
            state.sourceName = catalog.name
            state.rawFiles = catalog.files.count(where: \.isRAW)
            announce(.preparing)
            let files = await Self.prepare(catalog.files, known: known, resuming: !jobs.isEmpty)
            available = files.ids
            state.knownShots = files.known
            try Task.checkCancellation()
            try await history.enqueue(files.jobs)
            jobs += files.jobs
        } else if jobs.isEmpty {
            return state
        } else {
            state.sourceName = "Saved queue"
        }

        state.total = jobs.reduce(0) { $0 + $1.shots.count }
        state.pending = jobs.count
        var choice = recovery
        // Reverse once so newly ranked keepers can run before the next burst.
        jobs.reverse()
        while var job = jobs.popLast() {
            try Task.checkCancellation()
            if job.saved { state.picked += 1 }
            state.current = nil
            state.selected = job.selection
            let directory = history.directory.appendingPathComponent(job.id.uuidString.lowercased())
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // The child already has an approved preview. It only needs the original.
            if job.selection == nil, !job.started, source != nil, choice != .cancel {
                for index in job.shots.indices {
                    _ = try await preview(job.shots[index], index: index, in: directory)
                }
            }
            var children: [PhotoJob]?
            while true {
                try Task.checkCancellation()
                do {
                    children = try await process(&job, in: directory, recovery: &choice)
                    break
                } catch {
                    try Task.checkCancellation()
                    let transient = (error as? PhotoServiceError)?.retryable == true ||
                        (error as? URLError).map {
                            [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                             .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed].contains($0.code)
                        } == true
                    guard transient, let retryDelay else { throw error }
                    announce(.offline, detail: error.localizedDescription + " Queued on this iPhone. Retrying automatically.")
                    try await Task.sleep(for: retryDelay)
                    // Re-enter through status, even when an upload appeared to fail.
                }
            }
            if let children {
                // rank() committed these jobs and retired the parent together.
                jobs.append(contentsOf: children.reversed())
            } else {
                try await history.remove(job)
            }
            try? FileManager.default.removeItem(at: directory)
            state.reviewed += job.shots.count - (children?.count ?? 0)
            state.pending = jobs.count
            choice = nil
        }
        try Task.checkCancellation()
        state.current = nil
        state.selected = nil
        announce(.finished)
        return state
    }

    private nonisolated static func prepare(_ files: [CameraFile], known: Set<String>, resuming: Bool) async
        -> (jobs: [PhotoJob], known: Int, ids: Set<String>) {
        let selection = Shot.selection(files, excluding: known)
        // A reconnect services the existing manifest. Never resurrect a cancelled burst
        // or fold in unrelated frames from a different card during recovery.
        let shots = resuming ? [] : selection.shots
        return (Shot.bursts(shots).map { PhotoJob(shots: $0) }, selection.known, Set(files.map(\.id)))
    }

    private func process(_ job: inout PhotoJob, in directory: URL, recovery: inout Recovery?) async throws -> [PhotoJob]? {
        announce(.checking, job.selection == nil ? nil : job.shots.first?.original, detail: job.selection?.label)
        var status: PhotoStatus
        if job.started {
            status = try await service.status(job: job.id)
        } else {
            if let selected = job.selection {
                // The parent uses the original burst index. Every child uses index zero.
                status = try await service.keep(job: selected.parent, pick: selected.choice.pick)
            } else {
                status = try await service.begin(job: job.id, formats: job.formats)
            }
            job.started = true
            try await history.store(job)
        }
        if recovery == .cancel, !job.saved {
            // Ranking may have finished while the phone was offline. That parent is already terminal.
            if status.stage == .ranked {
                state.skipped += job.shots.count
                return nil
            }
            status = try await service.action(job: job.id, action: .cancelled)
        } else if recovery == .retry, status.stage == .failed {
            status = try await service.action(job: job.id, action: .retry)
        }
        recovery = nil

        let prefix = job.prefix(owner: service.userID)
        while true {
            try Task.checkCancellation()
            if job.selection != nil && [.ranked, .previews, .selecting].contains(status.stage) {
                throw PhotoServiceError.invalidResponse
            }
            let index = status.pick
            let picked = index.flatMap { job.shots.indices.contains($0) ? job.shots[$0] : nil }
            var wait = true
            switch status.stage {
            case .previews:
                guard Set(status.missing).count == status.missing.count,
                      status.missing.allSatisfy(job.shots.indices.contains) else { throw PhotoServiceError.invalidResponse }
                if status.missing.isEmpty { announce(.queued, detail: "All previews received. Waiting for selection.") }
                for (offset, i) in status.missing.enumerated() {
                    let shot = job.shots[i]
                    let data = try await preview(shot, index: i, in: directory)
                    state.current = data
                    let number = job.shots.count - status.missing.count + offset + 1
                    announce(.uploadingPreview, shot.original, detail: "Preview \(number) of \(job.shots.count)")
                    try Task.checkCancellation()
                    try await service.uploadPreview(data, job: job.id, index: i)
                    wait = false
                }
            case .selecting:
                announce(.selecting, detail: status.detail)
            case .ranked:
                guard let choices = status.choices else { throw PhotoServiceError.invalidResponse }
                if choices.isEmpty {
                    announce(.rejected)
                    try await history.record(job.ids)
                    return nil
                }
                let children = try await history.rank(job, choices: choices)
                state.suggestionsAdded += choices.count - children.count
                return children
            case .needRaw:
                guard let index, let picked else { throw PhotoServiceError.invalidResponse }
                state.current = nil
                if let path = status.raw {
                    let file = picked.original
                    guard path == prefix + "raw/\(index).\(file.fileExtension)" else { throw PhotoServiceError.invalidResponse }
                    guard file.byteCount <= 52_428_800 else { throw PhotoServiceError.invalidRAW }
                    let camera = try camera(for: file)
                    let scratch = try temporaryDirectory()
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    announce(.transferring, file)
                    let original = try await camera.download(file, to: scratch)
                    try Task.checkCancellation()
                    let size = try original.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard file.byteCount <= 0 || size == Int(file.byteCount) else { throw USBError.incomplete(file.name) }
                    announce(.uploadingRAW, file, detail: job.selection?.label)
                    try await service.uploadRAW(original, path: path)
                    wait = false
                } else {
                    announce(.queued, picked.original, detail: "RAW received. Waiting for darktable.")
                }
            case .developing:
                announce(.developing, picked?.original, detail: status.detail)
            case .ready:
                guard let picked, let result = status.result, result == prefix + "result.jpg" else {
                    throw PhotoServiceError.invalidResponse
                }
                if !job.saved {
                    try await save(result, for: picked)
                    // Checkpoint Photos immediately, even if Stop was tapped while PhotoKit was writing.
                    job.saved = true
                    try await history.store(job)
                }
                try await history.record(job.ids)
                try Task.checkCancellation()
                announce(.confirming, picked.original)
                let receipt = try await service.action(job: job.id, action: .saved)
                guard receipt.stage == .saved else { throw PhotoServiceError.invalidResponse }
                return nil
            case .rejected, .saved:
                if status.stage == .rejected { announce(.rejected) }
                try await history.record(job.ids)
                return nil
            case .failed:
                announce(.failed, picked?.original ?? job.shots.first?.original)
                throw ImportFailure.worker(status.detail ?? "Photo processing failed. Retry or cancel this burst.")
            case .cancelled:
                state.skipped += job.shots.count
                return nil
            }
            if wait { try await Task.sleep(for: pollInterval) }
            status = try await service.status(job: job.id)
        }
    }

    private func save(_ result: String, for shot: Shot) async throws {
        let scratch = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent("Muffly.jpg")
        let file = shot.original
        if let destination {
            announce(.authorizingPhotos)
            try await destination.prepare()
        }
        announce(.downloading, file)
        try await service.download(path: result, to: output)
        try await processor.validateJPEG(output)
        let thumbnail = state.previews.count < 12 ? try? await processor.preview(output) : nil
        try Task.checkCancellation()
        if let destination {
            announce(.saving, file)
            try await destination.save(output, capturedAt: shot.date)
        }
        state.picked += 1
        if let thumbnail { state.previews.append(PickPreview(data: thumbnail, selection: state.selected)) }
        announce(.recording, file)
    }

    private func preview(_ shot: Shot, index: Int, in directory: URL) async throws -> Data {
        try Task.checkCancellation()
        let cache = directory.appendingPathComponent("\(index).jpg")
        if let existing = try? Data(contentsOf: cache) { return existing }
        let file = shot.companion.flatMap { available.contains($0.id) ? $0 : nil } ?? shot.original
        let camera = try camera(for: file)
        let scratch = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        announce(.reading, file)
        let data: Data
        if let url = try await camera.preview(file, to: scratch), let small = try? await processor.preview(url) {
            data = small
        } else {
            announce(.transferring, file)
            let copy = try await camera.download(file, to: scratch)
            do {
                data = try await processor.preview(copy)
            } catch where !file.isRAW {
                try Task.checkCancellation()
                let raw = shot.original
                let source = try self.camera(for: raw)
                announce(.transferring, raw, detail: "Reading embedded preview")
                let original = try await source.download(raw, to: scratch)
                data = try await processor.preview(original)
            }
        }
        try data.write(to: cache, options: .atomic)
        return data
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
        update(state)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
