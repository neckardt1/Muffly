import CoreImage
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Procedural and deterministic. No Photos access, bundled photos or network.
/// Three distinct designs per condition. All coordinates refer to upright pixels.
enum BurstFixtures {
    enum Kind: String, CaseIterable { case focus, motion, lowLight, landscape, portrait, intentional }

    static let context = CIContext(options: [.cacheIntermediates: false])

    static func jpeg(_ image: CGImage, quality: Double = 0.93, rotate: Bool = false) -> Data {
        let bytes = NSMutableData()
        let dst = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)!
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyOrientation: rotate ? 6 : 1,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Synthetic"]
        ]
        CGImageDestinationAddImage(dst, image, opts as CFDictionary)
        precondition(CGImageDestinationFinalize(dst))
        return bytes as Data
    }

    static func canvas(_ w: Int, _ h: Int) -> CGContext {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    static func render(_ kind: Kind, _ design: Int, _ variant: Int) -> CGImage {
        let ctx = canvas(1920, 1280)
        let subject = canvas(720, 960)
        let tint: [CGFloat] = [0.18, 0.42, 0.61]
        func fill(_ c: CGContext, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) {
            c.setFillColor(red: r, green: g, blue: b, alpha: 1)
        }
        func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            subject.fillEllipse(in: CGRect(x: x - w/2, y: y - h/2, width: w, height: h))
        }
        let night = kind == .lowLight
        fill(ctx, night ? 0.09 : 0.52, night ? 0.13 : 0.74, night ? 0.21 : 0.86)
        ctx.fill(CGRect(x: 0, y: 0, width: 1920, height: 1280))
        fill(ctx, 1, 0.84, 0.58)
        ctx.fillEllipse(in: CGRect(x: 240 + design * 545, y: 930, width: 170, height: 170))
        // A noisy, high-detail skyline can be sharpest when the subject isn't.
        for i in 0..<96 {
            let height = 390 + ((i * 101 + design * 53) % 461)
            fill(ctx, 0.12, tint[design] * 0.7, 0.32)
            ctx.fill(CGRect(x: i * 20, y: 0, width: 20, height: height))
            fill(ctx, 0.95, 0.73, 0.38)
            for y in stride(from: 15, to: height - 8, by: [11, 6, 33][(variant+design)%3]) {
                ctx.fill(CGRect(x: i * 20 + 4, y: y, width: 9, height: 3))
            }
        }
        if kind == .portrait || kind == .focus {
            fill(subject, 0.17, 0.22, tint[design])
            oval(360, 0, 710, 480)
            fill(subject, 0.20, 0.12, 0.10)
            oval(360, 522, 548, 767)
            fill(subject, 0.91, 0.65, 0.48)
            oval(360, 511, 492, 645)
            fill(subject, 0.98, 0.76, 0.58)
            oval(360, 520, 460, 606)
            for x in [CGFloat(262), 458] {
                fill(subject, 0.25, 0.13, 0.08)
                oval(x, 614, 131, 17)
                oval(x, 554, 104, 44)
                fill(subject, 1, 1, 0.94)
                oval(x, 550, 104, 40)
                fill(subject, tint[design], 0.32, 0.28)
                oval(x, 550, 43, 43)
                fill(subject, 0.08, 0.05, 0.07)
                oval(x, 550, 26, 26)
                for i in -8...8 {
                    let h = 11 + i % 3
                    subject.fill(CGRect(x: Int(x) + i*5, y: 570 - i*i/8, width: 2, height: h))
                }
                fill(subject, 1, 1, 1)
                oval(x-7, 558, 8, 8)
            }
            fill(subject, 0.78, 0.45, 0.34)
            oval(360, 460, 50, 94)
            fill(subject, 0.45, 0.18, 0.12)
            oval(343, 423, 16, 8)
            oval(377, 423, 16, 8)
            let smile = kind == .portrait && variant == 0
            fill(subject, 0.53, 0.13, 0.11)
            oval(360, 345, smile ? 200 : 135, smile ? 92 : 19)
            if smile {
                fill(subject, 1, 0.96, 0.91)
                oval(360, 365, 155, 37)
            }
            fill(subject, 0.20, 0.12, 0.10)
            oval(350, 808, 395, 110)
        } else {
            // Beacon or moving train. A trail is part of the intended composition.
            let landscape = kind == .landscape
            fill(subject, night ? 0.31 : 0.92, night ? 0.23 : 0.84, night ? 0.18 : 0.73)
            let body = landscape ? CGRect(x: 220, y: 50, width: 280, height: 640) :
                CGRect(x: 40, y: 250, width: 640, height: 435)
            subject.fill(body)
            fill(subject, 0.81, 0.23, 0.14)
            subject.fill(CGRect(x: body.minX-12, y: body.maxY, width: body.width+24, height: 65))
            for i in -5...5 {
                fill(subject, night ? 0.50 : 0.09, night ? 0.47 : 0.23, 0.31)
                let width = 2 + (i+6) % (design+2)
                subject.fill(CGRect(x: 360+i*(11+design), y: 403, width: width, height: 152))
                subject.fill(CGRect(x: 297, y: 480+i*14, width: 122, height: 2))
            }
            if kind == .intentional && variant == 0 {
                for i in 0..<6 {
                    ctx.setFillColor(red: 1, green: 0.46, blue: 0.14, alpha: 0.78)
                    ctx.fill(CGRect(x: 40, y: 468+i*32, width: 840, height: 10))
                }
            }
        }

        let soft = kind == .portrait || kind == .intentional
        let radius: Double = soft ? [3.5, 0, 1][variant] : [0, 2.4, 5][variant]
        let moving = kind == .motion || kind == .intentional
        let region = CGRect(x: 0, y: 0, width: 720, height: 960)
        var image = CIImage(cgImage: subject.makeImage()!)
        if radius > 0 {
            image = moving ? image.applyingFilter("CIMotionBlur", parameters: [
                kCIInputRadiusKey: radius * 2, kCIInputAngleKey: Double(design) * 0.35
            ]) : image.applyingGaussianBlur(sigma: radius)
        }
        ctx.draw(context.createCGImage(image, from: region)!, in: region.offsetBy(dx: 600, dy: 160))
        if night {
            let noise = canvas(256, 256)
            var state = UInt32(55 + design + variant * 3)
            let p = noise.data!.assumingMemoryBound(to: UInt8.self)
            for i in stride(from: 0, to: noise.bytesPerRow * 256, by: 4) {
                state = 1664525 &* state &+ 1013904223
                p[i] = UInt8(state >> 24)
                p[i+1] = p[i]
                p[i+2] = p[i]
                p[i+3] = 255
            }
            ctx.setAlpha([0.11,0.21,0.29][(variant+design)%3])
            ctx.draw(noise.makeImage()!, in: CGRect(x: 0, y: 0, width: 256, height: 256), byTiling: true)
        }
        return ctx.makeImage()!
    }

    static func point(_ kind: Kind) -> CGPoint {
        if kind == .focus || kind == .portrait { return CGPoint(x: 862.0/1920, y: 570.0/1280) }
        return CGPoint(x: 0.5, y: 0.5)
    }

    /// Synthetic TIFF IFD0 + JPEG IFD1. No real camera files or manufacturer metadata.
    static func embedded(_ jpeg: Data, width: Int = 1920, height: Int = 1280, jpegWidth: Int = 1920, jpegHeight: Int = 1280,
                         orientation: Int? = nil) -> Data {
        var data = Data([73,73,42,0,8,0,0,0])
        func append(_ value: Int, _ length: Int) {
            for shift in 0..<length { data.append(UInt8(truncatingIfNeeded: value >> (8 * shift))) }
        }
        func directory(_ tags: [(Int,Int,Int)], next: Int) {
            append(tags.count, 2)
            for (tag,type,value) in tags {
                append(tag, 2)
                append(type, 2)
                append(1, 4)
                append(value, 4)
            }
            append(next, 4)
        }
        let offset = 512 + jpeg.count
        var primary = [(256,4,width),(257,4,height),(258,3,8),(259,3,1),(262,3,1),(273,4,offset)]
        if let orientation { primary.append((274,3,orientation)) }
        primary += [(277,3,1),(278,4,height),(279,4,width*height),(34665,4,256)]
        directory(primary, next: 8 + 6 + 12 * primary.count)
        directory([(254,4,1),(256,4,jpegWidth),(257,4,jpegHeight),(259,3,6),(262,3,6),
                   (513,4,512),(514,4,jpeg.count)], next: 0)
        data.append(Data(count: 256 - data.count))
        directory([(40962,4,width),(40963,4,height)], next: 0)
        data.append(Data(count: 512 - data.count))
        data.append(jpeg)
        data.append(Data(count: width*height))
        return data
    }

    static func large() -> Data {
        let w = 6000, h = 4000
        let ctx = canvas(w, h)
        ctx.draw(render(.motion, 1, 0), in: CGRect(x: 2040, y: 1360, width: 1920, height: 1280))
        let image = jpeg(ctx.makeImage()!)
        return embedded(image, width: w, height: h, jpegWidth: w, jpegHeight: h)
    }
}
