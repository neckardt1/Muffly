import Foundation

struct CameraFile: Sendable {
    let id: String
    let name: String
    let folder: String
    let byteCount: Int64
    let capturedAt: Date?

    static let rawExtensions = ["arw", "dng"]
    static let supportedExtensions = rawExtensions + ["jpg", "jpeg", "heic", "heif"]

    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var isRAW: Bool { Self.rawExtensions.contains(fileExtension) }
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
    func download(_ file: CameraFile, to directory: URL) async throws -> URL
    func disconnect()
}

extension CameraSource {
    func connect() async throws -> CameraCatalog { try await connect(skippingMetadataFor: []) }
    func preview(_ file: CameraFile, to directory: URL) async throws -> URL? { nil }
}

struct PhotoAnalysis: Sendable {
    let score: Double
    let isUtility: Bool
    let thumbnail: Data
    let usedFallback: Bool
}

protocol ImageProcessing: Sendable {
    func analyze(_ url: URL) async throws -> PhotoAnalysis
    func develop(_ url: URL, to destination: URL) async throws
}

protocol PhotoDestination: Sendable {
    func prepare() async throws
    func save(_ jpeg: URL, capturedAt: Date?) async throws
}
