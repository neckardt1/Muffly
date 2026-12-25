import Foundation

enum Module: String, CaseIterable {
    case tasks = "Tasks", habits = "Habits", photos = "Photos", books = "Audiobooks", nounly = "Nounly", alarm = "Alarm", sites = "Sites", account = "Account"
}

// Only navigation targets belong here. Never pass an arbitrary external URL
// through to a WebView with access to the signed-in account.
enum MufflyLink: Equatable {
    case home, apps, commands(Module), web(Module, String), book(String), nounly, dot

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == ModuleSite.host, parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        var path = parts.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/index.html") { path.removeLast("/index.html".count) }

        if let items = parts.queryItems {
            guard items.count == 1, let item = items.first, let value = item.value else { return nil }
            switch (path, item.name) {
            case ("/tasks", "view") where ["inbox", "upcoming", "completed", "browse"].contains(value):
                self = .web(.tasks, "/tasks/?view=" + value)
            case ("/tasks", "edit"):
                if value == "new" { self = .web(.tasks, "/tasks/?edit=new") }
                else if let id = UUID(uuidString: value) { self = .web(.tasks, "/tasks/?edit=" + id.uuidString.lowercased()) }
                else { return nil }
            case ("/recall", "view") where value == "browse":
                self = .web(.habits, "/recall/?view=browse")
            case ("/audiobooks", "book"):
                guard value.hasPrefix("audio-"), let id = UUID(uuidString: String(value.dropFirst(6))) else { return nil }
                self = .book("audio-" + id.uuidString.lowercased())
            default: return nil
            }
            return
        }

        switch path {
        case "": self = .home
        case "/apps": self = .apps
        case "/tasks": self = .commands(.tasks)
        case "/recall": self = .commands(.habits)
        case "/audiobooks": self = .commands(.books)
        case "/nounly", "/sites/nounly-practice-v3": self = .nounly
        case "/profile", "/settings/sharing": self = .web(.account, path)
        case "/sites": self = .commands(.sites)
        default:
            guard path.range(of: "^/sites/[a-z0-9]+([/-][a-z0-9]+)*$", options: .regularExpression) != nil else { return nil }
            self = .web(.sites, path)
        }
    }

    static func dotURL(_ value: String) -> URL? {
        guard value.utf8.count <= 512,
              value.range(of: #"^https://chatgpt[.]com/dots[?]id=[A-Za-z0-9_-]+(~[A-Za-z0-9_-]+)?\z"#,
                          options: .regularExpression) != nil else { return nil }
        return URL(string: value)
    }
}
