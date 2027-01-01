import Foundation

struct CameraFile: Codable, Sendable {
    let id: String
    let name: String
    let folder: String
    let byteCount: Int64
    let capturedAt: Date?
    struct Coordinates: Codable, Sendable { let latitude, longitude: Double }
    var coordinates: Coordinates?
    var fingerprint: RAWFingerprint?
    var historyID: String { fingerprint?.id ?? id }

    static let rawExtensions = ["arw", "dng"]
    static let phoneExtensions = ["jpg", "jpeg", "heic", "heif"]
    static let supportedExtensions = rawExtensions + phoneExtensions

    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var isRAW: Bool { Self.rawExtensions.contains(fileExtension) }
    var isPhoneStill: Bool { id.hasPrefix("inbox/") && Self.phoneExtensions.contains(fileExtension) }
    var isSupported: Bool { Self.supportedExtensions.contains(fileExtension) }
}

struct CameraCatalog: Sendable {
    let name: String
    let files: [CameraFile]
}

/// What the source has actually reported before it can deliver a complete catalog.
enum SourceActivity: Equatable, Sendable {
    case authorizing, browsing, opening(String)
    case cataloging(String, percent: Int, items: Int)
    case scanning(files: Int, filename: String?)
}

@MainActor
protocol CameraSource: AnyObject {
    func connect(skippingMetadataFor known: Set<String>) async throws -> CameraCatalog
    func preview(_ file: CameraFile, to directory: URL) async throws -> URL?
    func rawDigest(_ file: CameraFile) async throws -> String
    func download(_ file: CameraFile, to directory: URL) async throws -> URL
    func disconnect()
}

extension CameraSource {
    func connect() async throws -> CameraCatalog { try await connect(skippingMetadataFor: []) }
    func preview(_ file: CameraFile, to directory: URL) async throws -> URL? { nil }
}

protocol PhotoDestination: Sendable {
    func prepare() async throws
    func save(_ image: URL, capturedAt: Date?) async throws
    func save(_ image: URL, shot: Shot) async throws
}

extension PhotoDestination {
    func save(_ image: URL, shot: Shot) async throws {
        try await save(image, capturedAt: shot.date)
    }
}
