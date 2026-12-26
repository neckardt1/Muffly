import Foundation

// Small read-only projections of the same PostgREST responses the modules use.
// Keep edits, study scheduling and sharing in the existing apps.
struct CommandData {
    struct Tasks: Decodable {
        struct Item: Decodable, Identifiable {
            let id: UUID
            let title: String
            let showAfterAt: String?
        }
        struct Choice: Decodable {
            let taskId: UUID
            let state: String
        }
        let tasks: [Item]
        let focus: [Choice]

        func pinned(at now: Date) -> [Item] {
            let timestamp = ISO8601DateFormatter()
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions.insert(.withFractionalSeconds)
            return focus.filter { $0.state == "promoted" }.compactMap { choice in
                guard let task = tasks.first(where: { $0.id == choice.taskId }) else { return nil }
                if let gate = task.showAfterAt {
                    guard let date = timestamp.date(from: gate) ?? fractional.date(from: gate), date <= now else { return nil }
                }
                return task
            }
        }
    }

    struct Practice: Decodable {
        let recalls: Int
        let actions: Int
        let rounds: [Round]
        let guided_finished_at: String?
        var completedToday: Bool {
            guard let date = PracticeAnswer.date(guided_finished_at) else { return false }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
            return calendar.isDate(date, inSameDayAs: .now)
        }
        struct Round: Decodable {
            let id: UUID
            let independent: Bool
            let answered: Int
            let total: Int
        }
    }

    struct Entry: Decodable {
        let slug: String
        let title: String
    }

    var tasks: Tasks?
    var practice: Practice?
    var sites: [Entry]?
    var books: [Entry]?

    var complete: Bool { tasks != nil && practice != nil && sites != nil && books != nil }

    func fillingMissing(from previous: Self) -> Self {
        Self(tasks: tasks ?? previous.tasks, practice: practice ?? previous.practice,
             sites: sites ?? previous.sites, books: books ?? previous.books)
    }

    @MainActor
    static func load(account: PhotoAccount, owner: UUID) async throws -> Self {
        let token = try await account.token(for: owner)
        let id = owner.uuidString.lowercased()
        async let tasks: Tasks? = read("rpc/tasks_read", token, ["p_actor": id])
        async let practice: Practice? = read("rpc/recall_study_home", token, ["p_owner": id])
        async let books: [Entry]? = read("rpc/audiobook_library", token, ["p_user": id])
        async let sites: [Entry]? = read("sites?select=slug,title&order=title", token, nil)
        return await Self(tasks: tasks, practice: practice,
                          sites: sites?.filter { $0.slug.range(of: "^audio-[0-9a-f-]{36}$", options: .regularExpression) == nil },
                          books: books)
    }

    @MainActor
    static func dotLink(account: PhotoAccount, owner: UUID) async throws -> URL? {
        struct Profile: Decodable { let dot_url: String? }
        let token = try await account.token(for: owner)
        let path = "account_profiles?select=dot_url&user_id=eq." + owner.uuidString.lowercased()
        guard let rows: [Profile] = await read(path, token, nil) else { throw URLError(.badServerResponse) }
        guard let value = rows.first?.dot_url else { return nil }
        guard let url = MufflyLink.dotURL(value) else { throw URLError(.badURL) }
        return url
    }

    private static let client = URLSession(configuration: .ephemeral)

    private static func read<T: Decodable>(_ path: String, _ token: String, _ arguments: [String: String]?) async -> T? {
        guard let url = URL(string: "/rest/v1/" + path, relativeTo: PhotoProject.url)?.absoluteURL else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue(PhotoProject.key, forHTTPHeaderField: "apikey")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let arguments {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(arguments)
        }
        guard let (data, response) = try? await client.data(for: request, delegate: PhotoRedirectBlocker.shared),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
