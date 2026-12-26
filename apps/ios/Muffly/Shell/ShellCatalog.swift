import Foundation

extension Module {
    var appID: String {
        switch self {
        case .habits: "recall"
        default: rawValue.lowercased()
        }
    }

    static func tool(_ id: String) -> Module? {
        allCases.first { $0 != .account && $0.appID == id }
    }
}

// The directory controls placement. Built-in tools and their URLs remain
// available even when omitted, offline, or signed out.
struct ShellCatalog: Decodable {
    struct Entry: Decodable, Identifiable, Equatable {
        enum Tier: String, Decodable { case primary, secondary, link }

        let id, title, revision: String
        let builtin: Bool
        let badge: Int
        let capabilities: [String]
        let photo_batch: UUID?
        var tier: Tier?

        var module: Module? { builtin ? Module.tool(id) : nil }
        var link: MufflyLink { module.map(MufflyLink.module) ?? .experience(id) }
        var path: String { "/experience/?id=" + id }
        var valid: Bool {
            builtin ? module != nil : (Module.tool(id) == nil && MufflyLink.validID(id) && UUID(uuidString: revision) != nil)
        }
        func matches(_ page: URL?) -> Bool {
            guard let page, !builtin else { return false }
            return page == ModuleSite.entry(path) || MufflyLink(page) == .experience(id)
        }

        static func local(_ module: Module) -> Self {
            Self(id: module.appID, title: module.rawValue, revision: "", builtin: true,
                 badge: 0, capabilities: [], photo_batch: nil)
        }
    }

    struct Notice: Decodable, Identifiable {
        let id: UUID
        let title, body: String
        let target: String?
        let at: Date
        let alert: Bool

        static func destination(_ target: String?, custom: Bool) -> MufflyLink {
            guard let target, MufflyLink.validID(target) else { return .home }
            if custom { return .experience(target) }
            return Module.tool(target).map(MufflyLink.module) ?? .home
        }
    }

    let home: String?
    let apps: [Entry]
    var notifications: [Notice]

    static let tools = Module.allCases.filter { $0 != .account }.map(Entry.local)
    static let fallback = Self(home: nil, apps: tools, notifications: [])

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let format = ISO8601DateFormatter()
            format.formatOptions.insert(.withFractionalSeconds)
            guard let date = format.date(from: value) ?? ISO8601DateFormatter().date(from: value)
            else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid alert time")) }
            return date
        }
        let decoded = try decoder.decode(Self.self, from: data)
        var seen = Set<String>()
        let apps = decoded.apps.filter { $0.valid && seen.insert($0.id).inserted }
        return Self(home: decoded.home, apps: apps, notifications: decoded.notifications.sorted { $0.at < $1.at })
    }

    // Placement never changes which direct links resolve. An explicitly
    // link-only built-in must not reappear as an omitted fallback tool.
    var primary: [Entry] { apps.filter { ($0.tier ?? .primary) == .primary } }
    var more: [Entry] { apps.filter { $0.tier == .secondary } + otherTools }

    func showsShortcut(_ module: Module) -> Bool {
        !apps.contains { $0.module == module && $0.tier == .link }
    }

    var otherTools: [Entry] {
        let present = Set(apps.filter(\.builtin).map(\.id))
        return Self.tools.filter { !present.contains($0.id) }
    }

    func destination(_ notice: Notice) -> MufflyLink {
        Notice.destination(notice.target, custom: screen(notice.target) != nil)
    }

    // muffly_shell only returns unread messages, including scheduled ones.
    func alertDestination(_ id: UUID, at now: Date) -> MufflyLink? {
        notifications.first { $0.id == id && $0.alert && $0.at <= now }.map(destination)
    }

    func screen(_ id: String?) -> Entry? {
        apps.first { !$0.builtin && $0.id == id }
    }

    func due(at now: Date) -> [Notice] { notifications.filter { $0.at <= now }.reversed() }

    func badge(at now: Date) -> Int {
        apps.filter { $0.tier != .link }.reduce(due(at: now).count) { $0 + max(0, $1.badge) }
    }

    // iOS keeps a limited number of local requests. Reserve a few slots for
    // camera alerts. A dismissed/previously scheduled alert must not replay.
    func alerts(at now: Date, issued: Set<String>) -> [Notice] {
        Array(notifications.lazy.filter {
            $0.alert && ($0.at > now || (now.timeIntervalSince($0.at) < 86400 && !issued.contains($0.id.uuidString)))
        }.prefix(60))
    }
}

// Only the first-party host can invoke this. It checks the authored frame's
// source and nonce; the native layer independently checks the published scope.
enum ExperienceCommand: Equatable {
    case open(MufflyLink)
    case photo(UUID, String, UUID)

    init?(_ body: [String: String], page: URL?, app: ShellCatalog.Entry, visible: Bool) {
        guard visible, app.matches(page), body["id"] == app.id, body["revision"] == app.revision else { return nil }
        switch body["action"] {
        case "open":
            guard app.capabilities.contains("open"), let path = body["path"], path.hasPrefix("/"),
                  let url = URL(string: "https://" + ModuleSite.host + path),
                  let link = MufflyLink(url) else { return nil }
            self = .open(link)
        case "photoChoice":
            guard app.capabilities.contains("photos.choose"), let batch = app.photo_batch,
                  let job = body["job"].flatMap(UUID.init(uuidString:)),
                  let choice = body["choice"], ["keep", "dismiss"].contains(choice) else { return nil }
            self = .photo(job, choice, batch)
        default: return nil
        }
    }
}
