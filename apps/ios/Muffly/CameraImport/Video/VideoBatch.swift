import Foundation

struct ClipRange: Codable, Equatable, Sendable {
    var start: Int
    var end: Int
    var length: Int { end - start }

    func valid(for duration: Int) -> Bool { start >= 0 && end <= duration && start < end }
    static func clock(_ ms: Int) -> String {
        String(format: "%d:%02d.%03d", ms / 60_000, ms / 1000 % 60, ms % 1000)
    }
}

struct ClipInfo: Codable, Sendable {
    let duration: Int
    let width, height: Int
    let fps: Double
    let codec: String
    let audio: Bool
    let created: Date?

    var full: ClipRange { .init(start: 0, end: duration) }

    // Use the midpoint of each bin, avoiding a possibly empty end frame.
    var sampleTimes: [Int] {
        let n = min(8, max(1, duration / 400))
        return (0..<n).map { ((2 * $0 + 1) * duration) / (2 * n) }
    }

    func checkExport(_ output: Self, range: ClipRange, proxy: Bool) throws {
        let tolerance = max(80, Int(2_000 / max(1, fps)))
        guard range.valid(for: duration), abs(output.duration - range.length) <= tolerance,
              output.audio == audio, output.height > 0, height > 0 else { throw VideoIssue.timing }
        if proxy {
            let ratio = Double(output.width * height) / Double(output.height * width)
            guard (0.96...1.04).contains(ratio) else { throw VideoIssue.orientation }
        } else {
            guard width == output.width && height == output.height else { throw VideoIssue.orientation }
        }
    }
}

struct VideoHint: Codable, Sendable, Equatable {
    let clip, start_ms, end_ms: Int
    let note: String
    var range: ClipRange { .init(start: start_ms, end: end_ms) }
}

struct VideoReply: Decodable, Sendable {
    enum Stage: String, Decodable { case new, waiting, ready, closed }
    let stage: Stage
    let suggestions: [VideoHint]?
}

struct VideoClip: Identifiable, Codable, Sendable {
    enum Stage: String, Codable { case missing, staged, ready, writing, saved, verified, dismissed }
    let id: Int
    let name: String
    var bytes: Int64 = 0
    var stage = Stage.missing
    var info: ClipInfo?
    var samples = [Int]()
    var proxyBytes: Int64 = 0
    var range: ClipRange?
    var problem: String?
    var decided: Bool { [.saved, .verified, .dismissed].contains(stage) }
}

struct VideoBatch: Identifiable, Codable, Sendable {
    enum Source: String, Codable { case files = "Files", picker = "Photos" }
    enum Review: String, Codable { case local, queued, waiting, ready, closing, closed }
    let id: UUID
    let owner: UUID
    let source: Source
    let date: Date
    var clips: [VideoClip]
    var review = Review.local
    var hints = [VideoHint]()
    var uploadBytes = 0
    // The RPC numbers just the submitted clips from 1. Freeze this order at
    // Ask, including across relaunches. Older requests always sent every clip.
    var packetIDs: [Int]?
    var reviewIDs: [Int] { packetIDs ?? clips.map(\.id) }
    var readyClips: [VideoClip] { clips.filter { $0.stage == .ready } }
    var copied: Int { clips.filter { $0.bytes > 0 }.count }
    var allCopied: Bool { !clips.isEmpty && copied == clips.count }
    var totalBytes: Int64 { clips.reduce(0) { $0 + $1.bytes } }
    var complete: Bool { clips.allSatisfy(\.decided) }
    var canAsk: Bool {
        review == .local && uploadBytes > 0 && !reviewIDs.isEmpty &&
        !clips.contains { $0.stage == .staged && $0.problem == nil } &&
        Set(reviewIDs).isSubset(of: readyClips.map(\.id))
    }
    var reviewFinished: Bool {
        !clips.contains { !$0.decided && reviewIDs.contains($0.id) }
    }
    var needsSync: Bool { [.queued,.waiting,.closing].contains(review) }

    init(owner: UUID, source: Source, names: [String]) throws {
        guard (1...20).contains(names.count) else { throw VideoIssue.count }
        self.id = UUID()
        self.owner = owner
        self.source = source
        self.date = Date()
        self.clips = names.enumerated().map { VideoClip(id: $0.offset + 1, name: $0.element) }
    }

    mutating func accept(_ response: VideoReply) throws {
        switch response.stage {
        case .ready:
            let ids = reviewIDs
            guard let notes = response.suggestions, Set(notes.map(\.clip)).count == notes.count
            else { throw VideoIssue.reply }
            hints = try notes.compactMap { note in
                guard note.clip > 0, note.clip <= ids.count,
                      let clip = clips.first(where: { $0.id == ids[note.clip - 1] }) else { throw VideoIssue.reply }
                guard !clip.decided, let info = clip.info else { return nil }
                guard note.range.valid(for: info.duration) else { throw VideoIssue.reply }
                return VideoHint(clip: clip.id, start_ms: note.start_ms, end_ms: note.end_ms, note: note.note)
            }
            review = .ready
        case .waiting: review = .waiting
        case .closed: review = .closed
        case .new: throw VideoIssue.reply
        }
    }
}

