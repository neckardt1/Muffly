import Foundation

// Only typed fields cross the diagnostics boundary. Never serialize an Error, URL or manifest.
struct PhotoDiagnostic: Codable, Sendable, Equatable {
    enum Stage: String, Codable, Sendable {
        case source, copy, queue, manifest, preview, original, partPlan, partUpload, status, retry, worker, download, cache, access, save, checkpoint, receipt
    }
    enum Code: String, Codable, Sendable {
        case started, ok, waitingWifi, backoff, queued, paused, resumed, tap, blocked, localRetry, workerRetry
        case missing, oversized, invalid, storage, offline, timeout, cancelled, permission, foreground
        case http, failed, interrupted, processing, verified, noEligible, processed
        static func failure(_ error: Error) -> Self {
            switch error {
            case PhotoServiceError.http: .http
            case PhotoServiceError.invalidPreview, PhotoServiceError.invalidRAW,
                 PhotoServiceError.invalidResponse, is PhotoProcessor.ProcessingError: .invalid
            case ImportFailure.needsCard, is InboxError, USBError.incomplete: .missing
            case ImportFailure.storage: .storage
            case is PhotoLibrary.AccessDenied: .permission
            case is PhotoLibrary.NeedsForeground: .foreground
            case is CancellationError: .cancelled
            case let e as URLError: e.code == .timedOut ? .timeout : e.code == .cancelled ? .cancelled : .offline
            default: .failed
            }
        }
    }

    let id: UUID
    let job: UUID
    let batch: UUID?
    let local: Bool
    let stage: Stage
    let code: Code
    let occurred: Date
    let attempt: Int
    let bytes: Int64?
    let http: Int?
    enum Outcome: String, Codable, Sendable { case accepted, rejected, expired }
    typealias Sender = @MainActor @Sendable ([Self]) async throws -> [Outcome]

    static func scoped(to owner: UUID, active: @escaping @MainActor @Sendable () -> UUID?,
                       send: @escaping Sender) -> Sender {
        { page in
            guard active() == owner else { throw CancellationError() }
            let outcomes = try await send(page)
            // An old session may complete after account replacement. Replay its
            // immutable IDs only when that same owner returns.
            guard active() == owner else { throw CancellationError() }
            return outcomes
        }
    }
}

// Task-local attribution keeps concurrent transfers and retries separate.
@MainActor
final class PhotoTrace {
    @TaskLocal static var current: PhotoTrace?
    let history: ImportHistory
    let job: UUID
    let batch: UUID?
    let local: Bool
    let stage: PhotoDiagnostic.Stage
    var http: Int?
    var bytes: Int64?
    var attempt: Int?

    init(_ db: ImportHistory, _ job: UUID, _ batch: UUID?, _ stage: PhotoDiagnostic.Stage,
         local: Bool = false, bytes: Int64? = nil) {
        history = db
        self.job = job
        self.batch = batch
        self.local = local
        self.stage = stage
        self.bytes = bytes
    }

    convenience init(_ db: ImportHistory, _ job: PhotoJob, _ stage: PhotoDiagnostic.Stage, bytes: Int64? = nil) {
        self.init(db, job.id, job.batch, stage, local: !job.started && job.selection == nil, bytes: bytes)
    }

    static func size(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }

    func log(_ code: PhotoDiagnostic.Code, occurred: Date = Date()) async {
        attempt = await history.diagnose(job, batch, stage, code, local: local, bytes: bytes,
                                         http: http, attempt: attempt, occurred: occurred)
    }

    // Keep the original's total size separate from each resumable request.
    // Paths and manifest bodies are never retained.
    func partRequest(_ path: String, upload: URL?) -> PhotoTrace? {
        guard stage == .original else { return nil }
        if path == "rest/v1/rpc/photo_raw_parts" { return PhotoTrace(history, job, batch, .partPlan) }
        if let upload, path.contains(".part") {
            return PhotoTrace(history, job, batch, .partUpload, bytes: Self.size(upload))
        }
        return nil
    }

    func run<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        if stage != .status && stage != .access { await log(.started) }
        do {
            let result = try await Self.$current.withValue(self) { try await operation() }
            if stage != .status || attempt != nil { await log(.ok) }
            return result
        } catch {
            if case PhotoServiceError.http(let status) = error, (http ?? 0) < 400 { http = status }
            await log(.failure(error))
            throw error
        }
    }
}
