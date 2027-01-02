import Foundation
import Observation
#if canImport(Network)
import Network
#endif

enum PhotoResultFormat: String, Codable, Sendable, CaseIterable {
    case jpeg = "jpg", heic

    var mimeType: String { self == .heic ? "image/heic" : "image/jpeg" }

    static func result(_ name: String) -> Self? {
        guard name.wholeMatch(of: #/result(?:-[1-9][0-9]*)?\.(?:jpg|heic)/#) != nil else { return nil }
        return Self(rawValue: (name as NSString).pathExtension)
    }
}

/// Payload acknowledged by this run's photo storage endpoint. Keep attempted
/// wire bytes separate. Concurrent requests share one wall-clock interval.
struct ConfirmedUploads: Sendable, Equatable {
    private struct Sample: Sendable, Equatable {
        let bytes: Int64
        let start: TimeInterval
        let end: TimeInterval
    }

    private(set) var bytes: Int64 = 0
    private(set) var rawBytes: Int64 = 0
    private var revision: UInt?
    private var samples: [Sample] = []

    mutating func received(_ count: Int64, start: TimeInterval, end: TimeInterval,
                           startedOn: UInt, finishedOn: UInt, raw: Bool = false) {
        guard count > 0 else { return }
        bytes += count
        if raw { rawBytes += count }
        if revision != finishedOn {
            samples.removeAll()
            revision = finishedOn
        }
        guard startedOn == finishedOn, start < end else { return }
        samples.removeAll { $0.end < end - 60 }
        if samples.count == 128 { samples.removeFirst() }
        samples.append(Sample(bytes: count, start: start, end: end))
    }

    func since(_ baseline: Self) -> Self {
        var current = self
        current.bytes -= baseline.bytes
        current.rawBytes -= baseline.rawBytes
        return current
    }

    func perSecond(route: UInt, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard route == revision else { return nil }
        let recent = samples.filter { $0.end >= now - 60 && $0.end <= now }
        guard let last = recent.last, let start = recent.map(\.start).min(), last.end - start >= 0.5 else { return nil }
        return Double(recent.reduce(0) { $0 + $1.bytes }) / (last.end - start)
    }
}

struct PhotoTransferUsage: Sendable, Equatable {
    var confirmed = ConfirmedUploads()
    var previewUploaded: Int64 = 0
    var rawUploaded: Int64 = 0
    var uploaded: Int64 { previewUploaded + rawUploaded }
    var downloaded: Int64 = 0
    var completedEdits = 0
    var completedEditBytes: Int64 = 0

    // ImportModel can drain twice with one service. Keep fresh rate evidence,
    // but scope every byte counter to the same interval as the pending work.
    func since(_ baseline: Self) -> Self {
        PhotoTransferUsage(confirmed: confirmed.since(baseline.confirmed),
                           previewUploaded: previewUploaded - baseline.previewUploaded,
                           rawUploaded: rawUploaded - baseline.rawUploaded,
                           downloaded: downloaded - baseline.downloaded,
                           completedEdits: completedEdits - baseline.completedEdits,
                           completedEditBytes: completedEditBytes - baseline.completedEditBytes)
    }
}

enum PhotoNetworkPolicy {
    static func waitsForWiFi(allowsCellular: Bool, wifiOrWired: Bool?) -> Bool {
        !allowsCellular && wifiOrWired == false
    }

    static func apply(_ request: inout URLRequest, allowsCellular: Bool) {
        // The request restriction survives a change of interface and applies
        // to tasks owned by the background URLSession, not just NWPathMonitor.
        request.allowsCellularAccess = allowsCellular
    }
}

@MainActor @Observable
final class PhotoConnectivity {
    static let shared = PhotoConnectivity()
    private(set) var wifiOrWired: Bool?
    private(set) var revision: UInt = 0
    #if canImport(Network)
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied &&
                (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in
                self?.wifiOrWired = available
                self?.revision &+= 1
            }
        }
        monitor.start(queue: DispatchQueue(label: "muffly.photo-connectivity"))
    }
    #else
    private init() {}
    #endif
}

enum PhotoEditState: String, Codable, Sendable {
    case waiting, queued, active, edited, blocked
}

struct PhotoBatchPart: Codable, Sendable, Equatable {
    let index: Int
    let count: Int
    var autoSaveTenths: Int?
    var focusNote: String?
}

struct PreviewUpload: Sendable {
    let job: UUID
    let index: Int
    let url: URL
}

