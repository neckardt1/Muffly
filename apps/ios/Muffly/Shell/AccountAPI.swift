import Foundation

/// Uses the Keychain account for a single owner. Don't let an in-flight response
/// update a different account, even if login changes during a token refresh.
@MainActor
struct AccountAPI {
    let account: PhotoAccount
    let owner: UUID
    var id: String { owner.uuidString.lowercased() }
    var active: Bool { account.userID == owner }
    private static let client = URLSession(configuration: .ephemeral)

    struct HTTPError: Error {
        let status: Int
        let code: String?
    }

    func request(_ path: String, body: Data? = nil, allowsCellular: Bool = true) async throws -> Data {
        let url = PhotoProject.url.appending(path: path)
        for retry in [false, true] {
            let token = try await account.token(for: owner, forceRefresh: retry)
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.allowsCellularAccess = allowsCellular
            request.setValue(PhotoProject.key, forHTTPHeaderField: "apikey")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await Self.client.data(for: request, delegate: PhotoRedirectBlocker.shared)
            try Task.checkCancellation()
            guard active else { throw CancellationError() }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && !retry { continue }
            guard (200...299).contains(status) else {
                let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                throw HTTPError(status: status, code: fields?["code"] as? String)
            }
            return data
        }
        throw PhotoAccount.Failure.expired
    }

    @discardableResult
    func rpc(_ name: String, _ args: [String: Any] = [:]) async throws -> Data {
        try await request("rest/v1/rpc/" + name, body: JSONSerialization.data(withJSONObject: args))
    }
}
