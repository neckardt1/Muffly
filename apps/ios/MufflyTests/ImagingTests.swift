import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Muffly

struct ImagingTests {
    @MainActor
    @Test func simulatedBurstHasThreeDistinctJPEGPreviewsAndPairedRAWs() async throws {
        let camera = SimulatedCameraSource()
        defer { camera.disconnect() }
        let catalog = try await camera.connect()
        let shots = Shot.unprocessed(catalog.files, excluding: [])
        #expect(Shot.bursts(shots).map(\.count) == [3])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let processor = PhotoProcessor()
        var previews = Set<Data>()
        for shot in shots {
            #expect(shot.original.isRAW)
            let companion = try #require(shot.companion)
            let jpeg = try await camera.download(companion, to: directory)
            try await processor.validateJPEG(jpeg)
            let data = try await processor.preview(jpeg)
            #expect(data.count <= 2 * 1024 * 1024)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(max(image.width, image.height) == 1024)
            previews.insert(data)
        }
        #expect(previews.count == 3)
    }

    @Test func previewRotatesPixelsAndDropsCameraMetadata() async throws {
        let file = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: input) }
        let encoder = try #require(CGImageDestinationCreateWithURL(
            input as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        let metadata: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test camera"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 1.0, kCGImagePropertyGPSLongitudeRef: "E"
            ] as [CFString: Any]
        ]
        CGImageDestinationAddImageFromSource(encoder, source, 0, metadata as CFDictionary)
        try #require(CGImageDestinationFinalize(encoder))
        let original = try #require(CGImageSourceCreateWithURL(input as CFURL, nil))
        let before = try #require(CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any])
        #expect(before[kCGImagePropertyGPSDictionary] != nil)
        #expect(before[kCGImagePropertyTIFFDictionary] != nil)
        #expect(before[kCGImagePropertyExifDictionary] != nil)

        let data = try await PhotoProcessor().preview(input)
        let preview = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let after = try #require(CGImageSourceCopyPropertiesAtIndex(preview, 0, nil) as? [CFString: Any])
        #expect(after[kCGImagePropertyPixelHeight] as? Int == 1024)
        #expect((after[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        #expect(after[kCGImagePropertyTIFFDictionary] == nil)
        #expect(after[kCGImagePropertyIPTCDictionary] == nil)
        let exif = after[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] == nil)
    }

    @Test func rawWithoutEmbeddedPreviewIsNeverDeveloped() async throws {
        let raw = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "dng"))
        let processor = PhotoProcessor()
        await #expect(throws: (any Error).self) { try await processor.preview(raw) }
    }

    @Test func rejectsNonJPEGAndTruncatedDownloads() async throws {
        let processor = PhotoProcessor()
        let result = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: result) }
        try Data("Server unavailable".utf8).write(to: result)
        await #expect(throws: (any Error).self) { try await processor.validateJPEG(result) }
        let file = try #require(Bundle.main.url(forResource: "Sailboat", withExtension: "jpg"))
        try Data(contentsOf: file).dropLast(2).write(to: result)
        await #expect(throws: (any Error).self) { try await processor.validateJPEG(result) }
    }
}
