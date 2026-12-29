import Foundation
import Testing
@testable import Muffly

struct ListeningTests {
    @Test @MainActor func carPlaySceneIsInBuiltApp() throws {
        let manifest = try #require(Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any])
        #expect(manifest["UIApplicationSupportsMultipleScenes"] as? Bool == true)
        let configurations = try #require(manifest["UISceneConfigurations"] as? [String: [[String: Any]]])
        let roles = try #require(configurations["CPTemplateApplicationSceneSessionRoleApplication"])
        #expect(roles.count == 1)
        let scene = try #require(roles.first)
        #expect(scene["UISceneClassName"] as? String == "CPTemplateApplicationScene")
        #expect(scene["UISceneConfigurationName"] as? String == "Audiobooks")
        let delegate = try #require(scene["UISceneDelegateClassName"] as? String)
        #expect(delegate == NSStringFromClass(CarPlayScene.self))
        #expect(NSClassFromString(delegate) == CarPlayScene.self)
    }

    @Test @MainActor func carAndPhoneShareOnePrivateLibrary() async throws {
        let me = UUID(), peer = UUID()
        let account = PhotoAccount(service: "MufflyTests.\(me)") { request in
            let body = """
            {"user":{"id":"\(me)","email":"reader@example.invalid"},"access_token":"fixture",
             "refresh_token":"fixture","expires_at":\(Date.now.timeIntervalSince1970 + 3600)}
            """
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let session = ListeningSession()
        #expect(session.library(account) == nil)
        try await account.signIn(email: "reader@example.invalid", password: "fixture")
        let root = URL.applicationSupportDirectory.appending(path: "Listening/" + me.uuidString.lowercased())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func book(_ title: String) -> Book {
            Book(slug: "audio-\(UUID())", title: title, owner_id: peer, parts: 1, mime: "audio/mpeg")
        }
        let shared = book("Shared"), other = book("Other")
        var queued = book("Pending")
        queued.edition = .init(status: "ready", segments: [])
        try JSONEncoder().encode([other, queued, shared]).write(to: root.appending(path: "library.json"))
        var log = ListeningLog()
        log.record(peer, seconds: 100, played: true)
        try JSONEncoder().encode(log).write(to: root.appending(path: other.slug + ".json"))
        let phone = try #require(session.listen(account))
        let car = try #require(session.listen(account))
        #expect(phone === car)
        #expect(!car.wantsPlayback)
        phone.shelf.record(shared, seconds: 20, played: true)
        let rows = CarPlayLibrary(shelf: car.shelf, player: car, limit: 8)
        #expect(rows.recent.map(\.title) == ["Shared"])
        #expect(rows.library.map(\.title) == ["Other", "Pending"])
        #expect(rows.library.last?.enabled == false)
        #expect(CarPlayLibrary(shelf: car.shelf, player: car, limit: 1).library.isEmpty)
        try await account.signOut()
        session.discardInactive()
        #expect(session.player == nil)
        #expect(CarPlayLibrary(shelf: car.shelf, player: car, limit: 8).recent.isEmpty)
    }

    @Test func explicitRatesOnly() {
        var rates = ListeningRates(choices: [:], fallback: 115)
        #expect(rates.speed("A") == 115)
        rates.choices["A"] = 120
        #expect(rates.speed("B") == 120)
        rates.choices["C"] = 155
        #expect(rates.speed("B") == 140)
        #expect(rates.speed("A") == 120)
    }

    @Test func continueOnlyMyPlayback() {
        let me = UUID(), peer = UUID()
        var log = ListeningLog()
        var book = Book(slug: "fixture", title: "Fixture", owner_id: peer, parts: 1, mime: "audio/mpeg")
        let segments = [Book.Segment(title: "Start", seconds: 600, paths: [])]
        book.edition = .init(status: "complete", segments: segments)
        log.record(peer, seconds: 300, played: true)
        log.record(me, seconds: 100, played: false)
        #expect(log.progress(book, owner: me, speed: 150).recent == nil)
        log.record(me, seconds: 150, played: true)
        let status = log.progress(book, owner: me, speed: 150)
        #expect(status.text == "25% · 5:00 left at 1.50×")
        #expect(status.recent != nil)
        book.edition = .init(status: "ready", segments: segments)
        #expect(log.progress(book, owner: me, speed: 150).text.contains("5:00 ready"))
        book.edition?.estimated_seconds = 5550
        #expect(log.progress(book, owner: me, speed: 150).text == "≈1h 0m left in book at 1.50× · 5:00 ready")
        #expect(log.progress(book, owner: me, speed: 150, current: 600).recent != nil)
    }

    @Test func frontierAndOfflineAheadAreDistinct() {
        var book = Book(slug: "fixture", title: "Fixture", owner_id: UUID(), parts: 1, mime: "audio/mpeg")
        let segments = [100.0, 200, 300].map { Book.Segment(title: "Chapter", seconds: $0, paths: []) }
        book.edition = .init(status: "ready", segments: segments)
        #expect(book.atNarrationFrontier(600))
        #expect(!book.atNarrationFrontier(599))
        #expect(book.offlineAhead(at: 60) { $0 != 1 } == 40)
        #expect(book.offlineAhead(at: 110) { $0 != 1 } == 0)
        #expect(book.offlineAhead(at: 310) { _ in true } == 290)
        let extended = segments + [.init(title: "Next", seconds: 30, paths: [])]
        book.edition = .init(status: "ready", segments: extended)
        #expect(!book.atNarrationFrontier(600))
        book.edition = .init(status: "complete", segments: extended)
        #expect(!book.atNarrationFrontier(630))
    }

    @Test func catchUpUsesLatestPositionNotFurthest() {
        let me = UUID(), peer = UUID()
        var log = ListeningLog()
        log.record(peer, seconds: 90, played: true)
        log.record(peer, seconds: 45, played: false)
        log.record(me, seconds: 25, played: true)
        #expect(log.ahead(of: me, at: 25).map { $0.seconds } == [45])
        #expect(log.ahead(of: me, at: 45).isEmpty)
        #expect(log.ahead(of: peer, at: 45).isEmpty)
    }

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
        #expect(book.files(from: 0, to: 7200) == 0..<2)
        #expect(book.files(from: 3600, to: 7200) == 1..<2)
        #expect(book.files(from: 3700, to: 10900) == 1..<3)
        #expect(book.files(from: 10800, to: 12000).isEmpty)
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

extension ListeningTests {
    @Test func namedSectionsKeepTheirChapter() {
        let items = ["Ocean › Waves", "Ocean › Waves", "Ocean › Depth"].map {
            Book.Segment(title: $0, seconds: 180, paths: [])
        }
        let sections = ListeningChapter.timeline(items)
        #expect(sections.map(\.label) == ["Waves", "Depth"])
        #expect(sections.map(\.parent) == ["Ocean", "Ocean"])
        #expect(sections.map(\.start) == [0, 360])
    }

    @Test func logicalChaptersKeepAbsoluteOffsets() {
        let titles = ["Preface", "Preface", "Part One: Sea", "Tides", "Tides", "Tides", "Appendix A"]
        let seconds: [Double] = [117, 133, 4, 900, 900, 900, 230]
        let files = titles.indices.map { Book.Segment(title: titles[$0], seconds: seconds[$0], paths: []) }
        let list = ListeningChapter.timeline(files)
        #expect(list.map(\.start) == [0, 250, 2054, 2954])
        #expect(list.map(\.end) == [250, 2054, 2954, 3184])
        #expect(list.map(\.part) == ["", "Part One: Sea", "Part One: Sea", ""])
        #expect(list.map(\.section) == [0, 1, 2, 0])
        let single = ListeningChapter.timeline([.init(title: "Demo", seconds: 7200, paths: [])])
        #expect(single.map(\.length) == [2400, 2400, 2400])
    }
}
