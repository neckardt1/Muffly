import Foundation
import Testing
@testable import Muffly

struct LinkTests {
    @Test func incomingScreens() {
        let id = UUID().uuidString.lowercased()
        let destinations: [(String, MufflyLink)] = [
            ("/", .home), ("/apps/", .apps), ("/recall/", .module(.habits)),
            ("/tasks", .module(.tasks)), ("/audiobooks/index.html", .module(.books)),
            ("/recall/?view=browse", .web(.habits, "/recall/?view=browse")),
            ("/tasks/?view=inbox", .web(.tasks, "/tasks/?view=inbox")),
            ("/tasks/?edit=" + id, .web(.tasks, "/tasks/?edit=" + id)),
            ("/audiobooks/?book=audio-" + id, .book("audio-" + id)),
            ("/nounly/", .nounly), ("/sites/nounly-practice-v3", .nounly),
            ("/sites/", .module(.sites)), ("/sites/test-site/a/b", .web(.sites, "/sites/test-site/a/b")),
            ("/photos/", .photos(.main)), ("/photos/review", .photos(.review)), ("/photos/activity/", .photos(.activity)),
            ("/alarm/", .module(.alarm)), ("/audiobooks/?manage=1", .bookManagement),
            ("/recall/?set=" + id, .practice(UUID(uuidString: id))),
            ("/tasks/?plan=2026-12-25", .web(.tasks, "/tasks/?plan=2026-12-25")),
            ("/recall/?plan=2026-12-25", .web(.habits, "/recall/?plan=2026-12-25")),
            ("/settings/sharing", .web(.account, "/settings/sharing")), ("/profile", .web(.account, "/profile"))
        ]
        for (path, destination) in destinations {
            #expect(MufflyLink(URL(string: "https://apps.neckardt.com" + path)!) == destination)
            if case .web(_, let internalPath) = destination {
                #expect(ModuleSite.trusted(ModuleSite.entry(internalPath)))
            }
        }
    }

    @Test func incomingLinksNeverActAsCommandsOrAuth() {
        for target in ["http://apps.neckardt.com/", "https://apps.neckardt.com.invalid/", "muffly://tasks/",
                       "https://other@apps.neckardt.com/", "https://apps.neckardt.com:444/tasks/"] {
            #expect(MufflyLink(URL(string: target)!) == nil)
        }
        for path in ["/oauth/consent/", "/?code=secret", "/#pages:/tasks/", "/tasks/?view=inbox&view=completed",
                     "/tasks/?edit=x%26delete=true", "/tasks/?complete=all", "/recall/?grade=good", "/recall/?start=1",
                     "/audiobooks/?book=bad", "/sites/../profile", "/sites/demo%2Fchild", "/sites/site?owner=other",
                     "/profile?dot_url=bad", "/settings/sharing#access_token=secret",
                     "/photos?keep=all", "/alarm?set=now", "/recall/?set=bad", "/recall/?plan=2026-02-31",
                     "/tasks/?plan=2026-1-1", "/audiobooks/?manage=0"] {
            #expect(MufflyLink(URL(string: "https://apps.neckardt.com" + path)!) == nil)
        }
    }

    @Test func exactTargetsArePreservedForSignInAndUnsupportedViewsFallBack() {
        let privateTargets: [MufflyLink] = [.book("audio-" + UUID().uuidString.lowercased()),
                                            .practice(UUID()), .photos(.review), .bookManagement,
                                            .web(.tasks, "/tasks/?edit=new")]
        for link in privateTargets { #expect(link.needsAccount) }
        let localTargets: [MufflyLink] = [.home, .apps, .module(.alarm), .photos(.main)]
        for link in localTargets { #expect(!link.needsAccount) }
        let future = URL(string: "https://apps.neckardt.com/tasks/?filter=tomorrow")!
        #expect(MufflyLink(future) == nil)
        #expect(MufflyLink.browserFallback(future) == .browser(future))
        for path in ["/oauth/consent/", "/tasks/?code=secret", "/recall/?refresh_token=secret",
                     "/sites/example#access_token=secret"] {
            #expect(MufflyLink.browserFallback(URL(string: "https://apps.neckardt.com" + path)!) == nil)
        }
        #expect(MufflyLink.browserFallback(URL(string: "https://example.org/tasks/")!) == nil)
    }

    @Test func returnLinkIsOnlyAPrivateDotDestination() {
        let valid = "https://chatgpt.com/dots?id=fixture~one"
        #expect(MufflyLink.dotURL(valid)?.absoluteString == valid)
        for value in ["https://chatgpt.com/", "https://chatgpt.com.invalid/dots?id=x", "https://chatgpt.com/dots?id=",
                      "https://chatgpt.com@other.invalid/dots?id=x", valid + "&id=two", valid + "#fragment",
                      valid + "%26next=other", valid + "\n", valid + String(repeating: "x", count: 512)] {
            #expect(MufflyLink.dotURL(value) == nil)
        }
    }
}
