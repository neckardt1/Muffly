import Foundation
import Testing
@testable import Muffly

struct CommandTests {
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
