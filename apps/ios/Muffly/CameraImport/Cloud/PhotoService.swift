import Foundation

struct PreviewUpload: Sendable {
    let job: UUID
    let index: Int
    let url: URL
}

@MainActor
protocol PhotoService: AnyObject {
    var userID: UUID { get }
    func resumeTransfers() async throws
    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus
    func keep(job: UUID, pick: Int) async throws -> PhotoStatus
    func status(job: UUID) async throws -> PhotoStatus
    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus
    func uploadPreview(_ data: Data, job: UUID, index: Int) async throws
    func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor () -> Void,
                        queued: @escaping @MainActor () -> Void) async throws
    func uploadRAW(_ url: URL, path: String) async throws
    func download(path: String, to: URL) async throws
}

extension PhotoService {
    func resumeTransfers() async throws {}

    func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor () -> Void,
                        queued: @escaping @MainActor () -> Void) async throws {
        for file in files {
            try Task.checkCancellation()
            try await uploadPreview(Data(contentsOf: file.url), job: file.job, index: file.index)
            uploaded()
        }
    }
}

enum PhotoAction: String, Codable, Sendable {
    case saved, retry, cancelled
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

    init(stage: Stage, pick: Int? = nil, missing: [Int] = [], raw: String? = nil,
         result: String? = nil, detail: String? = nil, choices: [PhotoChoice]? = nil,
         shortlist: Bool? = nil, verdict: EditVerdict? = nil) {
        self.stage = stage
        self.pick = pick
        self.missing = missing
        self.raw = raw
        self.result = result
        self.detail = detail
        self.choices = choices
        self.shortlist = shortlist
        self.verdict = verdict
    }
}

enum PhotoServiceError: LocalizedError {
    case invalidResponse, invalidPreview, invalidRAW, http(Int)

    var retryable: Bool {
        if case .http(let code) = self {
            return [408, 409, 429].contains(code) || (500...599).contains(code)
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "The photo service returned an unexpected response. Try again."
        case .invalidPreview: "Each burst needs 1–20 RAW frames with JPEG previews up to 2 MB each."
        case .invalidRAW: "Select an ARW or DNG file up to 50 MB."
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
    private var owner: String { userID.uuidString.lowercased() }

    init(userID: UUID, session: URLSession = URLSession(configuration: .ephemeral),
         transfers: PhotoTransfers? = nil,
         token: @escaping @MainActor (_ forceRefresh: Bool) async throws -> String) {
        self.userID = userID
        self.session = session
        self.transfers = transfers
        self.token = token
    }

    func resumeTransfers() async throws {
        try await transfers?.settle(owner: userID)
    }

    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus {
        guard (1...20).contains(formats.count), formats.allSatisfy({ $0 == "arw" || $0 == "dng" }) else {
            throw PhotoServiceError.invalidPreview
        }
        return try await rpc("begin_shortlist", job: job, parameters: ["p_formats": formats])
    }

    func keep(job: UUID, pick: Int) async throws -> PhotoStatus {
        try await rpc("keep", job: job, parameters: ["p_pick": pick])
    }

    func status(job: UUID) async throws -> PhotoStatus {
        try await rpc("status", job: job)
    }

    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus {
        try await rpc("action", job: job, parameters: ["p_action": action.rawValue])
    }

    private func rpc(_ name: String, job: UUID, parameters: [String: Any] = [:]) async throws -> PhotoStatus {
        var body = parameters
        body["p_job"] = job.uuidString.lowercased()
        let data = try await send("rest/v1/rpc/photo_\(name)", type: "application/json",
                                  body: JSONSerialization.data(withJSONObject: body))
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

    func uploadPreviews(_ files: [PreviewUpload], uploaded: @escaping @MainActor () -> Void,
                        queued: @escaping @MainActor () -> Void) async throws {
        var remaining = Set(files.map(\.url))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for file in files {
                let size = try file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let path = try previewPath(file.job, file.index, size: size)
                group.addTask { @MainActor [self] in
                    try await send(path, type: "image/jpeg", upload: file.url) {
                        if remaining.remove(file.url) != nil && remaining.isEmpty { queued() }
                    }
                    uploaded()
                }
            }
            try await group.waitForAll()
        }
    }

    func uploadRAW(_ url: URL, path: String) async throws {
        try validate(path, raw: true)
        guard url.isFileURL, let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...52_428_800).contains(size) else { throw PhotoServiceError.invalidRAW }
        try await send("storage/v1/object/photos/\(path)", type: "application/octet-stream", upload: url)
    }

    func download(path: String, to destination: URL) async throws {
        try validate(path, raw: false)
        try await send("storage/v1/object/authenticated/photos/\(path)", download: destination)
    }

    private func validate(_ path: String, raw: Bool) throws {
        let parts = path.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == owner,
              let job = UUID(uuidString: String(parts[1])), parts[1] == job.uuidString.lowercased(),
              raw ? parts[2].wholeMatch(of: #/raw/(?:[0-9]|1[0-9])\.(?:arw|dng)/#) != nil : parts[2] == "result.jpg"
        else { throw PhotoServiceError.invalidResponse }
    }

    @discardableResult
    private func send(_ path: String, type: String? = nil, body: Data? = nil,
                      upload: URL? = nil, download: URL? = nil,
                      queued: @MainActor () -> Void = {}) async throws -> Data {
        var request = URLRequest(url: PhotoProject.url.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = download == nil ? "POST" : "GET"
        request.setValue(PhotoProject.key, forHTTPHeaderField: "apikey")
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        // Only replay after authentication fails. A lost upload must go through photo_status first.
        for refresh in [false, true] {
            request.setValue("Bearer \(try await token(refresh))", forHTTPHeaderField: "Authorization")
            var data = Data()
            let response: URLResponse
            var temporary: URL?
            defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
            if let upload, let transfers {
                (data, response) = try await transfers.upload(request, file: upload) {
                    if !refresh { queued() }
                }
            } else if let upload {
                (data, response) = try await session.upload(for: request, fromFile: upload, delegate: PhotoRedirectBlocker.shared)
            } else if download != nil {
                (temporary, response) = try await session.download(for: request, delegate: PhotoRedirectBlocker.shared)
            } else {
                (data, response) = try await session.data(for: request, delegate: PhotoRedirectBlocker.shared)
            }
            guard let code = (response as? HTTPURLResponse)?.statusCode else {
                throw PhotoServiceError.invalidResponse
            }
            if code == 401 && !refresh { continue }
            if code == 400, let error = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               error["error"] as? String == "Duplicate" || error["statusCode"] as? String == "409" {
                throw PhotoServiceError.http(409)
            }
            guard (200...299).contains(code) else { throw PhotoServiceError.http(code) }
            if let temporary, let download {
                guard response.mimeType == "image/jpeg" else { throw PhotoServiceError.invalidResponse }
                let files = FileManager.default
                if files.fileExists(atPath: download.path) {
                    _ = try files.replaceItemAt(download, withItemAt: temporary)
                } else {
                    try files.moveItem(at: temporary, to: download)
                }
            }
            return data
        }
        throw PhotoServiceError.http(401)
    }
}