enum VideoIssue: LocalizedError {
    case count, incomplete, unsupported, timing, orientation, reply, storage, changed, hdr
    var errorDescription: String? {
        switch self {
        case .count: "Choose 1 to 20 clips per batch."
        case .incomplete: "Copy incomplete. Keep the source and try again."
        case .unsupported: "Choose a playable SDR H.264 or HEVC video with at most one audio track."
        case .timing: "The exported timing or audio didn’t match the source. No copy saved."
        case .orientation: "The export changed the frame size or orientation. No copy saved."
        case .reply: "Couldn’t verify the review. Retry when connected."
        case .storage: "Couldn’t store the video batch. Check free space."
        case .changed: "Choose the matching source file."
        case .hdr: "HDR video isn’t supported in this trial. Choose an SDR recording."
        }
    }
}

// File URLs are generated locally. Never use a provider's suggested name as a path.
struct VideoStore: Sendable {
    let owner: UUID
    let root: URL

    init(root: URL, owner: UUID) throws {
        self.owner = owner
        var folder = root.appendingPathComponent(owner.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try folder.setResourceValues(options)
        self.root = folder
    }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }
    func movie(_ id: UUID, _ clip: VideoClip) -> URL {
        let ext = (clip.name as NSString).pathExtension.lowercased()
        let format = ["mp4","m4v"].contains(ext) ? ext : "mov"
        return folder(id).appendingPathComponent("\(clip.id).\(format)")
    }
    func sheet(_ id: UUID, _ clip: Int) -> URL { folder(id).appendingPathComponent("\(clip).jpg") }
    func proxy(_ id: UUID, _ clip: Int) -> URL { folder(id).appendingPathComponent("\(clip)-proxy.mp4") }
    func packet(_ id: UUID) -> URL { folder(id).appendingPathComponent("previews.json") }
    func receipt(_ id: UUID) -> URL { folder(id).appendingPathComponent("batch.json") }

    func commit(_ batch: VideoBatch) throws {
        guard batch.owner == owner else { throw VideoIssue.storage }
        try FileManager.default.createDirectory(at: folder(batch.id), withIntermediateDirectories: true)
        try JSONEncoder().encode(batch).write(to: receipt(batch.id), options: .atomic)
    }

    func load() throws -> [VideoBatch] {
        var batches = [VideoBatch]()
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: url.lastPathComponent),
                  let data = try? Data(contentsOf: receipt(id)),
                  var batch = try? JSONDecoder().decode(VideoBatch.self, from: data),
                  batch.id == id, batch.owner == owner, (1...20).contains(batch.clips.count),
                  batch.clips.map(\.id) == Array(1...batch.clips.count) else { continue }
            for i in batch.clips.indices where !batch.clips[i].decided && batch.clips[i].stage != .writing {
                let size = Self.size(movie(id, batch.clips[i]))
                if size > 0 && batch.clips[i].stage == .missing && batch.clips[i].problem == nil {
                    // A complete rename can precede a crash before the next receipt.
                    batch.clips[i].bytes = size
                    batch.clips[i].stage = .staged
                } else if size != batch.clips[i].bytes {
                    batch.clips[i].bytes = 0
                    batch.clips[i].stage = .missing
                    batch.clips[i].problem = VideoIssue.incomplete.localizedDescription
                    batch.clips[i].info = nil
                    batch.clips[i].range = nil
                }
            }
            batches.append(batch)
        }
        return batches.sorted { $0.date > $1.date }
    }

    static func size(_ file: URL) -> Int64 {
        Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    // The system may remove a provider URL as soon as its callback returns.
    // The final filename becomes visible only after a complete local copy.
    static func stage(_ input: URL, to destination: URL) throws -> Int64 {
        let files = FileManager.default
        let values = try input.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard input.isFileURL, values.isRegularFile == true, values.isSymbolicLink != true,
              let count = values.fileSize, count > 0 else { throw VideoIssue.incomplete }
        let temp = destination.appendingPathExtension("partial")
        if files.fileExists(atPath: temp.path) { try files.removeItem(at: temp) }
        defer { try? files.removeItem(at: temp) }
        try files.copyItem(at: input, to: temp)
        guard size(temp) == count, size(input) == count else { throw VideoIssue.incomplete }
        if files.fileExists(atPath: destination.path) {
            // The previous local copy failed its recorded size check.
            _ = try files.replaceItemAt(destination, withItemAt: temp)
        } else {
            try files.moveItem(at: temp, to: destination)
        }
        return Int64(count)
    }

    func buildPacket(_ batch: inout VideoBatch) throws {
        struct Preview: Encodable {
            let clip, duration_ms, width, height: Int
            let codec: String
            let fps: Double
            let samples_ms: [Int]
            let jpeg: Data
        }
        struct Packet: Encodable {
            let p_owner, p_batch: UUID
            let p_clips: [Preview]
        }
        guard batch.review == .local, batch.owner == owner else { throw VideoIssue.storage }
        var clips = [Preview]()
        var ids = [Int]()
        for clip in batch.readyClips {
            guard let info = clip.info, !clip.samples.isEmpty,
                  let jpeg = try? Data(contentsOf: sheet(batch.id, clip.id)),
                  jpeg.starts(with: [0xff,0xd8,0xff]), jpeg.count <= 150_000 else { continue }
            ids.append(clip.id)
            clips.append(Preview(clip: ids.count, duration_ms: info.duration, width: info.width, height: info.height,
                                 codec: info.codec, fps: info.fps, samples_ms: clip.samples, jpeg: jpeg))
        }
        batch.packetIDs = ids
        guard !clips.isEmpty else {
            batch.uploadBytes = 0
            try? FileManager.default.removeItem(at: packet(batch.id))
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(Packet(p_owner: owner, p_batch: batch.id, p_clips: clips))
        try data.write(to: packet(batch.id), options: .atomic)
        batch.uploadBytes = data.count
    }
}
