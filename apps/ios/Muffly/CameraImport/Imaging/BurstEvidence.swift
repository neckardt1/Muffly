#if DEBUG || MUFFLY_EVIDENCE_CANARY
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Lab only. A scope is local and must be rechecked when handing the packet to
/// the authenticated preview channel. Never infer frame numbers from array order.
struct BurstEvidence: Sendable {
    struct Scope: Equatable, Sendable {
        let owner, batch, parent, catalog: UUID
        let slot, frame: Int
    }

    enum Source: String, Encodable { case embedded, raster, unknown }
    enum Region: String, Encodable { case requested, face, salient }

    struct Hints: Encodable, Sendable {
        let frame: Int
        let aesthetics, faceQuality: Float?
        var source: Source = .unknown
        var width, height: Int?
        var region: Region?
        var x, y: Int?
        var focus: Int?
    }

    private let scope: Scope
    private let hints: Hints
    private let patch: Data?

    fileprivate init(_ scope: Scope, _ hints: Hints, _ patch: Data? = nil) {
        self.scope = scope
        self.hints = hints
        self.patch = patch
    }

    func packet(for active: Scope?) -> (hints: Hints, crop: Data?)? {
        guard active == scope else { return nil }
        return (hints, patch)
    }

    /// Preserve the agent's order. Points are supplied separately on each
    /// upright preview so the agent can follow a moving subject. The caller
    /// must re-resolve the occurrence mapping from the active preview catalog.
    static func comparison(_ items: [(evidence: Self, active: Scope?)]) -> [Data]? {
        guard matched(items) else { return nil }
        let crops = items.compactMap { $0.evidence.packet(for: $0.active)?.crop }
        return crops.count == items.count ? crops : nil
    }

    static func matched(_ items: [(evidence: Self, active: Scope?)]) -> Bool {
        guard (2...6).contains(items.count), let first = items.first?.evidence else { return false }
        var frames = Set<Int>()
        var slots = [UUID: Set<Int>]()
        for (item, active) in items {
            let id = item.scope
            guard id.owner == first.scope.owner, id.batch == first.scope.batch,
                  id.catalog == first.scope.catalog, frames.insert(id.frame).inserted,
                  slots[id.parent, default: []].insert(id.slot).inserted,
                  item.hints.source == first.hints.source, item.hints.region == .requested,
                  item.hints.width == first.hints.width, item.hints.height == first.hints.height,
                  item.packet(for: active) != nil else { return false }
        }
        return true
    }
}

