import Foundation
import Testing
@testable import Muffly

struct CommandTests {
    @Test func workDockTargetsTheVisibleModuleAndNamesTheSavedDestination() {
        typealias Screen = MufflyShell.Screen
        let photos = Screen.work(.photos)
        #expect(photos.commandModule == .photos)
        #expect(photos.resumeTitle(practiceFinished: false) == "Resume Photos")
        #expect(Screen.commands(.photos).commandModule == nil)
        #expect(Screen.commands(.alarm).commandModule == nil)
        #expect(Screen.home.commandModule == nil)
        #expect(Screen.experience("exercise").commandModule == nil)

        #expect(Screen.work(.account).commandModule == .account)
        #expect(Screen.bookManagement.commandModule == .books)
        #expect(Screen.practice.commandModule == .habits)
        #expect(Screen.practice.resumeTitle(practiceFinished: false) == "Resume habit practice")
        #expect(Screen.practice.resumeTitle(practiceFinished: true) == nil)
        #expect(Screen.work(.tasks).resumeTitle(practiceFinished: true) == "Resume Tasks")
    }

    @Test func trustedOriginsAndFrames() {
        let project = PhotoProject.url.absoluteString
        for path in ["/tasks/", "/recall/?view=browse", "/audiobooks/", "/nounly/", "/sites/demo", "/settings/sharing", "/profile"] {
            let entry = ModuleSite.entry(path)
            #expect(ModuleSite.trusted(entry))
            #expect(entry.fragment == "pages:" + path)
            #expect(ModuleSite.trusted(URL(string: "https://apps.neckardt.com" + path)))
        }
        for url in ["http://apps.neckardt.com/", "https://apps.neckardt.com.example.org/",
                    "https://apps.neckardt.com:7777/", "https://apps.neckardt.com@wrong.example/",
                    "https://apps.neckardt.com/oauth/consent/", "about:srcdoc"] {
            #expect(!ModuleSite.trusted(URL(string: url)))
        }
        let site = ModuleSite.entry("/sites/demo")
        func permitted(main: Bool = true, host: String = ModuleSite.host, backend: String = PhotoProject.url.absoluteString) -> Bool {
            ModuleSite.permitsReply(mainFrame: main, scheme: "https", frameHost: host, port: 443, page: site, project: backend)
        }
        #expect(permitted(backend: project))
        #expect(!permitted(main: false))
        #expect(!permitted(host: "other.example"))
        #expect(!permitted(backend: "https://other.example"))
    }

    @Test func externalLinksRequireVisibleUserActivatedHTTPNavigation() {
        let url = URL(string: "https://example.org/read")!
        #expect(ModuleSite.externalURL(url, linkActivated: true, visible: true) == url)
        #expect(ModuleSite.externalURL(url, linkActivated: false, visible: true) == nil)
        #expect(ModuleSite.externalURL(url, linkActivated: true, visible: false) == nil)
        for target in ["javascript:alert(1)", "file:///etc/passwd", "https://user@example.org/", "muffly://photos/"] {
            #expect(ModuleSite.externalURL(URL(string: target), linkActivated: true, visible: true) == nil)
        }
    }

    @Test func partialRefreshRetainsLastKnownResultsInsteadOfMakingThemDisappear() {
        let previous = CommandData(sites: [.init(slug: "old", title: "Old")], books: [.init(slug: "book", title: "Book")])
        let refreshed = CommandData(sites: [])
        let combined = refreshed.fillingMissing(from: previous)
        #expect(combined.sites?.isEmpty == true)
        #expect(combined.books?.first?.title == "Book")
        #expect(!refreshed.complete)
    }

    @Test func pinnedTasksRespectVisibilityAndPromotionOrder() throws {
        let first = UUID(), later = UUID(), hidden = UUID()
        let payload = """
        {"tasks":[{"id":"\(later)","title":"Second","showAfterAt":null},
                  {"id":"\(first)","title":"First","showAfterAt":"2026-01-10T01:00:00+00:00"},
                  {"id":"\(hidden)","title":"Hidden","showAfterAt":"2026-01-11T01:00:00.500+00:00"}],
         "focus":[{"taskId":"\(first)","state":"promoted"},{"taskId":"\(hidden)","state":"promoted"},
                  {"taskId":"\(later)","state":"promoted"}]}
        """
        let result = try JSONDecoder().decode(CommandData.Tasks.self, from: Data(payload.utf8))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-01-10T04:00:00Z"))
        #expect(result.pinned(at: now).map(\.id) == [first, later])
    }
}
