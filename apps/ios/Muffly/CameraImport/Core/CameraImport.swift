import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ImportProgress {
    enum Stage: Equatable {
        case connecting, preparing, authorizingPhotos, reading, transferring
        case scoring, developing, saving, recording, finished
    }

    var stage = Stage.connecting
    var sourceName = ""
    var filename: String?
    var fileBytes: Int64 = 0
    var supportedFiles = 0
    var knownShots = 0
    var total = 0
    var reviewed = 0
    var picked = 0
    var failed = 0
    var issues: [String] = []
    var firstError: String? { issues.first }
    var rawCount = 0
    var usedFallback = false
    var current: Data?
    var previews: [Data] = []

    mutating func report(_ error: Error, file: CameraFile, operation: String) {
        failed += 1
        guard issues.count < 10 else { return }
        let reason = error.localizedDescription
        let detail = reason.contains(file.name) ? reason : "\(file.name) · \(reason)"
        issues.append("\(operation) · \(detail)")
    }
}

/// One run owns one camera session. Never keep a whole card's originals in memory or on disk.
@MainActor
final class CameraImport {
    private let processor: any ImageProcessing
    private let destination: (any PhotoDestination)?
    private let history: ImportHistory

    init(processor: any ImageProcessing, destination: (any PhotoDestination)?, history: ImportHistory) {
        self.processor = processor
        self.destination = destination
        self.history = history
    }

    func run(source: CameraSource, update: (ImportProgress) -> Void) async throws -> ImportProgress {
        defer { source.disconnect() }
        var state = ImportProgress()

        func announce(_ stage: ImportProgress.Stage, _ file: CameraFile? = nil) {
            state.stage = stage
            state.filename = file?.name
            state.fileBytes = stage == .transferring ? file?.byteCount ?? 0 : 0
            update(state)
        }

        let known = try await history.processed()
        try Task.checkCancellation()
        let catalog = try await source.connect(skippingMetadataFor: known)
        try Task.checkCancellation()
        state.sourceName = catalog.name
        state.supportedFiles = catalog.files.count(where: \.isSupported)
        announce(.preparing)

        let selection = await Self.prepare(catalog.files, known: known)
        try Task.checkCancellation()
        state.knownShots = selection.known
        state.total = selection.total
        if state.total > 0, let destination {
            announce(.authorizingPhotos)
            try await destination.prepare()
        }

        for burst in selection.bursts {
            try Task.checkCancellation()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            var winner: Candidate?
            var winnerDirectory: URL?
            var reviewedIDs = [String]()
            for shot in burst {
                try Task.checkCancellation()
                state.current = nil
                // A camera without usable previews can send tens of megabytes per frame.
                // Keep only the leading original while ranking the rest of the burst.
                let scratch = try makeDirectory(in: directory)
                defer {
                    if winnerDirectory != scratch { try? FileManager.default.removeItem(at: scratch) }
                }
                let candidate: Candidate
                do {
                    candidate = try await score(shot, from: source, in: scratch) { announce($0, $1) }
                } catch let error as AnalysisFailure {
                    state.report(error.underlying, file: shot.original, operation: "Scoring")
                    state.reviewed += 1
                    update(state)
                    continue
                }

                state.reviewed += 1
                state.current = candidate.analysis.thumbnail
                state.usedFallback = state.usedFallback || candidate.analysis.usedFallback
                update(state)
                reviewedIDs += shot.ids
                if candidate.isPreferred(over: winner) {
                    if let winnerDirectory { try? FileManager.default.removeItem(at: winnerDirectory) }
                    winnerDirectory = candidate.original == nil ? nil : scratch
                    winner = candidate
                }
            }

            guard let winner else {
                // No usable shots. Remember deliberate rejects but retry unreadable files.
                if !reviewedIDs.isEmpty {
                    announce(.recording)
                    try await history.record(reviewedIDs)
                }
                continue
            }
            try Task.checkCancellation()
            state.current = winner.analysis.thumbnail
            let file = winner.shot.original
            let original: URL
            if let cached = winner.original {
                original = cached
            } else {
                announce(.transferring, file)
                original = try await source.download(file, to: makeDirectory(in: directory))
            }
            try Task.checkCancellation()
            let stem = (file.name as NSString).deletingPathExtension
            let output = directory.appendingPathComponent("Muffly-\((stem as NSString).lastPathComponent).jpg")
            do {
                announce(.developing, file)
                try await processor.develop(original, to: output)
            } catch {
                try Task.checkCancellation()
                state.report(error, file: file, operation: "Editing")
                update(state)
                // Leave the burst pending so that a retry cannot promote a weaker frame.
                continue
            }
            try Task.checkCancellation()
            if let destination {
                announce(.saving, file)
                try await destination.save(output, capturedAt: file.capturedAt ?? winner.shot.companion?.capturedAt)
            }
            // A successful Photos write counts even if the history checkpoint fails.
            state.picked += 1
            if file.isRAW { state.rawCount += 1 }
            announce(.recording, file)
            try await history.record(reviewedIDs)
            try Task.checkCancellation()
            if state.previews.count < 12 {
                let preview = await Self.editedPreview(output) ?? winner.analysis.thumbnail
                state.previews.append(preview)
            }
            update(state)
        }
        try Task.checkCancellation()
        state.current = nil
        announce(.finished)
        return state
    }

    // Keep large-card pairing and sorting off the main actor so the status stays live.
    private nonisolated static func prepare(_ files: [CameraFile], known: Set<String>) async
        -> (bursts: [[Shot]], total: Int, known: Int) {
        let selection = Shot.selection(files, excluding: known)
        return (Shot.bursts(selection.shots), selection.shots.count, selection.known)
    }

    private struct Candidate {
        let shot: Shot
        let analysis: PhotoAnalysis
        let original: URL?

        func isPreferred(over other: Candidate?) -> Bool {
            // Be conservative with isolated shots. Prefer a memorable frame over a utility image.
            guard analysis.score.isFinite, analysis.score >= -0.5 else { return false }
            guard let other else { return true }
            if analysis.isUtility != other.analysis.isUtility { return !analysis.isUtility }
            return analysis.score > other.analysis.score
        }
    }

    private struct AnalysisFailure: Error { let underlying: Error }

    private func score(_ shot: Shot, from source: CameraSource, in directory: URL,
                       announce: (ImportProgress.Stage, CameraFile) -> Void) async throws -> Candidate {
        let small = shot.companion ?? shot.original
        announce(.reading, small)
        if let preview = try await source.preview(small, to: makeDirectory(in: directory)) {
            try Task.checkCancellation()
            announce(.scoring, small)
            if let result = try? await processor.analyze(preview) {
                return Candidate(shot: shot, analysis: result, original: nil)
            }
        }
        try Task.checkCancellation()
        if let companion = shot.companion {
            announce(.transferring, companion)
            let jpeg = try await source.download(companion, to: makeDirectory(in: directory))
            try Task.checkCancellation()
            announce(.scoring, companion)
            if let result = try? await processor.analyze(jpeg) {
                return Candidate(shot: shot, analysis: result, original: nil)
            }
        }
        try Task.checkCancellation()
        announce(.transferring, shot.original)
        let original = try await source.download(shot.original, to: makeDirectory(in: directory))
        try Task.checkCancellation()
        announce(.scoring, shot.original)
        do {
            let result = try await processor.analyze(original)
            return Candidate(shot: shot, analysis: result, original: original)
        } catch {
            try Task.checkCancellation()
            throw AnalysisFailure(underlying: error)
        }
    }

    private func makeDirectory(in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private nonisolated static func editedPreview(_ url: URL) async -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
