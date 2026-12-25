import Foundation

/// Exercises the import screens without an account or a network connection.
/// Only paired with the bundled test card. The "result" is a bundled JPEG.
@MainActor
final class SimulatedPhotoService: PhotoService {
    let userID = UUID()
    private var missing: [Int] = []
    private var rawReceived = false
    private var step = 0

    func begin(job: UUID, formats: [String]) async throws -> PhotoStatus {
        missing = Array(formats.indices)
        rawReceived = false
        step = 0
        return PhotoStatus(stage: .previews, missing: missing)
    }

    func status(job: UUID) async throws -> PhotoStatus {
        let prefix = "\(userID)/\(job)/".lowercased()
        if !missing.isEmpty { return PhotoStatus(stage: .previews, missing: missing) }
        step += 1
        if step == 1 { return PhotoStatus(stage: .selecting, detail: "Simulating preview selection") }
        if !rawReceived { return PhotoStatus(stage: .needRaw, pick: 0, raw: prefix + "raw/0.dng") }
        if step == 3 { return PhotoStatus(stage: .developing, pick: 0, detail: "Simulating the server edit") }
        return PhotoStatus(stage: .ready, pick: 0, result: prefix + "result.jpg")
    }

    func uploadPreview(_ data: Data, job: UUID, index: Int) async throws {
        try await Task.sleep(for: .milliseconds(120))
        missing.removeAll { $0 == index }
    }

    func uploadRAW(_ url: URL, path: String) async throws {
        try await Task.sleep(for: .milliseconds(180))
        rawReceived = true
    }

    func download(path: String, to destination: URL) async throws {
        guard let sample = Bundle.main.url(forResource: "Sailboat", withExtension: "jpg") else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.copyItem(at: sample, to: destination)
    }

    func action(job: UUID, action: PhotoAction) async throws -> PhotoStatus {
        PhotoStatus(stage: action == .saved ? .saved : .cancelled)
    }
}
