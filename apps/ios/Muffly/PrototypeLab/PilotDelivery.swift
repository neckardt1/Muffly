import AVFoundation
import CryptoKit
import Foundation

// Private, purgeable retry copy. Journal entries keep only the digest.
struct PilotAudio {
    static let limit = 1_048_576
    let folder: URL
    let url: URL

    init(owner: UUID, request: UUID, root: URL = FileManager.default.temporaryDirectory) {
        folder = root.appendingPathComponent("LabVoicePending", isDirectory: true)
        url = folder.appendingPathComponent("\(owner)-\(request).m4a")
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func prepare(_ source: URL) throws -> String {
        let file = try AVAudioFile(forReading: source)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        guard duration > 0, duration <= 90.1,
              let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (64...Self.limit).contains(size) else { throw URLError(.dataLengthExceedsMaximum) }
        let data = try Data(contentsOf: source)
        guard data.count == size else { throw URLError(.cannotDecodeContentData) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return Self.digest(data)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    func bytes(for digest: String, since date: Date) throws -> Data? {
        guard date.timeIntervalSinceNow > -86400 else { remove(); return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.limit, Self.digest(data) == digest else { throw URLError(.cannotDecodeContentData) }
        return data
    }

    static func prune(root: URL = FileManager.default.temporaryDirectory) {
        let dir = root.appendingPathComponent("LabVoicePending", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "m4a" {
            if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date.timeIntervalSinceNow <= -86400 { try? FileManager.default.removeItem(at: file) }
        }
    }
}

extension PilotReply {
    enum Delivery: String, Codable { case pending, failed, sent, sentExpired, pendingExpired, missing }

    // Construct the wire format explicitly. The source prompts and account never enter the detail.
    var detail: [String: Any] {
        [
            "decision": decisionID, "revision": revisionID, "build": build,
            "action": action.rawValue.lowercased(), "variant": variant?.wireID as Any? ?? NSNull(),
            "comment": note, "comment_on": commentOn?.wireID as Any? ?? NSNull(), "live": live
        ]
    }

    func updating(_ value: Delivery) -> Self {
        var copy = self
        copy.delivery = value
        return copy
    }

    func acknowledgement(_ data: Data) throws -> Delivery {
        struct Response: Decodable {
            let id: UUID
            let sent: Bool
            let audio_sha256: String?
            let available: Bool?
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.id == id else { throw URLError(.badServerResponse) }
        guard response.audio_sha256 == audioSHA256 else { throw URLError(.badServerResponse) }
        if audioSHA256 != nil {
            guard let available = response.available else { throw URLError(.badServerResponse) }
            if !available { return response.sent ? .sentExpired : .pendingExpired }
        }
        return response.sent ? .sent : .pending
    }

    @MainActor func submit(using api: AccountAPI) async throws -> Delivery {
        guard api.active else { throw CancellationError() }
        let cache = PilotAudio(owner: api.owner, request: id)
        var payload = detail
        var checking = false
        if let audioSHA256 {
            var voice = ["sha256": audioSHA256]
            if let data = try cache.bytes(for: audioSHA256, since: date) {
                voice["m4a"] = data.base64EncodedString()
            } else { checking = true }
            payload["voice"] = voice
        }
        do {
            let response = try await api.rpc("muffly_prototype_feedback", [
                "p_owner": api.id, "p_request": id.uuidString, "p_detail": payload
            ])
            guard api.active else { throw CancellationError() }
            let result = try acknowledgement(response)
            if audioSHA256 != nil { cache.remove() }
            return result
        } catch let error as AccountAPI.HTTPError where checking && error.code == "PT404" {
            return .missing
        }
    }
}
