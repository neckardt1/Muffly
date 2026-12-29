import Foundation
import Testing
@testable import Muffly

struct ShellCatalogTests {
    let slug = "exercise-" + UUID().uuidString.lowercased()
    let batch = UUID()
    let revision = UUID().uuidString

    private func directory(_ title: String = "New exercise", version: String? = nil) throws -> ShellCatalog {
        let fixture = """
        {"home":"\(slug)","apps":[
          {"id":"\(slug)","title":"\(title)","revision":"\(version ?? revision)","badge":2,"builtin":false,
           "capabilities":["open","photos.choose"],"photo_batch":"\(batch)"},
          {"id":"tasks","title":"All tasks","revision":"builtin","badge":1,"builtin":true,"capabilities":[]},
          {"id":"photos","title":"Camera","revision":"builtin","badge":0,"builtin":true,"capabilities":[]}],
         "notifications":[
          {"id":"\(UUID())","title":"Yesterday","body":"","target":null,"at":"2026-01-01T10:00:00+00:00","alert":true},
          {"id":"\(UUID())","title":"New","body":"","target":"\(slug)","at":"2026-01-02T08:00:00.123456+00:00","alert":true},
          {"id":"\(UUID())","title":"Later","body":"","target":"photos","at":"2026-01-02T20:00:00Z","alert":true},
          {"id":"\(UUID())","title":"Quiet","body":"","target":null,"at":"2026-01-02T09:00:00Z","alert":false}]}
        """
        return try ShellCatalog.decode(Data(fixture.utf8))
    }

    @Test func homeButtonTogglesOnlyAnExistingPublicationAndRetainsItsExactRevision() throws {
        typealias Screen = MufflyShell.Screen
        let shell = try directory()
        let home = try #require(shell.screen(shell.home))
        let first = Screen.work(.tasks).homeTap(in: shell)
        #expect(first == .home)
        let standard = first.homeTap(in: shell)
        #expect(standard == .standardHome)
        #expect(standard.homeTap(in: shell) == .home)
        #expect(Screen.experience(slug).homeTap(in: shell) == .home)
        #expect(Screen.home.homeTap(in: .fallback) == .home)
        #expect(Screen.standardHome.homeTap(in: .fallback) == .home)
        #expect(standard.pairedHome(in: shell, revision: nil) == nil)
        #expect(standard.pairedHome(in: shell, revision: home.revision) == home)
        #expect(first.pairedHome(in: shell, revision: home.revision) == home)
        #expect(Screen.commands(.account).pairedHome(in: shell, revision: home.revision) == nil)
        #expect(standard.pairedHome(in: .fallback, revision: home.revision) == nil)
        let replacement = try directory(version: UUID().uuidString)
        #expect(standard.pairedHome(in: replacement, revision: home.revision) == nil)
    }

    @Test func newlyRegisteredHomeRenameRemovalAndBuiltins() throws {
        let directory = try directory()
        let app = try #require(directory.screen(directory.home))
        #expect(directory.apps.map(\.id) == [slug, "tasks", "photos"])
        #expect(directory.apps[1].link == .module(.tasks))
        #expect(directory.apps[2].link == .module(.photos))
        #expect(app.link == .experience(slug))
        #expect(app.path == "/experience/?id=" + slug)
        #expect(directory.otherTools.contains { $0.module == .alarm })
        #expect(directory.otherTools.contains { $0.module == .books })
        let replacement = try self.directory("Interview", version: UUID().uuidString)
        #expect(replacement.screen(slug)?.title == "Interview")
        #expect(replacement.screen(slug)?.revision != app.revision)
        #expect(ShellCatalog.fallback.screen(slug) == nil)
        #expect(ShellCatalog.fallback.apps.map(\.id) == ["tasks", "recall", "photos", "audiobooks", "nounly", "alarm", "sites", "lighting"])
        #expect(directory.primary == directory.apps)
        #expect(ShellCatalog.fallback.primary == ShellCatalog.tools)
        #expect(ShellCatalog.fallback.more.isEmpty)
    }

