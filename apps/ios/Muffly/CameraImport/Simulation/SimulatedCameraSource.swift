import Foundation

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

// One three-shot burst. Each illustration has its own preview and uses the
// same bundled synthetic Bayer RAW to exercise the finalist transfer.
private actor SampleCard {
    private var images: [String: URL] = [:]

    func catalog() throws -> CameraCatalog {
        let bundle = Bundle.main
        guard let raw = bundle.url(forResource: "Sailboat", withExtension: "dng") else {
            throw CocoaError(.fileNoSuchFile)
        }
        var files: [CameraFile] = []
        for (index, scene) in ["Sailboat", "Peaks", "Tuscany"].enumerated() {
            try Task.checkCancellation()
            guard let jpeg = bundle.url(forResource: scene, withExtension: "jpg") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let base = String(format: "DSC%05d", index + 1)
            for url in [raw, jpeg] {
                let name = base + "." + url.pathExtension.uppercased()
                let id = "simulation-burst-\(name)"
                images[id] = url
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                files.append(CameraFile(
                    id: id, name: name, folder: "DCIM/100MSDCF",
                    byteCount: Int64(size), capturedAt: Date(timeIntervalSince1970: 1_757_181_060)
                ))
            }
        }
        return CameraCatalog(name: "Simulated Sony α7C", files: files)
    }

    func copy(_ file: CameraFile, to directory: URL) throws -> URL {
        try Task.checkCancellation()
        guard let source = images[file.id] else { throw CocoaError(.fileNoSuchFile) }
        let url = directory.appendingPathComponent(file.name)
        try FileManager.default.copyItem(at: source, to: url)
        return url
    }
}