// Only the handoff guard can prove that no request left this process.
struct RetryCancelledBeforeSend: Error {}

@MainActor
protocol PhotoService: AnyObject {
    var userID: UUID { get }
    var usage: PhotoTransferUsage { get }
    var onUsage: (@MainActor () -> Void)? { get set }
    func resumeTransfers() async throws
    func editQueue(_ jobs: Set<UUID>) async throws -> [UUID: PhotoEditState]
    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus
    func beginBatch(job: UUID, formats: [String], batch: UUID, part: PhotoBatchPart) async throws -> PhotoStatus
    func reviewFocus(_ batches: Set<UUID>) async throws -> [UUID: [UUID]]
    func pendingChoices(_ jobs: Set<UUID>) async throws -> [UUID: ReviewChoice]
    func requestChoice(_ choice: ReviewChoice, job: UUID, batch: UUID) async throws -> String
    func keep(job: UUID, pick: Int) async throws -> PhotoStatus
    func status(job: UUID) async throws -> PhotoStatus
    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus
    func retry(job: UUID, beforeSend: @escaping @MainActor () async throws -> Void) async throws -> PhotoStatus
    func uploadPreview(_ data: Data, job: UUID, index: Int) async throws
    func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor (PreviewUpload) -> Void,
                        queued: @escaping @MainActor () -> Void) async throws
    func uploadRAW(_ url: URL, path: String, remaining: @MainActor (Int64) -> Void) async throws
    func download(path: String, to: URL) async throws
}

extension PhotoService {
    func retry(job: UUID, beforeSend: @escaping @MainActor () async throws -> Void) async throws -> PhotoStatus {
        try await beforeSend()
        return try await action(job: job, action: .retry)
    }
    var usage: PhotoTransferUsage { PhotoTransferUsage() }
    var onUsage: (@MainActor () -> Void)? { get { nil } set {} }
    func resumeTransfers() async throws {}
    func beginBatch(job: UUID, formats: [String], batch: UUID, part: PhotoBatchPart) async throws -> PhotoStatus {
        try await begin(job: job, formats: formats)
    }
    func reviewFocus(_ batches: Set<UUID>) async throws -> [UUID: [UUID]] { [:] }
    func editQueue(_ jobs: Set<UUID>) async throws -> [UUID: PhotoEditState] { [:] }
    func pendingChoices(_ jobs: Set<UUID>) async throws -> [UUID: ReviewChoice] { [:] }
    func requestChoice(_ choice: ReviewChoice, job: UUID, batch: UUID) async throws -> String {
        throw PhotoServiceError.invalidResponse
    }

    func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor (PreviewUpload) -> Void,
                        queued: @escaping @MainActor () -> Void) async throws {
        for file in files {
            try Task.checkCancellation()
            try await uploadPreview(Data(contentsOf: file.url), job: file.job, index: file.index)
            uploaded(file)
        }
    }
}

enum ReviewChoice: String, Codable, Sendable { case keep, dismiss }

enum PhotoAction: String, Codable, Sendable {
    case saved, verified, retry, cancelled, available, dismissed
}

struct PhotoChoice: Codable, Sendable, Equatable {
    let pick: Int
    // Only earlier ranked imports included decisions at the preview stage.
    let score: Int?
    let auto: Bool?
    let job: UUID
}

struct EditVerdict: Codable, Sendable, Equatable {
    enum Decision: String, Codable, Sendable { case save, review, reject }
    let decision: Decision
    // Keep the rounded integer for old app installs; scoreTenths is exact.
    let score: Int
    let scoreTenths: Int?

    enum CodingKeys: String, CodingKey {
        case decision, score
        case scoreTenths = "score_tenths"
    }

    init(decision: Decision, score: Int, scoreTenths: Int? = nil) {
        self.decision = decision
        self.score = score
        self.scoreTenths = scoreTenths
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        decision = try values.decode(Decision.self, forKey: .decision)
        score = try values.decode(Int.self, forKey: .score)
        scoreTenths = try values.decodeIfPresent(Int.self, forKey: .scoreTenths)
        guard (1...10).contains(score),
              scoreTenths.map({ (10...100).contains($0) && ($0 + 5) / 10 == score }) ?? true
        else {
            throw DecodingError.dataCorruptedError(forKey: .score, in: values, debugDescription: "Invalid edit score")
        }
    }

    var rankScore: Int { scoreTenths ?? score * 10 }
    var scoreText: String {
        guard let scoreTenths else { return String(score) }
        return String(scoreTenths / 10) + "." + String(scoreTenths % 10)
    }
}

