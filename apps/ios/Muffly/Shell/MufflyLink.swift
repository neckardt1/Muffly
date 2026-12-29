import Foundation

enum Module: String, CaseIterable {
    case tasks = "Tasks", habits = "Habits", photos = "Photos", books = "Audiobooks", nounly = "Nounly", alarm = "Alarm", sites = "Sites", lighting = "Lighting", account = "Account"
}

// Only navigation targets belong here. Never pass an arbitrary external URL
// through to a WebView with access to the signed-in account.
enum MufflyLink: Equatable {
    case home, apps, module(Module), web(Module, String), book(String), bookManagement, nounly, dot
    case practice(UUID?), photos(PhotoDestination), browser(URL), experience(String)

    enum PhotoDestination: Equatable { case main, review, activity }

    var needsAccount: Bool {
        switch self {
        case .home, .apps, .module(.alarm), .module(.lighting), .module(.account), .module(.photos), .photos(.main), .browser:
            false
        default: true
        }
    }

    var label: String {
        switch self {
        case .home: "Home"
        case .apps: "Apps"
        case .module(let app), .web(let app, _): app.rawValue
        case .book: "Audiobook"
        case .bookManagement: "Manage books"
        case .nounly: "Nounly"
        case .dot: "Dot"
        case .practice: "Habit practice"
        case .photos(.review): "Review photos"
        case .photos(.activity): "Import activity"
        case .photos(.main): "Photos"
        case .browser: "Browser"
        case .experience: "app"
        }
    }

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
            case ("/experience", "id") where Self.validID(value):
                self = .experience(value)
            case ("/tasks", "view") where ["inbox", "upcoming", "completed", "browse"].contains(value):
                self = .web(.tasks, "/tasks/?view=" + value)
            case ("/tasks", "edit"):
                if value == "new" { self = .web(.tasks, "/tasks/?edit=new") }
                else if let id = UUID(uuidString: value) { self = .web(.tasks, "/tasks/?edit=" + id.uuidString.lowercased()) }
                else { return nil }
            case ("/tasks", "plan"), ("/recall", "plan"):
                guard Self.day(value) else { return nil }
                // The web daily-guide URLs still have a working native destination.
                if path == "/tasks" { self = .web(.tasks, "/tasks/?plan=" + value) }
                else { self = .web(.habits, "/recall/?plan=" + value) }
            case ("/recall", "set"):
                guard let id = UUID(uuidString: value) else { return nil }
                self = .practice(id)
            case ("/recall", "view") where value == "browse":
                self = .web(.habits, "/recall/?view=browse")
            case ("/audiobooks", "manage") where value == "1":
                self = .bookManagement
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
        case "/tasks": self = .module(.tasks)
        case "/recall": self = .module(.habits)
        case "/audiobooks": self = .module(.books)
        case "/nounly", "/sites/nounly-practice-v3": self = .nounly
        case "/profile", "/settings/sharing": self = .web(.account, path)
        case "/sites": self = .module(.sites)
        case "/photos": self = .photos(.main)
        case "/photos/review": self = .photos(.review)
        case "/photos/activity": self = .photos(.activity)
        case "/alarm": self = .module(.alarm)
        default:
            guard path.range(of: "^/sites/[a-z0-9]+([/-][a-z0-9]+)*$", options: .regularExpression) != nil else { return nil }
            self = .web(.sites, path)
        }
    }

    static func validID(_ value: String) -> Bool {
        value.range(of: #"^[a-z][a-z0-9-]{0,62}\z"#, options: .regularExpression) != nil
    }

    private static func day(_ text: String) -> Bool {
        guard text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: text) else { return false }
        return formatter.string(from: date) == text
    }

    // A link intercepted by the association can contain a newer/unknown view.
    // Open that original URL in an isolated browser, not the authenticated module.
    // Do not handle foreign URLs or authentication callbacks here.
    static func browserFallback(_ url: URL) -> Self? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == ModuleSite.host, parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              !parts.path.hasPrefix("/oauth"),
              !((parts.queryItems ?? []).contains {
                  ["code", "access_token", "refresh_token", "token"].contains($0.name.lowercased())
              }) else { return nil }
        let root = parts.path.split(separator: "/").first.map(String.init) ?? ""
        guard ["", "index.html", "apps", "tasks", "recall", "audiobooks", "nounly", "sites", "profile",
               "settings", "photos", "alarm", "experience"].contains(root) else { return nil }
        return .browser(url)
    }

    static func dotURL(_ value: String) -> URL? {
        guard value.utf8.count <= 512,
              value.range(of: #"^https://chatgpt[.]com/dots[?]id=[A-Za-z0-9_-]+(~[A-Za-z0-9_-]+)?\z"#,
                          options: .regularExpression) != nil else { return nil }
        return URL(string: value)
    }
}
