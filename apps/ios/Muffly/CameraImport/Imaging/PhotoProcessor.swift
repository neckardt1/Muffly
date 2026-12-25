import CoreImage
import Foundation
import ImageIO
import Vision

/// Serializes expensive decodes off the main actor and reuses one Core Image context.
actor PhotoProcessor: ImageProcessing {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)

    func analyze(_ url: URL) async throws -> PhotoAnalysis {
        try Task.checkCancellation()
        return try autoreleasepool {
            let preview = try previewImage(url)
            let request = VNCalculateImageAestheticsScoresRequest()
            let handler = VNImageRequestHandler(cgImage: preview, orientation: .up)
            let observation: VNImageAestheticsScoresObservation?
            do {
                try handler.perform([request])
                observation = request.results?.first
            } catch {
                // Some Simulator runtimes cannot run the Vision model.
                observation = nil
            }
            try Task.checkCancellation()

            let image = CIImage(cgImage: preview)
            let scale = min(1, 512 / max(image.extent.width, image.extent.height))
            let thumbnail = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let data = context.jpegRepresentation(
                of: thumbnail, colorSpace: colorSpace, options: [quality: 0.82]
            ) else {
                throw ProcessingError.unreadable(url)
            }
            return PhotoAnalysis(
                score: observation.map { Double($0.overallScore) } ?? fallbackScore(preview),
                isUtility: observation?.isUtility ?? false,
                thumbnail: data,
                usedFallback: observation == nil
            )
        }
    }

    func develop(_ url: URL, to destination: URL) async throws {
        try Task.checkCancellation()
        try autoreleasepool {
            let source = try imageSource(url)
            let original: CIImage
            if isRaw(url) {
                // Keep the camera's white balance and Core Image's per-file noise reduction.
                guard let raw = CIRAWFilter(imageURL: url) else { throw ProcessingError.unsupportedRAW(url) }
                if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = true }
                guard let output = raw.outputImage else { throw ProcessingError.unsupportedRAW(url) }
                original = output
            } else {
                guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                    throw ProcessingError.unreadable(url)
                }
                original = image
            }

            // Use Apple's scene-specific color, contrast and shadow adjustments. Keep framing intact.
            let adjustments = original.autoAdjustmentFilters(options: [.enhance: true, .redEye: false])
            let edited = adjustments.reduce(original) { image, filter in
                filter.setValue(image, forKey: kCIInputImageKey)
                return filter.outputImage ?? image
            }
            try Task.checkCancellation()
            try context.writeJPEGRepresentation(
                of: edited.settingProperties(metadata(from: source)), to: destination,
                colorSpace: colorSpace, options: [quality: 0.94]
            )
        }
    }

    private func imageSource(_ url: URL) throws -> CGImageSource {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetCount(source) > 0 else { throw ProcessingError.unreadable(url) }
        return source
    }

    private func isRaw(_ url: URL) -> Bool {
        CameraFile.rawExtensions.contains(url.pathExtension.lowercased())
    }

    private func previewImage(_ url: URL) throws -> CGImage {
        let source = try imageSource(url)
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        // Some cameras include only a tiny EXIF thumbnail. Use a reduced RAW decode
        // when there isn't an embedded preview large enough for scoring.
        if isRaw(url) {
            if let embedded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
               max(embedded.width, embedded.height) >= 512 {
                return embedded
            }
            if let raw = CIRAWFilter(imageURL: url) {
                raw.isDraftModeEnabled = true
                raw.scaleFactor = min(1, 1024 / Float(max(raw.nativeSize.width, raw.nativeSize.height)))
                if let output = raw.outputImage, let preview = context.createCGImage(output, from: output.extent) {
                    return preview
                }
            }
        }
        options[kCGImageSourceCreateThumbnailFromImageAlways] = true
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ProcessingError.unreadable(url)
        }
        return preview
    }

    private func metadata(from source: CGImageSource) -> [String: Any] {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = properties?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        // Pixels are upright. Omit stale dimensions, embedded previews and camera-specific maker notes.
        let exifKeys = [
            kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal,
            kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifExposureTime,
            kCGImagePropertyExifFNumber, kCGImagePropertyExifFocalLength,
            kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifLensModel
        ] as [String]
        let tiffKeys = [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFDateTime] as [String]
        return [
            kCGImagePropertyOrientation as String: 1,
            kCGImagePropertyExifDictionary as String: exif?.filter { exifKeys.contains($0.key) } ?? [:],
            kCGImagePropertyTIFFDictionary as String: tiff?.filter { tiffKeys.contains($0.key) } ?? [:]
        ]
    }

    /// Rank by edge detail and penalize clipped exposure if Vision is unavailable.
    private func fallbackScore(_ preview: CGImage) -> Double {
        let size = 128
        var pixels = [UInt8](repeating: 0, count: size * size)
        pixels.withUnsafeMutableBytes { bytes in
            let image = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            image?.draw(preview, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        var detail = 0
        var clipped = 0
        for index in pixels.indices {
            let value = Int(pixels[index])
            if value < 5 || value > 250 { clipped += 1 }
            if index >= size { detail += abs(value - Int(pixels[index - size])) }
            if index % size != 0 { detail += abs(value - Int(pixels[index - 1])) }
        }
        let count = Double(pixels.count)
        return min(1, Double(detail) / (count * 40)) - Double(clipped) / count
    }

    private enum ProcessingError: LocalizedError {
        case unreadable(URL)
        case unsupportedRAW(URL)

        var errorDescription: String? {
            switch self {
            case .unreadable(let url): "Couldn’t read \(url.lastPathComponent)."
            case .unsupportedRAW(let url): "Core Image couldn’t develop \(url.lastPathComponent)."
            }
        }
    }
}