struct PhotoStatus: Codable, Sendable {
    enum Stage: String, Codable, Sendable {
        case previews, selecting, ranked, rejected, needRaw = "need_raw", developing, ready, failed, saved, cancelled
    }

    let stage: Stage
    let pick: Int?
    let missing: [Int]
    let raw: String?
    let result: String?
    let detail: String?
    let choices: [PhotoChoice]?
    let shortlist: Bool?
    let verdict: EditVerdict?
    let directed: Bool?
    let edition: Int?
    let waiting: String?
    let choice: ReviewChoice?
    var original_copy: Bool?

    init(stage: Stage, pick: Int? = nil, missing: [Int] = [], raw: String? = nil,
         result: String? = nil, detail: String? = nil, choices: [PhotoChoice]? = nil,
         shortlist: Bool? = nil, verdict: EditVerdict? = nil, directed: Bool? = nil,
         edition: Int? = nil, waiting: String? = nil, choice: ReviewChoice? = nil) {
        self.stage = stage
        self.pick = pick
        self.missing = missing
        self.raw = raw
        self.result = result
        self.detail = detail
        self.choices = choices
        self.shortlist = shortlist
        self.verdict = verdict
        self.directed = directed
        self.edition = edition
        self.waiting = waiting
        self.choice = choice
    }
}

enum PhotoServiceError: LocalizedError {
    case invalidResponse, invalidPreview, invalidRAW, rawPartsUnavailable, transferSettled, http(Int)

    var retryable: Bool {
        if case .transferSettled = self { return true }
        if case .http(let code) = self {
            return [408, 409, 429].contains(code) || (500...599).contains(code)
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "The photo service returned an unexpected response. Try again."
        case .invalidPreview: "Each burst needs 1–20 frames with JPEG previews up to 2 MB each."
        case .invalidRAW: "Check the staged original. Camera RAWs support up to 128 MiB and phone stills up to 50 MiB."
        case .rawPartsUnavailable: "Couldn’t confirm this large RAW upload. Keep the original and retry after checking the import."
        case .transferSettled: "A previous transfer has finished. Checking its result."
        case .http(401), .http(403): "Sign in again with the account that started this import."
        case .http(409): "The photo may already be uploaded. Checking the job again."
        case .http(413): "The photo is too large to upload."
        case .http(let code): "The photo service couldn’t complete this request (HTTP \(code))."
        }
    }
}

@MainActor
final class SupabasePhotoService: PhotoService {
    let userID: UUID
    private let token: @MainActor (Bool) async throws -> String
    private let session: URLSession
    private let transfers: PhotoTransfers?
    private let allowCellular: @MainActor () -> Bool
    private let wifiOrWired: @MainActor () -> Bool?
    private(set) var usage = PhotoTransferUsage() { didSet { onUsage?() } }
    var onUsage: (@MainActor () -> Void)?
    private var owner: String { userID.uuidString.lowercased() }

    init(userID: UUID, session: URLSession = URLSession(configuration: .ephemeral),
         transfers: PhotoTransfers? = nil,
         allowCellular: @escaping @MainActor () -> Bool = { false },
         wifiOrWired: @escaping @MainActor () -> Bool? = { nil },
         token: @escaping @MainActor (_ forceRefresh: Bool) async throws -> String) {
        self.userID = userID
        self.session = session
        self.transfers = transfers
        self.token = token
        self.allowCellular = allowCellular
        self.wifiOrWired = wifiOrWired
    }

    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    var canExchangeEvidence: Bool { evidenceOrigin != nil }

    var evidenceOrigin: String? {
        #if DEBUG
        let interceptors = session.configuration.protocolClasses
        if interceptors?.count == 1, let first = interceptors?.first,
           first is SyntheticEvidenceTransport.Type { return "https://synthetic.invalid" }
        #endif
        #if MUFFLY_EVIDENCE_CANARY
        return PhotoProject.isolated?.origin(for: userID)
        #else
        return nil
        #endif
    }

