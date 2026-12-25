import Foundation
import Testing
@testable import Muffly

struct LinkTests {
    @Test func incomingScreens() {
        let id = UUID().uuidString.lowercased()
        let destinations: [(String, MufflyLink)] = [
            ("/", .home), ("/apps/", .apps), ("/recall/", .commands(.habits)),
            ("/tasks", .commands(.tasks)), ("/audiobooks/index.html", .commands(.books)),
            ("/recall/?view=browse", .web(.habits, "/recall/?view=browse")),
            ("/tasks/?view=inbox", .web(.tasks, "/tasks/?view=inbox")),
            ("/tasks/?edit=" + id, .web(.tasks, "/tasks/?edit=" + id)),
            ("/audiobooks/?book=audio-" + id, .book("audio-" + id)),
            ("/nounly/", .nounly), ("/sites/nounly-practice-v3", .nounly),
            ("/sites/", .commands(.sites)), ("/sites/test-site/a/b", .web(.sites, "/sites/test-site/a/b")),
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
                     "/profile?dot_url=bad", "/settings/sharing#access_token=secret"] {
            #expect(MufflyLink(URL(string: "https://apps.neckardt.com" + path)!) == nil)
        }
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