/// One image at a time off the main actor. No file writes, network or decisions.
/// Use the existing upright stripped preview for Vision. A requested point is
/// normalized, top-left, and identifies the same subject in each contender.
actor BurstInspector {
    static let side = 192

    // Retain the first trial's step ratio only for reproducibility.
    enum Estimator { case stepRatio, edgeStrength }
    private let estimator: Estimator
    init(estimator: Estimator = .edgeStrength) { self.estimator = estimator }

    enum Detail { case overview, focus, crop }

    #if os(iOS)
    // Cache only the exact upright preview and its proof, never trust a
    // cached RAW digest. Keep the bytes private to this inspector and bounded.
    struct Identity: Equatable, Sendable {
        private let device, inode, size, changed, nanos: UInt64
        init?(_ url: URL) {
            var info = stat()
            guard url.withUnsafeFileSystemRepresentation({ p in p.map { lstat($0, &info) } }) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            size = UInt64(info.st_size)
            changed = UInt64(truncatingIfNeeded: info.st_ctimespec.tv_sec)
            nanos = UInt64(truncatingIfNeeded: info.st_ctimespec.tv_nsec)
        }
    }
    private struct Cached {
        let owner, batch: UUID
        let identity: Identity
        let raw, proof: String
        let preview: Data
    }
    private var previews = [URL: Cached]()
    private(set) var previewHits = 0

    /// Resolve through the current account's inventory, never a requester-provided
    /// path. Missing or changed bytes stay on hold in the existing journal.
    func evidence(in inventory: CameraInventory, scope: BurstEvidence.Scope, processor: PhotoProcessor,
                  point: CGPoint? = nil, detail: Detail = .overview,
                  expectedPreview: String? = nil) async throws -> BurstEvidence? {
        guard inventory.owner == scope.owner, inventory.batch == scope.batch else { return nil }
        let matches = inventory.frames.filter { $0.parent == scope.parent && $0.slot == scope.slot }
        guard matches.count == 1, let frame = matches.first, let url = frame.local,
              let digest = frame.sha256, frame.curation == .pending,
              CameraFile.rawExtensions.contains(url.pathExtension.lowercased()),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...RawParts.maximum).contains(size) else { return nil }
        let file = CameraFile(id: frame.source, name: url.lastPathComponent, folder: "",
                              byteCount: Int64(size), capturedAt: nil)
        guard let identity = Identity(url),
              try RAWFingerprint.read(url, file: file).sha256 == digest else { return nil }
        let preview: Data
        if let entry = previews[url], entry.owner == scope.owner, entry.batch == scope.batch,
           entry.identity == identity, entry.raw == digest, entry.proof == expectedPreview {
            preview = entry.preview
            previewHits += 1
        } else {
            previews[url] = nil
            guard let data = try? await processor.preview(url), data.count <= 2 * 1024 * 1024,
                  Identity(url) == identity else {
                try Task.checkCancellation()
                return nil
            }
            if let expectedPreview {
                let proof = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard proof == expectedPreview else { return nil }
                if previews.values.reduce(data.count, { $0 + $1.preview.count }) > 6 * 1024 * 1024 {
                    previews.removeAll()
                }
                previews[url] = Cached(owner: scope.owner, batch: scope.batch, identity: identity,
                                       raw: digest, proof: proof, preview: data)
            }
            preview = data
        }
        return try inspect(url, preview: preview, scope: scope, point: point, detail: detail)
    }
    #endif

    func inspect(_ original: URL, preview: Data, scope: BurstEvidence.Scope,
                 point: CGPoint? = nil, detail: Detail) throws -> BurstEvidence? {
        try autoreleasepool {
            try measure(original, preview: preview, scope: scope, point: point, detail: detail)
        }
    }

    private func measure(_ original: URL, preview: Data, scope: BurstEvidence.Scope,
                         point: CGPoint?, detail: Detail) throws -> BurstEvidence? {
        try Task.checkCancellation()
        guard scope.slot >= 0, scope.frame > 0, preview.count <= 2 * 1024 * 1024,
              let src = CGImageSourceCreateWithData(preview as CFData, nil),
              CGImageSourceGetType(src) as String? == UTType.jpeg.identifier,
              let (w, h) = Self.size(src, index: 0), max(w, h) <= 1024,
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }

        let handler = VNImageRequestHandler(cgImage: image)
        let aesthetics = VNCalculateImageAestheticsScoresRequest()
        let faces = VNDetectFaceCaptureQualityRequest()
        try? handler.perform([aesthetics])
        try Task.checkCancellation()
        try? handler.perform([faces])
        try Task.checkCancellation()
        let observations = faces.results ?? []
        let face = observations.count == 1 ? observations.first : nil
        var hints = BurstEvidence.Hints(frame: scope.frame, aesthetics: aesthetics.results?.first?.overallScore,
                                        faceQuality: face?.faceCaptureQuality)
        guard detail != .overview else { return BurstEvidence(scope, hints) }
        let center: CGPoint
        let region: BurstEvidence.Region
        if let point {
            center = point
            region = .requested
        } else if let box = face?.boundingBox {
            // Upper face, in upright pixels. Never compare two different people by score.
            center = CGPoint(x: box.midX, y: 1 - box.minY - 0.63 * box.height)
            region = .face
        } else {
            guard observations.isEmpty else { return BurstEvidence(scope, hints) }
            let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
            try? handler.perform([saliency])
            guard let objects = saliency.results?.first?.salientObjects, objects.count == 1,
                  let box = objects.first?.boundingBox else { return BurstEvidence(scope, hints) }
            center = CGPoint(x: box.midX, y: 1 - box.midY)
            region = .salient
        }
        try Task.checkCancellation()
        guard (0...1).contains(center.x), (0...1).contains(center.y),
              let (native, source) = Self.nativeImage(original),
              abs(Double(native.width) * Double(h) / (Double(native.height) * Double(w)) - 1) < 0.01
        else { return BurstEvidence(scope, hints) }
        let side = Self.side
        let x = Int((center.x * CGFloat(native.width)).nextUp) - side / 2
        let y = Int((center.y * CGFloat(native.height)).nextUp) - side / 2
        hints.source = source
        hints.width = native.width
        hints.height = native.height
        // A clipped square changes the comparison. Ask for a new point instead.
        guard x >= 0, y >= 0, x + side <= native.width, y + side <= native.height,
              let tile = native.cropping(to: CGRect(x: x, y: y, width: side, height: side))
        else { return BurstEvidence(scope, hints) }
        hints.region = region
        hints.x = x
        hints.y = y
        hints.focus = Self.focus(tile, estimator: estimator)
        try Task.checkCancellation()
        return BurstEvidence(scope, hints, detail == .crop && region == .requested ? Self.jpeg(tile) : nil)
    }

    private static func size(_ source: CGImageSource, index: Int, allowEXIF: Bool = false) -> (Int, Int)? {
        guard index < CGImageSourceGetCount(source),
              let p = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        else { return nil }
        // Some ARW containers report only the original's EXIF dimensions.
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let useEXIF = allowEXIF && p[kCGImagePropertyPixelWidth] == nil && p[kCGImagePropertyPixelHeight] == nil
        guard let w = (useEXIF ? exif?[kCGImagePropertyExifPixelXDimension] : p[kCGImagePropertyPixelWidth]) as? Int,
              let h = (useEXIF ? exif?[kCGImagePropertyExifPixelYDimension] : p[kCGImagePropertyPixelHeight]) as? Int,
              (1...12_000).contains(w), (1...12_000).contains(h) else { return nil }
        return (w, h)
    }

    private static func nativeImage(_ url: URL) -> (CGImage, BurstEvidence.Source)? {
        guard url.isFileURL,
              let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(src) as String? else { return nil }
        let raster = [UTType.jpeg, .heic, .heif].contains { $0.identifier == type }
        let raw = ["arw", "dng"].contains(url.pathExtension.lowercased())
        guard (raw ? UTType(type)?.conforms(to: .rawImage) == true : raster) else { return nil }
        let index = raster ? CGImageSourceGetPrimaryImageIndex(src) : 0
        guard let (w, h) = size(src, index: index, allowEXIF: raw), max(w, h) >= 1600,
              min(w, h) >= 800, w * h <= 36_000_000 else { return nil }
        // No RAW development or upsampling. Ask ImageIO only for the embedded
        // preview, then verify the actual upright pixel dimensions against the source.
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: raster,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h)
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, index, opts as CFDictionary),
              min(w, h) == min(image.width, image.height),
              max(w, h) == max(image.width, image.height),
              CGImageSourceGetStatus(src) == .statusComplete else { return nil }
        return (image, raster ? .raster : .embedded)
    }

    private static func jpeg(_ tile: CGImage) -> Data? {
        guard let rgb = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        rgb.draw(tile, in: CGRect(x: 0, y: 0, width: side, height: side))
        let data = NSMutableData()
        guard let image = rgb.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest), data.length <= 64 * 1024 else { return nil }
        return data as Data
    }

    // Estimate the strength of edges in the same subject at the same scale. Filter
    // noise using the median diagonal difference. Low support means unknown.
    // Neither value is calibrated or comparable between different scenes.
    static func focus(_ tile: CGImage, estimator: Estimator = .edgeStrength) -> Int? {
        guard tile.width == side, tile.height == side,
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
              let data = ctx.data else { return nil }
        ctx.draw(tile, in: CGRect(x: 0, y: 0, width: side, height: side))
        let p = data.assumingMemoryBound(to: UInt8.self)
        var histogram = [Int](repeating: 0, count: 511)
        for y in stride(from: 0, to: side, by: 2) {
            for x in stride(from: 0, to: side, by: 2) {
                let i = y * side + x
                let a = Int(p[i]) - Int(p[i + 1])
                let b = Int(p[i + side]) - Int(p[i + side + 1])
                histogram[abs(a - b)] += 1
            }
        }
        var n = 0, noise = 0
        for (i, count) in histogram.enumerated() {
            n += count
            if n >= side * side / 8 { noise = i; break }
        }
        let threshold = max(24, 5 * noise)
        var edges = 0, numerator = 0, denominator = 0
        for y in 4..<(side - 4) {
            for x in 4..<(side - 4) {
                let i = y * side + x
                for d in [1, side] {
                    let across = d == 1 ? side : 1
                    func sample(_ k: Int) -> Int {
                        let j = i + k * d
                        return (Int(p[j - across]) + Int(p[j]) + Int(p[j + across])) / 3
                    }
                    switch estimator {
                    case .stepRatio:
                        let outer = sample(4) - sample(-4)
                        guard abs(outer) >= threshold else { continue }
                        let inner = sample(1) - sample(-1)
                        guard inner * outer > 0, abs(inner) <= abs(outer) + noise else { continue }
                        numerator += min(abs(inner), abs(outer))
                        denominator += abs(outer)
                    case .edgeStrength:
                        // Repeated textures can reverse the wider step. Instead
                        // weight the strongest local transitions by contrast.
                        let step = abs(sample(1) - sample(-1))
                        guard step >= max(12, noise * 4),
                              step > abs(sample(0) - sample(-2)),
                              step >= abs(sample(2) - sample(0)) else { continue }
                        numerator += step * step
                        denominator += step * 255
                    }
                    edges += 1
                }
            }
        }
        return edges >= 80 ? (1000 * numerator / denominator) : nil
    }
}
#endif
