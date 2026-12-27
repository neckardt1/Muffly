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
        return CGImageSourceCreateThumbnailAtIndex(source, fromImage ? CGImageSourceGetPrimaryImageIndex(source) : 0, options as CFDictionary)
    }

    enum ProcessingError: LocalizedError {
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

extension PhotoProcessor {
    func validateSupplied(_ url: URL, original: CameraFile) throws {
        guard original.isPhoneStill, let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(bytes) == original.byteCount,
              (try? PhoneStill.format(of: url)) == original.fileExtension else { throw InboxError.incomplete }
    }

    func inboxFile(_ url: URL, batch: UUID) throws -> CameraFile {
        let file = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard file.isRegularFile == true, file.isSymbolicLink != true,
              let size = file.fileSize, (1...52_428_800).contains(size),
              try PhoneStill.format(of: url) == url.pathExtension,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw InboxError.incomplete }
        let info = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil) as? [String: Any]
        var date: Date?
        if let exif = info?[kCGImagePropertyExifDictionary as String] as? [String: Any],
           let stamp = exif["DateTimeOriginal"] as? String {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            let offset = exif["OffsetTimeOriginal"] as? String ?? ""
            format.dateFormat = "yyyy:MM:dd HH:mm:ss" + (offset.isEmpty ? "" : "XXXXX")
            date = format.date(from: stamp + offset)
            if let subsecond = exif["SubsecTimeOriginal"] as? String, subsecond.allSatisfy(\.isNumber) {
                date = date?.addingTimeInterval(Double("0." + subsecond) ?? 0)
            }
        }
        var result = CameraFile(id: "inbox/" + batch.uuidString + "/" + url.lastPathComponent, name: url.lastPathComponent,
                                folder: "Muffly Inbox", byteCount: Int64(size), capturedAt: date)
        if let gps = info?[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           let lat = gps["Latitude"] as? Double, let lon = gps["Longitude"] as? Double,
           let ns = gps["LatitudeRef"] as? String, let ew = gps["LongitudeRef"] as? String,
           ["N","S"].contains(ns), ["E","W"].contains(ew), (0...90).contains(lat), (0...180).contains(lon) {
            result.coordinates = .init(latitude: ns == "S" ? -lat : lat, longitude: ew == "W" ? -lon : lon)
        }
        // Precompute before publishing. A running upload consumer may claim the new
        // batch immediately, without going through the camera's initial copy loop.
        try preview(url).write(to: url.appendingPathExtension("preview"), options: .atomic)
        return result
    }
}
