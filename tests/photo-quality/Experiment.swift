// Build with the adjacent run script. The grader is the only reader of the key.
import Foundation
import ImageIO
import CoreGraphics

@main
struct Experiment {
    struct RNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    struct Card {
        let image: CGImage
        let hints: BurstEvidence.Hints
        let tile: CGImage
    }

    static func decode(_ bytes: Data) -> CGImage {
        CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(bytes as CFData, nil)!, 0, nil)!
    }

    static func preview(_ file: URL) -> Data {
        let source = CGImageSourceCreateWithURL(file as CFURL, nil)!
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        return BurstFixtures.jpeg(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)!, quality: 0.82)
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard (2...4).contains(args.count), args.count != 4 || args[3] == "strength" else {
            print("experiment directory [seed [strength]]")
            exit(2)
        }
        let dir = URL(fileURLWithPath: args[1])
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var rng = RNG(state: args.count > 2 ? UInt64(args[2])! : UInt64.random(in: 1...UInt64.max))
        let file = dir.appending(path: UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let inspector = BurstInspector(estimator: args.count == 4 ? .edgeStrength : .stepRatio)
        var cards = [[Card]]()
        var key = "seed \(rng.state)\n"
        var previewBytes = 0, hintBytes = 0, cropBytes = 0
        var times = [Double](), cpu = 0.0
        let kinds = BurstFixtures.Kind.allCases
        for i in 0..<(kinds.count*3) {
            let kind = kinds[i/3]
            var row = [Card]()
            for j in 0..<3 {
                let data = autoreleasepool { BurstFixtures.jpeg(BurstFixtures.render(kind, i%3, j)) }
                try data.write(to: file)
                let small = autoreleasepool { preview(file) }
                let scope = BurstEvidence.Scope(owner: UUID(), batch: UUID(), parent: UUID(),
                                                catalog: UUID(), slot: j, frame: i*3+j+1)
                let start = ProcessInfo.processInfo.systemUptime
                let usage = clock()
                let evidence = try await inspector.inspect(file, preview: small, scope: scope,
                                                          point: BurstFixtures.point(kind), detail: .crop)!
                times.append(ProcessInfo.processInfo.systemUptime-start)
                cpu += Double(clock()-usage)/Double(CLOCKS_PER_SEC)
                let packet = evidence.packet(for: scope)!
                previewBytes += small.count
                hintBytes += try JSONEncoder().encode(packet.hints).count
                cropBytes += packet.crop!.count
                row.append(Card(image: decode(small), hints: packet.hints, tile: decode(packet.crop!)))
            }
            cards.append(row)
        }
        var stats = rusage()
        getrusage(RUSAGE_SELF, &stats)
        let hints = cards.flatMap { $0.map(\.hints) }
        print("n", times.count, "preview/hints/crops bytes", previewBytes, hintBytes, cropBytes)
        print("aesthetics/face/focus available", hints.compactMap(\.aesthetics).count,
              hints.compactMap(\.faceQuality).count, hints.compactMap(\.focus).count)
        print("first/sum/median/p95 wall, CPU seconds, process high-water bytes", times[0],
              times.reduce(0,+), times.sorted()[times.count/2], times.sorted()[Int(Double(times.count)*0.95)],
              cpu, stats.ru_maxrss)
        for arm in ["thumb", "scores", "crops"] {
            var text = ""
            let order = cards.indices.shuffled(using: &rng)
            for page in 0..<3 {
                let sheet = BurstFixtures.canvas(192*3, 6*128)
                let tiles = BurstFixtures.canvas(192*3, 6*192)
                for r in 0..<6 {
                    let number = page*6+r
                    let i = order[number]
                    let kind = kinds[i/3]
                    let goal = kind == .portrait ? "smile" : kind == .intentional ? "trail" :
                        kind == .focus ? "eye" : "central detail"
                    let ids = cards[i].indices.shuffled(using: &rng)
                    key += "\(arm) \(number+1) \(kind.rawValue) \(i%3) \(ids.firstIndex(of: 0)!+1)\n"
                    text += "\(number+1) \(goal)"
                    for (col,j) in ids.enumerated() {
                        let card = cards[i][j]
                        sheet.draw(card.image, in: CGRect(x: col*192, y: (5-r)*128, width: 192, height: 128))
                        tiles.draw(card.tile, in: CGRect(x: col*192, y: (5-r)*192, width: 192, height: 192))
                        if arm != "thumb" {
                            func fmt(_ x: Float?) -> String { x.map { String(format: "%.2f", $0) } ?? "-" }
                            let h = card.hints
                            text += "  \(fmt(h.aesthetics))/\(fmt(h.faceQuality))/\(h.focus.map(String.init) ?? "-")"
                        }
                    }
                    text += "\n"
                }
                try BurstFixtures.jpeg(sheet.makeImage()!).write(to: dir.appending(path: "\(arm)\(page).jpg"))
                if arm == "crops" {
                    try BurstFixtures.jpeg(tiles.makeImage()!).write(to: dir.appending(path: "native\(page).jpg"))
                }
            }
            try text.write(to: dir.appending(path: "\(arm).txt"), atomically: true, encoding: .utf8)
        }
        try key.write(to: dir.appending(path: "key.txt"), atomically: true, encoding: .utf8)
    }
}
