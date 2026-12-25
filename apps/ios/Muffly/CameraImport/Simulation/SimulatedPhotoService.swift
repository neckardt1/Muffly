import Foundation

/// The sample uses only bundled illustrations, including for optional picks.
@MainActor
final class SimulatedPhotoService: PhotoService {
    let userID = UUID()
    private let choices = [
        PhotoChoice(pick: 0, score: 9, auto: true, job: UUID()),
        PhotoChoice(pick: 2, score: 8, auto: false, job: UUID()),
        PhotoChoice(pick: 1, score: 7, auto: false, job: UUID())
    ]
    private var parent: UUID?
    private var missing: [Int] = []
    private var selecting = false
    private var received = Set<String>()
    private var developing = Set<UUID>()

    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus {
        parent = job
        missing = Array(formats.indices)
        return PhotoStatus(stage: .previews, missing: missing)
    }

    func keep(job: UUID, pick: Int) async throws -> PhotoStatus {
        guard parent == job, let choice = choices.first(where: { $0.pick == pick }) else {
            throw PhotoServiceError.invalidResponse
        }
        return try await status(job: choice.job)
    }

    func status(job: UUID) async throws -> PhotoStatus {
        if job == parent {
            if !missing.isEmpty { return PhotoStatus(stage: .previews, missing: missing) }
            if !selecting {
                selecting = true
                return PhotoStatus(stage: .selecting, detail: "Simulating preview ranking")
            }
            return PhotoStatus(stage: .ranked, choices: choices)
        }
        let prefix = "\(userID)/\(job)/".lowercased()
        let raw = prefix + "raw/0.dng"
        if !received.contains(raw) { return PhotoStatus(stage: .needRaw, pick: 0, raw: raw) }
        if developing.insert(job).inserted {
            return PhotoStatus(stage: .developing, pick: 0, detail: "Simulating the server edit")
        }
        return PhotoStatus(stage: .ready, pick: 0, result: prefix + "result.jpg")
    }

    func uploadPreview(_ data: Data, job: UUID, index: Int) async throws {
        try await Task.sleep(for: .milliseconds(120))
        missing.removeAll { $0 == index }
    }

    func uploadRAW(_ url: URL, path: String) async throws {
        try await Task.sleep(for: .milliseconds(180))
        received.insert(path)
    }

    func download(path: String, to destination: URL) async throws {
        guard let choice = choices.first(where: { path.contains($0.job.uuidString.lowercased()) }),
              let sample = Bundle.main.url(forResource: ["Sailboat", "Peaks", "Tuscany"][choice.pick],
                                           withExtension: "jpg") else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.copyItem(at: sample, to: destination)
    }

    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus {
        PhotoStatus(stage: action == .saved ? .saved : .cancelled)
    }
}