    @Test func tiersKeepDirectLinksAndNoticesWithoutLeakingLauncherBadges() throws {
        let notice = UUID()
        let raw = """
        {"apps":[
          {"id":"sites","title":"Sites","tier":"secondary","revision":"builtin","badge":2,"builtin":true,"capabilities":[]},
          {"id":"tasks","title":"Tasks","tier":"primary","revision":"builtin","badge":1,"builtin":true,"capabilities":[]},
          {"id":"\(slug)","title":"Exercise","tier":"link","revision":"\(revision)","badge":91,"builtin":false,"capabilities":[]},
          {"id":"alarm","title":"Alarm","tier":"link","revision":"builtin","badge":82,"builtin":true,"capabilities":[]},
          {"id":"photos","title":"Photos","revision":"builtin","badge":0,"builtin":true,"capabilities":[]}],
         "notifications":[
          {"id":"\(notice)","title":"Reply","body":"","target":"\(slug)","at":"2026-01-01T12:00:00Z","alert":true}]}
        """
        let shell = try ShellCatalog.decode(Data(raw.utf8))
        #expect(shell.primary.map(\.id) == ["tasks", "photos"])
        #expect(shell.more.map(\.id) == ["sites", "recall", "audiobooks", "nounly", "lighting"])
        #expect(!shell.showsShortcut(.alarm))
        #expect(shell.showsShortcut(.sites))
        #expect(shell.badge(at: .distantFuture) == 4)
        let app = try #require(shell.screen(slug))
        #expect(app.tier == .link)
        #expect(MufflyLink(URL(string: "https://" + ModuleSite.host + app.path)!) == .experience(slug))
        #expect(MufflyLink(URL(string: "https://" + ModuleSite.host + "/alarm/")!) == .module(.alarm))
        #expect(shell.alertDestination(notice, at: .distantFuture) == .experience(slug))

        let other = ShellCatalog.fallback
        #expect(other.screen(slug) == nil)
        #expect(other.showsShortcut(.alarm))
        #expect(other.badge(at: .distantFuture) == 0)
        #expect(other.alertDestination(notice, at: .distantFuture) == nil)
    }

    @Test func customReplacementDoesNotHideOriginalTool() throws {
        let raw = """
        {"home":"exercise","apps":[{"id":"exercise","replaces":"tasks","title":"Exercise","revision":"\(revision)",
            "badge":2,"builtin":false,"capabilities":["open"]}],"notifications":[]}
        """
        let shell = try ShellCatalog.decode(Data(raw.utf8))
        let replacement = try #require(shell.screen(shell.home))
        #expect(replacement.link == .experience("exercise"))
        #expect(shell.otherTools.contains { $0.link == .module(.tasks) })
        let native = MufflyLink(URL(string: "https://" + ModuleSite.host + "/tasks/")!)
        #expect(native == .module(.tasks))
        #expect(ShellCatalog.Notice.destination("exercise", custom: true) == replacement.link)
        #expect(ShellCatalog.Notice.destination("tasks", custom: false) == native)
    }

