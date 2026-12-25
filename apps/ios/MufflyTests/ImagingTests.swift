import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Muffly

struct ImagingTests {
    @MainActor
    @Test func sampleCardDevelopsThreeScenesAndSkipsThemOnReconnect() async throws {
        let importer = CameraImport(processor: PhotoProcessor(), destination: nil, history: try ImportHistory())
        let first = try await importer.run(source: SimulatedCameraSource()) { _ in }
        #expect(first.reviewed == 5)
        #expect(first.failed == 0)
        #expect(first.picked == 3)
        #expect(first.previews.count == 3)
        #expect(first.rawCount == 1)
        let reconnect = try await importer.run(source: SimulatedCameraSource()) { _ in }
        #expect(reconnect.total == 0)
    }

    @MainActor
    @Test func simulatedPairProducesScoredPreviewsAndFullResolutionJPEGs() async throws {
        let camera = SimulatedCameraSource()
        defer { camera.disconnect() }
        let catalog = try await camera.connect()
        let shots = Shot.unprocessed(catalog.files, excluding: [])
        let pair = try #require(shots.first { $0.original.isRAW })
        let jpeg = try #require(pair.companion)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let processor = PhotoProcessor()
        for file in [pair.original, jpeg] {
            let input = try await camera.download(file, to: directory)
            let analysis = try await processor.analyze(input)
            #expect((-1...1).contains(analysis.score))
            let preview = try #require(CGImageSourceCreateWithData(analysis.thumbnail as CFData, nil))
            let thumbnail = try #require(CGImageSourceCreateImageAtIndex(preview, 0, nil))
            #expect(max(thumbnail.width, thumbnail.height) == 512)

            let output = directory.appendingPathComponent(file.name + "-edited.jpg")
            try await processor.develop(input, to: output)
            let source = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
            #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == 1800)
            #expect(image.height == 1200)
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let exif = try #require(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
            #expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2025:09:06 17:51:00")
            #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        }
    }
}
