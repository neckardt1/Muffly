import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class SimulatedCameraSource: CameraSource {
    private var card = SampleCard()

    func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
        try await card.catalog()
    }

    func download(_ file: CameraFile, to directory: URL) async throws -> URL {
        try await card.copy(file, to: directory)
    }

    func disconnect() {
        card = SampleCard()
    }
}

// Keep JPEG decoding and disk I/O off the main actor. The first exposure
// includes a synthetic Bayer RAW. The other two scenes simulate short bursts.
private actor SampleCard {
    private var images: [String: Data] = [:]

    func catalog() throws -> CameraCatalog {
        let bundle = Bundle.main

        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"

        var files: [CameraFile] = []
        func add(_ name: String, _ data: Data, _ date: Date) {
            let id = "simulation-\(name)"
            images[id] = data
            files.append(CameraFile(
                id: id, name: name, folder: "DCIM/100MSDCF",
                byteCount: Int64(data.count), capturedAt: date
            ))
        }

        var number = 1
        for scene in ["Sailboat", "Peaks", "Tuscany"] {
            try Task.checkCancellation()
            guard let url = bundle.url(forResource: scene, withExtension: "jpg") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let data = try Data(contentsOf: url)
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
                  let stamp = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
                  let date = format.date(from: stamp) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let base = String(format: "DSC%05d", number)
            add(base + ".JPG", data, date)
            number += 1
            if scene == "Sailboat" {
                guard let raw = bundle.url(forResource: scene, withExtension: "dng") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                add(base + ".DNG", try Data(contentsOf: raw), date)
            } else {
                let next = date.addingTimeInterval(1)
                let crop = try reframed(source, timestamp: format.string(from: next))
                add(String(format: "DSC%05d.JPG", number), crop, next)
                number += 1
            }
        }
        return CameraCatalog(name: "Simulated Sony α7C", files: files)
    }

    func copy(_ file: CameraFile, to directory: URL) throws -> URL {
        try Task.checkCancellation()
        guard let data = images[file.id] else { throw CocoaError(.fileNoSuchFile) }
        let url = directory.appendingPathComponent(file.name)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func reframed(_ source: CGImageSource, timestamp: String) throws -> Data {
        let bytes = NSMutableData()
        guard let original = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let crop = original.cropping(to: CGRect(x: 120, y: 100, width: 1560, height: 1040)),
              let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.93,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: timestamp]
        ]
        CGImageDestinationAddImage(destination, crop, metadata as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }
}