    @Test func trustedHostAndStrictNavigation() throws {
        let path = "/experience/?id=" + slug
        let url = try #require(URL(string: "https://" + ModuleSite.host + path))
        #expect(ModuleSite.trusted(url))
        #expect(MufflyLink(url) == .experience(slug))
        #expect(MufflyLink.experience(slug).needsAccount)
        #expect(ModuleSite.entry(path).fragment == "pages:" + path)
        #expect(!ModuleSite.permitsReply(mainFrame: false, scheme: "https", frameHost: ModuleSite.host,
                                        port: 443, page: url, project: PhotoProject.url.absoluteString))
        for id in ["", "bad%2Fpath", "app&grant=more", "app&id=second", "a%0A", "Capital", String(repeating: "a", count: 64)] {
            let bad = try #require(URL(string: "https://" + ModuleSite.host + "/experience/?id=" + id))
            #expect(MufflyLink(bad) == nil)
            #expect(!ModuleSite.trusted(bad))
        }
        let later = try #require(URL(string: "https://" + ModuleSite.host + "/experience/new-view"))
        #expect(MufflyLink.browserFallback(later) == .browser(later))
    }

    @Test func actionRequiresVisibleCurrentGrantedHostAndBatch() throws {
        let app = try #require(try directory().screen(slug))
        let page = try #require(URL(string: "https://" + ModuleSite.host + app.path))
        let job = UUID()
        var body = ["action":"photoChoice","id":slug,"revision":revision,"job":job.uuidString,"choice":"keep"]
        #expect(ExperienceCommand(body, page: page, app: app, visible: true) == .photo(job, "keep", batch))
        #expect(ExperienceCommand(body, page: ModuleSite.entry(app.path), app: app, visible: true) == .photo(job, "keep", batch))
        #expect(ExperienceCommand(body, page: page, app: app, visible: false) == nil)
        #expect(ExperienceCommand(body, page: ModuleSite.entry("/sites/demo"), app: app, visible: true) == nil)
        #expect(ExperienceCommand(body, page: URL(string:"about:srcdoc"), app: app, visible: true) == nil)
        let replaced = try #require(try directory(version: UUID().uuidString).screen(slug))
        #expect(ExperienceCommand(body, page: page, app: replaced, visible: true) == nil)
        for grants in [[], ["open"], ["photos.choose"]] {
            let scoped = ShellCatalog.Entry(id: slug, title: "", revision: revision, builtin: false,
                                            badge: 0, capabilities: grants, photo_batch: nil)
            #expect(ExperienceCommand(body, page: page, app: scoped, visible: true) == nil)
        }
        for (key, value) in [("id","wrong"),("revision",""),("choice","save-all"),("job","invalid")] {
            var invalid = body
            invalid[key] = value
            #expect(ExperienceCommand(invalid, page: page, app: app, visible: true) == nil)
        }
        body = ["action":"open","id":slug,"revision":revision,"path":"/photos/review/"]
        #expect(ExperienceCommand(body, page: page, app: app, visible: true) == .open(.photos(.review)))
        #expect(ExperienceCommand(["action":"open", "path":"/apps/"], page: page, app: app, visible: true) == nil)
        for path in ["//example.com", "javascript:1", "/alarm/?set=now", "/tasks/?complete=all", "/profile?token=token"] {
            body["path"] = path
            #expect(ExperienceCommand(body, page: page, app: app, visible: true) == nil)
        }
    }

    @Test func futureSilentAndAlreadyDeliveredNotices() throws {
        let shell = try directory()
        let now = try #require(ISO8601DateFormatter().date(from:"2026-01-02T12:00:00Z"))
        #expect(shell.due(at: now).map(\.title) == ["Quiet", "New", "Yesterday"])
        #expect(shell.badge(at: now) == 6)
        let alerts = shell.alerts(at: now, issued: [])
        #expect(alerts.map(\.title) == ["New", "Later"])
        #expect(alerts.map(shell.destination) == [.experience(slug), .module(.photos)])
        let issued = Set(alerts.map { $0.id.uuidString })
        #expect(shell.alerts(at: now, issued: issued).map(\.title) == ["Later"])
        #expect(shell.alerts(at: now.addingTimeInterval(86400), issued: issued).isEmpty)
        #expect(shell.badge(at: now.addingTimeInterval(86400)) == 7)
    }

    @Test func remoteTapUsesOnlyCurrentAccountsUnreadDueAlerts() throws {
        var shell = try directory()
        let now = try #require(ISO8601DateFormatter().date(from: "2026-01-02T12:00:00Z"))
        let due = try #require(shell.notifications.first { $0.title == "New" })
        let scheduled = try #require(shell.notifications.first { $0.title == "Later" })
        let quiet = try #require(shell.notifications.first { $0.title == "Quiet" })
        #expect(shell.alertDestination(due.id, at: now) == .experience(slug))
        #expect(shell.alertDestination(scheduled.id, at: now) == nil)
        #expect(shell.alertDestination(scheduled.id, at: scheduled.at) == .module(.photos))
        #expect(shell.alertDestination(quiet.id, at: now) == nil)
        let anotherAccount = try directory()
        #expect(anotherAccount.alertDestination(due.id, at: now) == nil)
        shell.notifications.removeAll { $0.id == due.id }
        #expect(shell.alertDestination(due.id, at: now) == nil)
    }

    @Test func privateForegroundChangesAreOnlyOwnerScopedInvalidations() throws {
        let owner = UUID()
        let updates = ShellUpdates(owner: owner)
        let request = ShellUpdates.request
        #expect(request.url?.scheme == "wss")
        #expect(request.url?.host == PhotoProject.url.host)
        let query = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems })
        #expect(query == [URLQueryItem(name: "vsn", value: "1.0.0"), URLQueryItem(name: "apikey", value: PhotoProject.key)])
        let ticket = "synthetic-ticket"
        let join = try updates.join(token: ticket)
        let envelope = try #require(try JSONSerialization.jsonObject(with: Data(join.utf8)) as? [String: Any])
        #expect(envelope["topic"] as? String == "realtime:muffly:" + owner.uuidString.lowercased())
        let payload = try #require(envelope["payload"] as? [String: Any])
        #expect(payload["access_token"] as? String == ticket)
        #expect((payload["config"] as? [String: Any])?["private"] as? Bool == true)
        let signal = """
        {"event":"broadcast","topic":"\(updates.topic)","payload":{"event":"changed","payload":{}}}
        """
        #expect(updates.signal(signal) == .changed)
        #expect(ShellUpdates(owner: UUID()).signal(signal) == nil)
        #expect(updates.signal(signal.replacingOccurrences(of: "changed", with: "save")) == nil)
        let reply = """
        {"event":"phx_reply","topic":"\(updates.topic)","ref":"1","payload":{"status":"ok"}}
        """
        #expect(updates.signal(reply) == .joined)
        #expect(updates.signal(reply.replacingOccurrences(of: "ok", with: "error")) == .closed)
    }
}
