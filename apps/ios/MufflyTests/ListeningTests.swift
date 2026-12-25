import Foundation
import Testing
@testable import Muffly

struct ListeningTests {
    @Test func segmentBoundariesAndStorageScope() throws {
        let owner = UUID()
        let slug = "audio-" + UUID().uuidString.lowercased()
        let prefix = owner.uuidString.lowercased() + "/" + slug + "/"
        var book = Book(slug: slug, title: "Fixture", owner_id: owner, parts: 2, mime: "audio/mpeg")
        #expect(try book.paths(0) == [prefix + "0", prefix + "1"])
        let key = prefix + String(repeating: "a", count: 64)
        let part = Book.Segment(title: "Part", seconds: 3600, paths: [key])
        book.edition = Book.Edition(status: "ready", segments: [part, part, part])
        #expect(book.locate(3599) == 0)
        #expect(book.locate(3600) == 1)
        #expect(book.start(2) == 7200)
        #expect(book.offlineRange(from: 0) == 0..<2)
        #expect(book.offlineRange(from: 3650) == 1..<3)
        #expect(try book.paths(1) == [key])
        book.edition = Book.Edition(status: "ready", segments: [.init(title: "Other", seconds: 12, paths: ["../other"])])
        #expect(throws: URLError.self) { try book.paths(0) }
    }

    @Test func delayedAcknowledgementKeepsNewerSeeks() throws {
        let owner = UUID()
        var log = ListeningLog()
        let date = Date()
        log.record(owner, seconds: 100, played: true, date: date)
        let sent = log.pending
        log.record(owner, seconds: 60, played: false, date: date)
        log = try JSONDecoder().decode(ListeningLog.self, from: JSONEncoder().encode(log))
        log.acknowledge(sent, with: sent)
        #expect(log.pending.count == 1)
        #expect(log.pending.first?.played == false)
        #expect(log.moments.map(\.seconds) == [60, 100])
    }
}
