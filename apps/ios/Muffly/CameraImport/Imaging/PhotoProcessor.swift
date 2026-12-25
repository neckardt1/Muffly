import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Keep ImageIO work off the main actor. Only the server develops a RAW.
actor PhotoProcessor {
    func preview(_ url: URL, requireDetail: Bool = false) throws -> Data {
        try Task.checkCancellation()
        return try autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  let type = CGImageSourceGetType(source) as String?,
                  CGImageSourceGetCount(source) > 0 else { throw ProcessingError.unreadable(url) }

            // Only raster companions and camera-provided previews may be decoded from
            // the full image. For a RAW, ImageIO must find an embedded thumbnail.
            let raster = [UTType.jpeg, .heic, .heif].contains { $0.identifier == type }
            guard let image = thumbnail(source, fromImage: raster) else {
                throw raster ? ProcessingError.unreadable(url) : ProcessingError.missingPreview(url)
            }
            if requireDetail && (max(image.width, image.height) < 512 || min(image.width, image.height) < 256) {
                throw ProcessingError.missingPreview(url)
            }
            try Task.checkCancellation()

            // Encode just the upright pixels. Never copy the camera's EXIF, GPS or IPTC.
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                bytes, UTType.jpeg.identifier as CFString, 1, nil
            ) else { throw ProcessingError.encoding(url) }
            let settings = [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary
            CGImageDestinationAddImage(destination, image, settings)
            guard CGImageDestinationFinalize(destination), bytes.length <= 2 * 1024 * 1024 else {
                throw ProcessingError.encoding(url)
            }
            return bytes as Data
        }
    }

    func validateJPEG(_ url: URL) async throws {
        try Task.checkCancellation()
        try autoreleasepool {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            // ImageIO can still decode a partially downloaded JPEG with missing rows.
            guard data.suffix(2) == Data([0xff, 0xd9]),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  CGImageSourceGetStatus(source) == .statusComplete,
                  thumbnail(source, fromImage: true) != nil else { throw ProcessingError.invalidResult }
        }
    }

    private func thumbnail(_ source: CGImageSource, fromImage: Bool) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: fromImage,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private enum ProcessingError: LocalizedError {
        case unreadable(URL), missingPreview(URL), encoding(URL), invalidResult

        var errorDescription: String? {
            switch self {
            case .unreadable(let url): "Couldn’t read \(url.lastPathComponent)."
            case .missingPreview(let url): "No embedded preview for \(url.lastPathComponent). Include its matching JPEG."
            case .encoding(let url): "Couldn’t make a small JPEG preview for \(url.lastPathComponent)."
            case .invalidResult: "The returned JPEG is damaged or incomplete. Retry the download."
            }
        }
    }
}
