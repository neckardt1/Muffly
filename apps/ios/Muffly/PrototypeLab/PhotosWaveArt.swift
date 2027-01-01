import SwiftUI

enum PhotosWaveInk {
    private static func shade(_ dark: Int, _ light: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }

    static let base = shade(0x171615, 0xFBF8F1)
    static let panel = shade(0x24221F, 0xF0EBE0)
    static let well = shade(0x34312D, 0xE6DFD0)
    static let type = shade(0xFFFAF0, 0x201D18)
    static let note = shade(0xC2BDB5, 0x635F57)
    static let focus = shade(0xFFCF5F, 0x855400)
    static let safe = shade(0x85E2B6, 0x006844)
    static let caution = shade(0xFFA079, 0xA33D14)
    static let yellow = Color(red: 1, green: 0.80, blue: 0.33)
    static let black = Color(white: 0.09)
}

/// Four different compositions per bundled synthetic scene, shared by the sheet and loupe.
struct PhotosWavePrint: View {
    let id: Int

    private static let images: [Int: UIImage] = {
        let shots: [(String, CGFloat, CGFloat, CGFloat)] = [
            ("Sailboat", 0, 0, 1), ("Peaks", 0, 0, 1), ("Tuscany", 0, 0, 1),
            ("Peaks", 0.44, 0.61, 0.38), ("Tuscany", 0.41, 0.16, 0.46), ("Sailboat", 0.43, 0.11, 0.49),
            ("Tuscany", 0.04, 0.53, 0.47), ("Sailboat", 0.13, 0.38, 0.43), ("Peaks", 0.11, 0.01, 0.52),
            ("Sailboat", 0.57, 0.54, 0.42), ("Peaks", 0, 0.29, 0.59), ("Tuscany", 0, 0.04, 0.58)
        ]
        var prints: [Int: UIImage] = [:]
        for (offset, shot) in shots.enumerated() {
            guard let image = UIImage(named: shot.0 + ".jpg")?.cgImage else { continue }
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let crop = CGRect(x: w * shot.1, y: h * shot.2, width: w * shot.3, height: h * shot.3)
            if let cg = image.cropping(to: crop) { prints[offset + 1] = UIImage(cgImage: cg) }
        }
        return prints
    }()

    var body: some View {
        PhotosWaveInk.well.overlay {
            if let image = Self.images[id] {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }.clipped()
    }
}

/// A front elevation of the camera in the empty viewfinder. No camera or photo-library access.
struct PhotosWaveCamera: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 360, size.height / 236)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            let pale = Color(red: 0.91, green: 0.90, blue: 0.85)
            let iris = PhotosWaveInk.yellow
            let guide = PhotosWaveInk.note.opacity(0.65)
            let dark = Color(white: 0.10)
            let edge = Color(white: 0.32)
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ c: Color) {
                context.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r), with: .color(c))
            }
            for x: CGFloat in [-1, 1] {
                for y: CGFloat in [-1, 1] {
                    box(x * 168, y * 107 - 11, 1.5, 23, 0, guide)
                    box(x * 157 - 11, y * 118, 23, 1.5, 0, guide)
                }
                box(x * 163, -0.5, 11, 1, 0, guide)
                box(0, x * 110 - 6, 1, 12, 0, guide)
            }
            box(-125, -52, 235, 128, 14, edge)
            box(-123, -50, 231, 124, 12, dark)
            box(-113, -64, 45, 18, 5, edge)
            box(-109, -68, 36, 5, 2, iris)
            box(59, -62, 33, 15, 3, edge)
            for i in 0..<7 { box(62 + 4 * CGFloat(i), -61, 1, 10, 0, dark) }
            var top = Path()
            top.addLines([CGPoint(x: -52, y: -44), CGPoint(x: -36, y: -77), CGPoint(x: 36, y: -77), CGPoint(x: 52, y: -44)])
            context.fill(top, with: .color(pale))
            box(-125, -52, 235, 34, 10, pale)
            box(-125, -31, 235, 15, 0, pale)
            box(-125, -25, 52, 100, 14, Color(white: 0.26))
            box(-119, -20, 41, 90, 10, Color(white: 0.21))
            box(-111, -44, 15, 7, 3, dark)
            box(75, -43, 20, 15, 3, dark)
            box(78, -40, 9, 6, 1, edge)
            box(77, -5, 10, 10, 5, .orange)
            context.translateBy(x: 0, y: 15)
            func disc(_ r: CGFloat, _ color: Color) {
                context.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2)), with: .color(color))
            }
            disc(73, iris); disc(69, .black); disc(67, Color(white: 0.24))
            for i in 0..<96 {
                box(-0.6, -66, 1.2, i.isMultiple(of: 8) ? 8 : 4, 0, i.isMultiple(of: 8) ? pale : dark)
                context.rotate(by: .degrees(3.75))
            }
            disc(56, .black); disc(52, edge); disc(51, dark); disc(45, .black); disc(43, Color(white: 0.18))
            for i in 0..<8 {
                var blade = Path()
                blade.addLines([CGPoint(x: 0, y: -42), CGPoint(x: 29, y: -29), CGPoint(x: -6, y: -17), CGPoint(x: -16, y: -9)])
                context.fill(blade, with: .color(iris.opacity(0.60 + Double(i) * 0.05)))
                context.rotate(by: .degrees(45))
            }
            disc(16, .black)
            box(-9, -11, 8, 8, 4, pale.opacity(0.7))
        }
        .aspectRatio(360 / 236, contentMode: .fit)
        .accessibilityHidden(true)
    }
}
