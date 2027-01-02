#if DEBUG
import Foundation
import ImageIO
import Testing
@testable import Muffly

@Suite(.serialized)
struct BurstQualityTests {
    private let scope = BurstEvidence.Scope(owner: UUID(), batch: UUID(), parent: UUID(),
                                             catalog: UUID(), slot: 0, frame: 7)
    private let inspector = BurstInspector()
    private let processor = PhotoProcessor()

    private func temporary(_ ext: String = "jpg") -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
    }

    @Test func privateEvidenceAndNativeCrop() async throws {
        let original = temporary()
        defer { try? FileManager.default.removeItem(at: original) }
        let jpeg = BurstFixtures.jpeg(BurstFixtures.render(.focus, 0, 0))
        try jpeg.write(to: original)
        let preview = try await processor.preview(original)
        let center = BurstFixtures.point(.focus)
        let response = try await inspector.inspect(original, preview: preview, scope: scope, point: center, detail: .focus)
        let small = try #require(response?.packet(for: scope))
        #expect(small.crop == nil)
        #expect(small.hints.frame == 7)
        #expect(small.hints.source == .raster)
        #expect(small.hints.x == 766 && small.hints.y == 474)
        #expect(small.hints.focus != nil)
        #expect(try JSONEncoder().encode(small.hints).count < 512)
        let detail = try await inspector.inspect(original, preview: preview, scope: scope, point: center, detail: .crop)
        let other = BurstEvidence.Scope(owner: UUID(), batch: scope.batch, parent: scope.parent,
                                         catalog: scope.catalog, slot: 0, frame: 7)
        let stale = BurstEvidence.Scope(owner: scope.owner, batch: scope.batch, parent: scope.parent,
                                         catalog: UUID(), slot: 0, frame: 7)
        #expect(detail?.packet(for: nil) == nil)
        #expect(detail?.packet(for: other) == nil)
        #expect(detail?.packet(for: stale) == nil)
        let crop = try #require(detail?.packet(for: scope)?.crop)
        let src = try #require(CGImageSourceCreateWithData(crop as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 192)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 192)
        #expect(props[kCGImagePropertyGPSDictionary] == nil)
        #expect(props[kCGImagePropertyTIFFDictionary] == nil)
        #expect(try Data(contentsOf: original) == jpeg)
        let edge = try await inspector.inspect(original, preview: preview, scope: scope, point: .zero, detail: .crop)
        #expect(edge?.packet(for: scope)?.crop == nil)
    }

    @Test func comparisonRequiresCurrentMatchedRequests() async throws {
        let file = temporary()
        defer { try? FileManager.default.removeItem(at: file) }
        let second = BurstEvidence.Scope(owner: scope.owner, batch: scope.batch, parent: scope.parent,
                                         catalog: scope.catalog, slot: 1, frame: 9)
        func crop(_ id: BurstEvidence.Scope, _ variant: Int) async throws -> BurstEvidence {
            try BurstFixtures.jpeg(BurstFixtures.render(.portrait, 0, variant), rotate: true).write(to: file)
            let preview = try await processor.preview(file)
            let eye = BurstFixtures.point(.portrait)
            let r = try await inspector.inspect(file, preview: preview, scope: id,
                                                point: CGPoint(x: 1-eye.y, y: eye.x), detail: .crop)
            return try #require(r)
        }
        let a = try await crop(scope, 0)
        let b = try await crop(second, 1)
        let result = try #require(BurstEvidence.comparison([(a, scope), (b, second)]))
        #expect(result.count == 2 && result[0] != result[1])
        #expect(a.packet(for: scope)?.hints.width == 1280)
        #expect(a.packet(for: scope)?.hints.height == 1920)
        #expect(BurstEvidence.comparison([(a, scope), (a, scope)]) == nil)
        #expect(BurstEvidence.comparison([(a, scope), (b, nil)]) == nil)
        #expect(BurstEvidence.comparison([(a, scope), (b, scope)]) == nil)
    }

    @Test func noUpsamplingOrInventedSignal() async throws {
        let file = temporary()
        defer { try? FileManager.default.removeItem(at: file) }
        let blank = BurstFixtures.canvas(192, 192).makeImage()!
        #expect(BurstInspector.focus(blank) == nil)
        try BurstFixtures.jpeg(blank).write(to: file)
        let preview = try await processor.preview(file)
        let r = try await inspector.inspect(file, preview: preview, scope: scope,
                                            point: CGPoint(x: 0.5, y: 0.5), detail: .crop)
        let packet = try #require(r?.packet(for: scope))
        #expect(packet.hints.source == .unknown)
        #expect(packet.hints.focus == nil && packet.crop == nil)
        let invalid = try await inspector.inspect(file, preview: Data(), scope: scope, detail: .focus)
        #expect(invalid == nil)
    }

    @Test func syntheticEmbeddedJPEGOrUnknown() async throws {
        let file = temporary("arw"), companion = temporary()
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: companion)
        }
        let jpeg = BurstFixtures.jpeg(BurstFixtures.render(.focus, 0, 0))
        try jpeg.write(to: companion)
        let preview = try await processor.preview(companion)
        let point = BurstFixtures.point(.focus)
        try BurstFixtures.embedded(jpeg).write(to: file)
        let r = try await inspector.inspect(file, preview: preview, scope: scope, point: point, detail: .crop)
        let p = try #require(r?.packet(for: scope))
        print("Synthetic IFD1", p.hints.source.rawValue, p.hints.width ?? 0, p.hints.height ?? 0, p.hints.focus ?? -1)
        if p.hints.source == .embedded {
            #expect(p.hints.width == 1920 && p.hints.height == 1280)
            // The synthetic primary plane is all zeros. Only the JPEG has an eye.
            #expect(p.crop != nil && p.hints.focus != nil)
        } else {
            #expect(p.hints.source == .unknown && p.crop == nil && p.hints.focus == nil)
        }
        try BurstFixtures.embedded(preview, jpegWidth: 1024, jpegHeight: 683).write(to: file)
        let low = try await inspector.inspect(file, preview: preview, scope: scope, point: point, detail: .crop)
        #expect(low?.packet(for: scope)?.hints.focus == nil)
        #expect(low?.packet(for: scope)?.crop == nil)
        try Data([0,1,2]).write(to: file)
        let missing = try await inspector.inspect(file, preview: preview, scope: scope, point: point, detail: .crop)
        #expect(missing?.packet(for: scope)?.hints.source == .unknown)
        #expect(missing?.packet(for: scope)?.crop == nil)
    }

    // A white square on black is deliberately off-center. Matching dimensions
    // alone cannot show that a rotated point still refers to the same subject.
    @Test func rotatedSyntheticTarget() async throws {
        let chart = BurstFixtures.canvas(1920, 1280)
        chart.setFillColor(gray: 0, alpha: 1)
        chart.fill(CGRect(x: 0, y: 0, width: 1920, height: 1280))
        chart.setFillColor(gray: 1, alpha: 1)
        chart.fill(CGRect(x: 320, y: 800, width: 320, height: 320))
        let jpeg = BurstFixtures.jpeg(try #require(chart.makeImage()))
        func checkTarget(_ bytes: Data, at point: CGPoint) throws {
            let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let box = CGRect(x: point.x * CGFloat(image.width) - 16, y: point.y * CGFloat(image.height) - 16,
                             width: 32, height: 32)
            let sample = try #require(image.cropping(to: box))
            let pixel = BurstFixtures.canvas(1, 1)
            pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let p = try #require(pixel.data).assumingMemoryBound(to: UInt8.self)
            #expect(p[0] > 220 && p[1] > 220 && p[2] > 220)
        }
        for (tag, x, y) in [(1, 0.25, 0.25), (3, 0.75, 0.75), (6, 0.75, 0.25), (8, 0.25, 0.75)] {
            let file = temporary("arw")
            defer { try? FileManager.default.removeItem(at: file) }
            try BurstFixtures.embedded(jpeg, orientation: tag).write(to: file)
            let point = CGPoint(x: x, y: y)
            let preview = try await processor.preview(file)
            let result = try await inspector.inspect(file, preview: preview, scope: scope, point: point, detail: .crop)
            let packet = try #require(result?.packet(for: scope))
            print("Synthetic rotation", tag, packet.hints.source.rawValue, packet.hints.width ?? 0, packet.hints.height ?? 0)
            try checkTarget(preview, at: point)
            let tile = try #require(packet.crop)
            #expect(packet.hints.source == .embedded)
            #expect(packet.hints.width == (tag >= 6 ? 1280 : 1920))
            #expect(packet.hints.height == (tag >= 6 ? 1920 : 1280))
            try checkTarget(tile, at: CGPoint(x: 0.5, y: 0.5))
        }
    }

    @Test func burstSubject() async throws {
        let file = temporary()
        defer { try? FileManager.default.removeItem(at: file) }
        var focus = [Int]()
        for variant in [0, 2] {
            try BurstFixtures.jpeg(BurstFixtures.render(.focus, 1, variant)).write(to: file)
            let preview = try await processor.preview(file)
            let response = try await inspector.inspect(file, preview: preview, scope: scope,
                                                       point: BurstFixtures.point(.focus), detail: .focus)
            focus.append(try #require(response?.packet(for: scope)?.hints.focus))
            let automatic = try await inspector.inspect(file, preview: preview, scope: scope, detail: .focus)
            let packet = try #require(automatic?.packet(for: scope))
            print("Auto", packet.hints.region?.rawValue ?? "unknown", packet.hints.faceQuality ?? -1)
            #expect(packet.crop == nil)
        }
        #expect(focus[0] > focus[1])
    }


    @Test func inventoryBindsTheOriginal() async throws {
        let file = temporary("arw")
        defer { try? FileManager.default.removeItem(at: file) }
        let jpeg = BurstFixtures.jpeg(BurstFixtures.render(.motion, 0, 0))
        try BurstFixtures.embedded(jpeg).write(to: file)
        let raw = CameraFile(id: "private-id", name: file.lastPathComponent, folder: "", byteCount: 0, capturedAt: nil)
        let (bytes, digest) = try RAWFingerprint.read(file, file: raw)
        let frame = CameraInventory.Frame(parent: scope.parent, slot: scope.slot, source: raw.id,
                                          bytes: bytes, sha256: digest,
                                          local: file, curation: .pending, edit: nil, edition: nil, exported: nil)
        let inventory = CameraInventory(owner: scope.owner, batch: scope.batch, expected: 1, frames: [frame])
        let other = CameraInventory(owner: UUID(), batch: scope.batch, expected: 1, frames: [frame])
        let denied = try await inspector.evidence(in: other, scope: scope, processor: processor)
        #expect(denied == nil)
        if (try? await processor.preview(file)) != nil {
            let r = try await inspector.evidence(in: inventory, scope: scope, processor: processor)
            let packet = try #require(r?.packet(for: scope))
            #expect(packet.hints.focus == nil && packet.crop == nil)
            let encoded = String(decoding: try JSONEncoder().encode(packet.hints), as: UTF8.self)
            for privateValue in [file.lastPathComponent, digest, raw.id, scope.owner.uuidString] {
                #expect(!encoded.contains(privateValue))
            }
            let requested = try await inspector.evidence(in: inventory, scope: scope, processor: processor,
                                                          point: BurstFixtures.point(.motion), detail: .crop)
            let p = try #require(requested?.packet(for: scope))
            #expect(p.hints.source == .unknown || p.crop != nil)
        }
        var changed = try Data(contentsOf: file)
        changed[changed.count-1] ^= 1
        try changed.write(to: file)
        let invalid = try await inspector.evidence(in: inventory, scope: scope, processor: processor)
        #expect(invalid == nil)
        #expect(try Data(contentsOf: file) == changed)
    }

    #if !targetEnvironment(simulator)
    @Test func proxyMeasurements() async throws {
        let file = temporary()
        defer { try? FileManager.default.removeItem(at: file) }
        for mode in ["preview", "overview", "scores", "crops"] {
            var times = [Double]()
            var cpu = 0.0
            var bytes = 0, aesthetics = 0, faces = 0, focus = 0
            for kind in BurstFixtures.Kind.allCases {
                for variant in 0...2 {
                    try autoreleasepool {
                        try BurstFixtures.jpeg(BurstFixtures.render(kind, 0, variant)).write(to: file)
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    let usage = clock()
                    let preview = try await processor.preview(file)
                    bytes += preview.count
                    if mode != "preview" {
                        let r = try await inspector.inspect(file, preview: preview, scope: scope,
                                                            point: BurstFixtures.point(kind),
                                                            detail: mode == "crops" ? .crop : mode == "overview" ? .overview : .focus)
                        let packet = try #require(r?.packet(for: scope))
                        bytes += try JSONEncoder().encode(packet.hints).count + (packet.crop?.count ?? 0)
                        if packet.hints.aesthetics != nil { aesthetics += 1 }
                        if packet.hints.faceQuality != nil { faces += 1 }
                        if packet.hints.focus != nil { focus += 1 }
                    }
                    cpu += Double(clock()-usage)/Double(CLOCKS_PER_SEC)
                    times.append(ProcessInfo.processInfo.systemUptime-start)
                }
            }
            var stats = rusage()
            getrusage(RUSAGE_SELF, &stats)
            print("Proxy", mode, times.count, bytes, times.reduce(0,+), times.sorted()[times.count/2],
                  times.max()!, cpu, stats.ru_maxrss, aesthetics, faces, focus)
        }
    }

    @Test func largeSyntheticContainer() async throws {
        let file = temporary("arw")
        defer { try? FileManager.default.removeItem(at: file) }
        try autoreleasepool { try BurstFixtures.large().write(to: file) }
        let center = CGPoint(x: 0.5, y: 0.5)
        guard let preview = try? await processor.preview(file) else {
            print("No ImageIO preview for synthetic 24MP container")
            return
        }
        for mode in [false, true, false, true, false, true] {
            let start = ProcessInfo.processInfo.systemUptime
            let usage = clock()
            let r = try await inspector.inspect(file, preview: preview, scope: scope, point: center, detail: mode ? .crop : .focus)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let cpu = Double(clock()-usage)/Double(CLOCKS_PER_SEC)
            let p = try #require(r?.packet(for: scope))
            var stats = rusage()
            getrusage(RUSAGE_SELF, &stats)
            print("24MP", mode, p.hints.source.rawValue, p.hints.width ?? 0, p.hints.height ?? 0,
                  p.hints.focus ?? -1, p.crop?.count ?? 0, elapsed, cpu, stats.ru_maxrss)
            if p.hints.source == .embedded {
                #expect(p.hints.width == 6000 && p.hints.height == 4000)
                #expect(p.hints.focus != nil)
                #expect((p.crop != nil) == mode)
            } else {
                #expect(p.hints.source == .unknown && p.crop == nil)
            }
        }
    }
    #endif
}
#endif