    func sendEvidencePermission(_ body: Data, validate: @escaping @MainActor () async throws -> Void) async throws -> Data {
        guard canExchangeEvidence else { throw CancellationError() }
        guard !PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowCellular(), wifiOrWired: wifiOrWired())
        else { throw URLError(.notConnectedToInternet) }
        return try await send("rest/v1/rpc/photo_evidence_consent_v1", type: "application/json", body: body,
                              beforeSend: validate)
    }

    func evidence(batch: UUID, epoch: UUID, answer: PhotoEvidenceTrial.Answer?,
                  validate: @escaping @MainActor () async throws -> Void) async throws -> PhotoEvidenceTrial.Reply {
        guard canExchangeEvidence else { throw CancellationError() }
        struct Envelope: Encodable {
            let p_owner, p_batch, p_epoch: UUID
            let p_reply: PhotoEvidenceTrial.Answer?
        }
        guard !PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowCellular(), wifiOrWired: wifiOrWired())
        else { throw URLError(.notConnectedToInternet) }
        let body = try JSONEncoder().encode(Envelope(p_owner: userID, p_batch: batch, p_epoch: epoch, p_reply: answer))
        guard body.count <= 560000 else { throw PhotoServiceError.invalidResponse }
        let data = try await send("rest/v1/rpc/photo_evidence_v1", type: "application/json",
                                  body: body, beforeSend: {
            try await validate()
            guard !PhotoNetworkPolicy.waitsForWiFi(allowsCellular: self.allowCellular(), wifiOrWired: self.wifiOrWired())
            else { throw URLError(.notConnectedToInternet) }
        })
        guard data.count <= 16384 else { throw PhotoServiceError.invalidResponse }
        return try JSONDecoder().decode(PhotoEvidenceTrial.Reply.self,from: data)
    }
    #endif

    #if DEBUG
    var canRehearseCustody: Bool {
        let protocols = session.configuration.protocolClasses
        return transfers == nil && protocols?.count == 1 && protocols?.first is SyntheticCustodyTransport.Type
    }

    private var receivingCustodyImage = false

    private func retainedReply(_ path: String, body: Data?, limit: Int, mime: String,
                               validate: @escaping @MainActor () async throws -> Void) async throws -> Data {
        guard canRehearseCustody else { throw CancellationError() }
        try await waitForNetwork()
        var request = URLRequest(url: URL(string: "https://custody.invalid")!.appending(path: path),
                                 cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = body == nil ? "GET" : "POST"
        if let body {
            guard body.count <= 4 * 1024 * 1024 else { throw PhotoServiceError.invalidResponse }
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if path == "rest/v1/rpc/photo_begin_retained_v1" {
                request.setValue("heic", forHTTPHeaderField: "X-Muffly-Photo-Result")
            }
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Bearer \(try await token(false))", forHTTPHeaderField: "Authorization")
        try await validate()
        try Task.checkCancellation()
        PhotoNetworkPolicy.apply(&request, allowsCellular: allowCellular())
        let bytes = try await RetainedReply.read(request, using: session.configuration, limit: limit, mime: mime)
        try await validate()
        return bytes
    }

    func custody(_ method: RetainedRPC, body: Data,
                 validate: @escaping @MainActor () async throws -> Void) async throws -> Data {
        try await retainedReply("rest/v1/rpc/photo_\(method.rawValue)_v1", body: body,
                                limit: method == .retained ? 16 * 1024 * 1024 : 65536,
                                mime: "application/json", validate: validate)
    }

    func custodyRAW(_ transfer: RetainedDownload, index: Int,
                    validate: @escaping @MainActor () async throws -> Void) async throws -> Data {
        guard !receivingCustodyImage, transfer.owner == userID, transfer.hashes.indices.contains(index)
        else { throw PhotoServiceError.invalidResponse }
        receivingCustodyImage = true
        defer { receivingCustodyImage = false }
        let length = transfer.length(index)
        try RetainedReply.allowTransfer(length)
        let data = try await retainedReply("storage/v1/object/authenticated/photos/" + transfer.object(index),
                                           body: nil, limit: length, mime: "application/octet-stream",
                                           validate: validate)
        guard data.count == length else { throw PhotoServiceError.invalidRAW }
        usage.downloaded += Int64(data.count)
        return data
    }

    func custodyImage(_ path: String, result: Bool,
                      validate: @escaping @MainActor () async throws -> Void) async throws -> Data {
        let parts = path.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard !receivingCustodyImage, parts.count == 3, parts[0] == owner,
              let job = UUID(uuidString: String(parts[1])), parts[1] == job.uuidString.lowercased()
        else { throw PhotoServiceError.invalidResponse }
        let name = String(parts[2])
        let mime: String
        if result {
            try RetainedReply.allowTransfer(RawParts.singleLimit)
            guard let format = PhotoResultFormat.result(name) else { throw PhotoServiceError.invalidResponse }
            mime = format.mimeType
        } else {
            guard name.wholeMatch(of: #/(?:preview/(?:[0-9]|1[0-9])|review(?:-[1-9][0-9]*)?)\.jpg/#) != nil
            else { throw PhotoServiceError.invalidResponse }
            mime = PhotoResultFormat.jpeg.mimeType
        }
        receivingCustodyImage = true
        defer { receivingCustodyImage = false }
        let data = try await retainedReply("storage/v1/object/authenticated/photos/" + path, body: nil,
                                           limit: result ? RawParts.singleLimit : 2_097_152,
                                           mime: mime, validate: validate)
        usage.downloaded += Int64(data.count)
        if !result { try await RetainedReply.thumbnail(data, edge: name.hasPrefix("preview/") ? 1024 : 1200) }
        return data
    }
    #endif

    func sendDiagnostics(_ events: [PhotoDiagnostic]) async throws -> [PhotoDiagnostic.Outcome] {
        guard !PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowCellular(), wifiOrWired: wifiOrWired())
        else { throw URLError(.notConnectedToInternet) }
        struct Payload: Encodable { let p_owner: UUID; let p_events: [PhotoDiagnostic] }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let body = try encoder.encode(Payload(p_owner: userID, p_events: events))
        let data = try await send("rest/v1/rpc/photo_record_diagnostics", type: "application/json", body: body)
        return try JSONDecoder().decode([PhotoDiagnostic.Outcome].self, from: data)
    }

    // There is intentionally no owner-wide barrier. The background session
    // reconciles only the exact storage request about to be (re)attempted.
    private func waitForNetwork() async throws {
        if PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowCellular(), wifiOrWired: wifiOrWired()) {
            await PhotoTrace.current?.log(.waitingWifi)
        }
        while PhotoNetworkPolicy.waitsForWiFi(allowsCellular: allowCellular(), wifiOrWired: wifiOrWired()) {
            try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
    }

    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus {
        guard (1...20).contains(formats.count), formats.allSatisfy({ $0 == "arw" || $0 == "dng" }) else {
            throw PhotoServiceError.invalidPreview
        }
        return try await rpc("begin_shortlist", job: job, parameters: ["p_formats": formats])
    }

    func beginBatch(job: UUID, formats: [String], batch: UUID, part: PhotoBatchPart) async throws -> PhotoStatus {
        guard (0..<part.count).contains(part.index), (1...20).contains(formats.count),
              formats.allSatisfy(CameraFile.supportedExtensions.contains) else { throw PhotoServiceError.invalidPreview }
        var params: [String: Any] = ["p_formats": formats, "p_batch": batch.uuidString.lowercased(),
                                     "p_part": part.index, "p_count": part.count]
        if let cutoff = part.autoSaveTenths {
            params["p_auto_save_tenths"] = cutoff
            params["p_focus_note"] = part.focusNote
            let status = try await rpc("begin_with_policy", job: job, parameters: params)
            guard status.directed == true else { throw PhotoServiceError.invalidResponse }
            return status
        }
        return try await rpc("begin_directed", job: job, parameters: params)
    }

    func reviewFocus(_ batches: Set<UUID>) async throws -> [UUID: [UUID]] {
        let body = try JSONSerialization.data(withJSONObject: ["p_batches": batches.map { $0.uuidString.lowercased() }])
        let data = try await send("rest/v1/rpc/photo_batch_focus", type: "application/json", body: body)
        var focus = [UUID: [UUID]]()
        for (key, ids) in try JSONDecoder().decode([String: [UUID]].self, from: data) {
            guard let batch = UUID(uuidString: key), batches.contains(batch) else { throw PhotoServiceError.invalidResponse }
            focus[batch] = ids
        }
        return focus
    }

    func pendingChoices(_ jobs: Set<UUID>) async throws -> [UUID: ReviewChoice] {
        guard !jobs.isEmpty else { return [:] }
        let body = try JSONSerialization.data(withJSONObject: ["p_jobs": jobs.map { $0.uuidString.lowercased() }])
        let data = try await send("rest/v1/rpc/photo_pending", type: "application/json", body: body)
        var result = [UUID: ReviewChoice]()
        for (key, value) in try JSONDecoder().decode([String: ReviewChoice].self, from: data) {
            guard let id = UUID(uuidString: key), jobs.contains(id) else { throw PhotoServiceError.invalidResponse }
            result[id] = value
        }
        return result
    }

    func requestChoice(_ choice: ReviewChoice, job: UUID, batch: UUID) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "p_owner": owner, "p_job": job.uuidString.lowercased(), "p_choice": choice.rawValue,
            "p_batch": batch.uuidString.lowercased()])
        let data = try await send("rest/v1/rpc/photo_choice", type: "application/json", body: body)
        let result = try JSONDecoder().decode(String.self, from: data)
        guard result == "pending" || result == (choice == .keep ? "saved" : "dismissed")
        else { throw PhotoServiceError.invalidResponse }
        return result
    }

    func keep(job: UUID, pick: Int) async throws -> PhotoStatus {
        try await rpc("keep", job: job, parameters: ["p_pick": pick])
    }

    func editQueue(_ jobs: Set<UUID>) async throws -> [UUID: PhotoEditState] {
        guard !jobs.isEmpty else { return [:] }
        let body = try JSONSerialization.data(withJSONObject: ["p_jobs": jobs.map { $0.uuidString.lowercased() }])
        let data = try await send("rest/v1/rpc/photo_edit_queue", type: "application/json", body: body)
        var result = [UUID: PhotoEditState]()
        for (key, value) in try JSONDecoder().decode([String: PhotoEditState].self, from: data) {
            guard let id = UUID(uuidString: key), jobs.contains(id) else { throw PhotoServiceError.invalidResponse }
            result[id] = value
        }
        return result
    }

    func status(job: UUID) async throws -> PhotoStatus {
        try await rpc("status", job: job)
    }

    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus {
        try await rpc("action", job: job, parameters: ["p_action": action.rawValue])
    }

    func retry(job: UUID, beforeSend: @escaping @MainActor () async throws -> Void) async throws -> PhotoStatus {
        try await rpc("action", job: job, parameters: ["p_action": PhotoAction.retry.rawValue], beforeSend: beforeSend)
    }

    private func rpc(_ name: String, job: UUID, parameters: [String: Any] = [:],
                     beforeSend: (@MainActor () async throws -> Void)? = nil) async throws -> PhotoStatus {
        var body = parameters
        body["p_job"] = job.uuidString.lowercased()
        let data = try await send("rest/v1/rpc/photo_\(name)", type: "application/json",
                                  body: JSONSerialization.data(withJSONObject: body), beforeSend: beforeSend)
        guard let status = try? JSONDecoder().decode(PhotoStatus.self, from: data) else {
            throw PhotoServiceError.invalidResponse
        }
        return status
    }

    private func previewPath(_ job: UUID, _ index: Int, size: Int) throws -> String {
        guard (0..<20).contains(index), (1...2_097_152).contains(size) else {
            throw PhotoServiceError.invalidPreview
        }
        return "storage/v1/object/photos/\(owner)/\(job.uuidString.lowercased())/preview/\(index).jpg"
    }

    func uploadPreview(_ data: Data, job: UUID, index: Int) async throws {
        try await send(previewPath(job, index, size: data.count), type: "image/jpeg", body: data)
    }

    func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor (PreviewUpload) -> Void,
                        queued: @escaping @MainActor () -> Void) async throws {
        var remaining = Set(files.map(\.url))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for file in files {
                let size = try file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let path = try previewPath(file.job, file.index, size: size)
                group.addTask { @MainActor [self] in
                    try await send(path, type: "image/jpeg", upload: file.url, queued: {
                        if remaining.remove(file.url) != nil && remaining.isEmpty { queued() }
                    })
                    uploaded(file)
                }
            }
            try await group.waitForAll()
        }
    }

    func uploadRAW(_ url: URL, path: String, remaining: @MainActor (Int64) -> Void = { _ in }) async throws {
        try validate(path, raw: true)
        guard url.isFileURL, let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...RawParts.maximum).contains(size) else { throw PhotoServiceError.invalidRAW }
        if size <= RawParts.singleLimit {
            remaining(Int64(size))
            try await send("storage/v1/object/photos/\(path)", type: "application/octet-stream", upload: url)
            remaining(0)
            return
        }
        guard path.hasSuffix("/raw/0.arw") || path.hasSuffix("/raw/0.dng") else {
            throw PhotoServiceError.invalidRAW
        }
        let job = String(path.split(separator: "/")[1]) // Owner and canonical job validated above.
        let plan = try await RawParts.inspect(url, size: size)
        let body = try JSONSerialization.data(withJSONObject: [
            "p_owner": owner, "p_job": job, "p_bytes": size, "p_sha256": plan.digest, "p_parts": plan.hashes
        ] as [String: Any])
        func missing() async throws -> [Int] {
            let reply: Data
            do {
                reply = try await send("rest/v1/rpc/photo_raw_parts", type: "application/json", body: body)
            } catch PhotoServiceError.http(422) {
                throw ImportFailure.worker("RAW parts differ. Retry cannot replace them. Verify the original on the card before Skip, then use Reprocess photos.")
            } catch PhotoServiceError.http(400), PhotoServiceError.http(404) {
                // A changed manifest or an older server must only block this job.
                throw PhotoServiceError.rawPartsUnavailable
            }
            guard let indices = try? JSONDecoder().decode([Int].self, from: reply),
                  indices == Array(Set(indices)).sorted(), indices.allSatisfy(plan.hashes.indices.contains)
            else { throw PhotoServiceError.rawPartsUnavailable }
            return indices
        }
        let indices = try await missing()
        // A prior process or a lost reply may already account for some parts.
        // The manifest is authoritative, including the short last part.
        func partBytes(_ index: Int) -> Int64 { Int64(min(RawParts.chunk, size - index * RawParts.chunk)) }
        var pending = indices.reduce(Int64(0)) { $0 + partBytes($1) }
        remaining(pending)
        guard !indices.isEmpty else { return }
        for index in indices {
            let temporary = try RawParts.temporaryFile()
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await plan.stage(index, from: url, to: temporary)
            try await send("storage/v1/object/photos/\(path).part\(index)", type: "application/octet-stream", upload: temporary)
            pending -= partBytes(index)
            remaining(pending)
        }
        guard try await missing().isEmpty else { throw PhotoServiceError.transferSettled }
    }

    func download(path: String, to destination: URL) async throws {
        try validate(path, raw: false)
        try await send("storage/v1/object/authenticated/photos/\(path)", download: destination)
    }

    private func validate(_ path: String, raw: Bool) throws {
        let parts = path.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == owner,
              let job = UUID(uuidString: String(parts[1])), parts[1] == job.uuidString.lowercased(),
              raw ? parts[2].wholeMatch(of: #/raw/(?:[0-9]|1[0-9])\.(?:arw|dng|jpg|jpeg|heic|heif)/#) != nil : PhotoResultFormat.result(String(parts[2])) != nil
        else { throw PhotoServiceError.invalidResponse }
    }

    private func countUpload(_ bytes: Int64, path: String) {
        if path.contains("/raw/") { usage.rawUploaded += bytes }
        else { usage.previewUploaded += bytes }
    }

    // A background transfer carries a contact sheet packet only. Its identity
    // must survive relaunch because all batches share the same RPC path.
    func videoReview(batch: UUID, packet: URL?, close: Bool) async throws -> VideoReply {
        let path = "rest/v1/rpc/video_review"
        let body = try JSONSerialization.data(withJSONObject: [
            "p_owner": owner, "p_batch": batch.uuidString, "p_close": close] as [String: Any])
        func state() async throws -> VideoReply {
            let data = try await send(path, type: "application/json", body: body)
            return try JSONDecoder().decode(VideoReply.self, from: data)
        }
        let current = try await state()
        guard !close, current.stage == .new, let packet else { return current }
        guard packet.lastPathComponent == "previews.json", packet.isFileURL,
              (1...4_194_304).contains(VideoStore.size(packet)) else { throw VideoIssue.incomplete }
        do {
            let data = try await send(path, type: "application/json", upload: packet, video: batch)
            return try JSONDecoder().decode(VideoReply.self, from: data)
        } catch PhotoServiceError.transferSettled {
            return try await state()
        }
    }

    @discardableResult
    private func send(_ path: String, type: String? = nil, body: Data? = nil,
                      upload: URL? = nil, download: URL? = nil, video: UUID? = nil,
                      beforeSend: (@MainActor () async throws -> Void)? = nil,
                      queued: @MainActor () -> Void = {}) async throws -> Data {
        if let part = PhotoTrace.current?.partRequest(path, upload: upload) {
            return try await part.run {
                try await perform(path, type, body, upload, download, video, queued)
            }
        }
        return try await perform(path, type, body, upload, download, video, queued, beforeSend)
    }

    private func perform(_ path: String, _ type: String?, _ body: Data?, _ upload: URL?, _ download: URL?,
                         _ video: UUID?, _ queued: @MainActor () -> Void,
                         _ beforeSend: (@MainActor () async throws -> Void)? = nil) async throws -> Data {
        var request = URLRequest(url: PhotoProject.url.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData)
        #if DEBUG
        if canRehearseCustody {
            request.url = URL(string: "https://custody.invalid")!.appending(path: path)
        }
        #endif
        request.httpMethod = download == nil ? "POST" : "GET"
        request.setValue(PhotoProject.key, forHTTPHeaderField: "apikey")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        // Advertise support only at creation. Old servers ignore this header,
        // and retries retain the original job or batch delivery format.
        if path.hasPrefix("rest/v1/rpc/photo_begin") {
            request.setValue("heic", forHTTPHeaderField: "X-Muffly-Photo-Result")
        }
        request.httpBody = body
        if let video {
            request.setValue(owner + "/" + video.uuidString.lowercased(), forHTTPHeaderField: PhotoTransfers.videoHeader)
        }

        // Only replay after authentication fails. A lost upload must go through photo_status first.
        for refresh in [false, true] {
            try await waitForNetwork()
            request.setValue("Bearer \(try await token(refresh))", forHTTPHeaderField: "Authorization")
            try Task.checkCancellation()
            PhotoNetworkPolicy.apply(&request, allowsCellular: allowCellular())
            var data = Data()
            let response: URLResponse
            // Multipart scratch can be gone by the time URLSession replies.
            let payload = upload.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? body?.count ?? 0
            let route = PhotoConnectivity.shared.revision
            let started = ProcessInfo.processInfo.systemUptime
            var temporary: URL?
            defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
            if let upload, let transfers {
                (data, response) = try await transfers.upload(request, file: upload, queued: {
                    if !refresh { queued() }
                }, sent: { [self] delta in countUpload(delta, path: path) })
            } else if let upload {
                (data, response) = try await session.upload(for: request, fromFile: upload, delegate: PhotoRedirectBlocker.shared)
                countUpload(Int64((try? upload.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0), path: path)
            } else if let download, let transfers {
                response = try await transfers.download(request, to: download) { [self] bytes in
                    usage.downloaded += bytes
                }
            } else if download != nil {
                (temporary, response) = try await session.download(for: request, delegate: PhotoRedirectBlocker.shared)
                if let temporary {
                    usage.downloaded += Int64((try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            } else {
                if !refresh, let beforeSend {
                    try await beforeSend()
                    do { try Task.checkCancellation() }
                    catch { throw RetryCancelledBeforeSend() }
                }
                (data, response) = try await session.data(for: request, delegate: PhotoRedirectBlocker.shared)
                if type == "image/jpeg" { countUpload(Int64(body?.count ?? 0), path: path) }
            }
            guard let code = (response as? HTTPURLResponse)?.statusCode else {
                throw PhotoServiceError.invalidResponse
            }
            PhotoTrace.current?.http = code
            #if DEBUG || MUFFLY_EVIDENCE_CANARY
            // Re-poll a fresh page on the next handoff after an auth failure.
            if code == 401 && path.hasPrefix("rest/v1/rpc/photo_evidence_") { throw PhotoServiceError.http(401) }
            #endif
            #if DEBUG
            if code == 401 && canRehearseCustody { throw PhotoServiceError.http(401) }
            #endif
            if code == 401 && !refresh { continue }
            if code == 400, let error = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               error["error"] as? String == "Duplicate" || error["statusCode"] as? String == "409" {
                throw PhotoServiceError.http(409)
            }
            guard (200...299).contains(code) else { throw PhotoServiceError.http(code) }
            if download == nil, path.hasPrefix("storage/v1/object/photos/"), response.url == request.url {
                usage.confirmed.received(Int64(payload), start: started, end: ProcessInfo.processInfo.systemUptime,
                                         startedOn: route, finishedOn: PhotoConnectivity.shared.revision,
                                         raw: path.contains("/raw/"))
            }
            if let download {
                guard let format = PhotoResultFormat(rawValue: request.url?.pathExtension ?? ""),
                      response.mimeType == format.mimeType else { throw PhotoServiceError.invalidResponse }
                if let temporary {
                    let files = FileManager.default
                    if files.fileExists(atPath: download.path) {
                        _ = try files.replaceItemAt(download, withItemAt: temporary)
                    } else {
                        try files.moveItem(at: temporary, to: download)
                    }
                }
                guard let size = try download.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      (1...52_428_800).contains(size) else {
                    throw PhotoServiceError.invalidResponse
                }
                usage.completedEdits += 1
                usage.completedEditBytes += Int64(size)
            }
            return data
        }
        throw PhotoServiceError.http(401)
    }
}
