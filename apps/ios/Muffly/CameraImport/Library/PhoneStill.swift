import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PhoneStill {
    enum Failure: LocalizedError {
        case unsupported, incomplete, tooLarge
        var errorDescription: String? {
            switch self {
            case .unsupported: "Choose JPEG or HEIC/HEIF stills. Live Photos, movies and RAW are unsupported."
            case .incomplete: "A photo couldn’t be read in full. Check its download and try again."
            case .tooLarge: "Choose stills up to 50 MiB each."
            }
        }
    }

    private static let formats = [UTType.jpeg.identifier: "jpg", UTType.heic.identifier: "heic",
                                  UTType.heif.identifier: "heif"]

    // Request a supplied file representation, never a UIImage or a conversion of another format.
    static func typeIdentifier(for provider: NSItemProvider) throws -> String {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard !types.contains(where: { $0.conforms(to: .livePhoto) || $0.conforms(to: .movie) || $0.conforms(to: .rawImage) }),
              let image = types.first(where: { $0.conforms(to: .image) && $0 != .image }) ??
                types.first(where: { $0 == .image }),
              formats[image.identifier] != nil || image == .image || image.identifier == "public.heif-standard"
        else { throw Failure.unsupported }
        return image.identifier
    }

    // The provider removes temporary as soon as its callback returns. Copy synchronously
    // inside that callback, preserving the supplied bytes, including any HDR or depth data.
    static func copy(_ temporary: URL, into directory: URL, index: Int) throws -> URL {
        guard temporary.isFileURL else { throw Failure.incomplete }
        let info = try temporary.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > 0, index >= 0 else { throw Failure.incomplete }
        guard size <= 50 * 1024 * 1024 else { throw Failure.tooLarge }
        let ext = try format(of: temporary)
        let file = directory.appendingPathComponent(String(format: "%04d", index) + "." + ext)
        try FileManager.default.copyItem(at: temporary, to: file)
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { throw Failure.incomplete }
        return file
    }

    static func format(of url: URL) throws -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) as String?, let ext = formats[type] else {
            throw Failure.unsupported
        }
        if ext == "jpg" {
            // ImageIO may decode a truncated JPEG and silently fill its missing rows.
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.suffix(2) == Data([0xff, 0xd9]) else { throw Failure.incomplete }
        }
        // HEIF can contain auxiliary images. Check the primary still, not a fixed item count.
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 128]
        guard primary < CGImageSourceGetCount(source),
              CGImageSourceCreateThumbnailAtIndex(source, primary, options as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, primary) == .statusComplete,
              CGImageSourceGetStatus(source) == .statusComplete else { throw Failure.incomplete }
        return ext
    }
}
