#if DEBUG || MUFFLY_EVIDENCE_CANARY
import CryptoKit
#endif
import Foundation
import Observation
import Security

// Matches apps/backend/supabase/functions/_shared/public-config.json.
enum PhotoProject {
    #if DEBUG || MUFFLY_EVIDENCE_CANARY
    // A rehearsal target is pinned in source as one pair, never read from
    // launch arguments, the journal, a URL scheme or a remote response.
    struct Rehearsal {
        let url: URL
        let key: String
        private let owner: UUID

        func origin(for userID: UUID) -> String? {
            userID == owner ? url.absoluteString : nil
        }

        init?(origin: String, key: String, owner: UUID) {
            // Accept only a canonical hosted project origin and public key.
            // Compare digests so the canary contains neither shipping value.
            func digest(_ value: String) -> String {
                SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
            }
            guard origin.wholeMatch(of: #/https:\/\/[a-z0-9]{20}\.supabase\.co/#) != nil,
                  key.wholeMatch(of: #/sb_publishable_[A-Za-z0-9_-]{31}/#) != nil,
                  digest(origin) != "c95ec1aaeaab77750a9876acddcdda18c7579cabae20d4c55f9cf57b60a3d643",
                  digest(key) != "7faf3b7e01a68d3da0f785d5f80d5ac4554d8e91f0f4daf5a4988845a1b72de5",
                  let url = URL(string: origin) else { return nil }
            self.url = url
            self.key = key
            self.owner = owner
        }
    }
    #endif
    #if MUFFLY_EVIDENCE_CANARY
    // No fallback to the shipping backend or its Keychain namespace.
    // Provision an isolated origin and a matching public key together
    // only after separate review of a dedicated rehearsal environment.
    static let isolated: Rehearsal? = nil
    static let url = isolated?.url ?? URL(string: "https://unconfigured.invalid")!
    static let key = isolated?.key ?? ""
    #else
    static let url = URL(string: "https://jjgepkhpvslqwzkquqaf.supabase.co")!
    static let key = "sb_publishable_vWnIzTP7knfTUc3ZhKRoOA_ol1NyJT0"
    #endif
}

// Auth and photo requests must never forward passwords, tokens or photos to a redirect.
final class PhotoRedirectBlocker: NSObject, URLSessionTaskDelegate {
    static let shared = PhotoRedirectBlocker()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

@MainActor @Observable
final class PhotoAccount {
    private struct Session: Codable {
        struct User: Codable {
            let id: UUID
            let email: String
            let isAnonymous: Bool?
        }
        let user: User
        let accessToken: String
        let refreshToken: String
        let expiresAt: TimeInterval
    }

    enum Failure: LocalizedError {
        case credentials, expired, unavailable, keychain

        var errorDescription: String? {
            switch self {
            case .credentials: "Sign-in failed. Check your email and password."
            case .expired: "Sign in again with this account to continue."
            case .unavailable: "The sign-in service is unavailable. Try again shortly."
            case .keychain: "Muffly couldn’t update your session in Keychain. Unlock this iPhone and try again."
            }
        }
    }

    typealias Send = @MainActor (URLRequest) async throws -> (Data, URLResponse)
    private static let client = URLSession(configuration: .ephemeral)
    private var session: Session?
    private var refresh: Task<Void, Error>?
    private let keychain: [String: Any]
    private let send: Send

    var userID: UUID? { session?.user.id }
    var email: String? { session?.user.email }
    var needsTokenRefresh: Bool { (session?.expiresAt ?? 0) < Date.now.timeIntervalSince1970 + 60 }

    init(service: String = "com.neckardt.Muffly.supabase",
         send: @escaping Send = { try await PhotoAccount.client.data(for: $0, delegate: PhotoRedirectBlocker.shared) }) {
        self.send = send
        keychain = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: PhotoProject.url.absoluteString
        ]
        restoreIfUnlocked()
    }

    // A background URLSession event can launch the process with Keychain locked.
    func restoreIfUnlocked() {
        guard session == nil else { return }
        var result: CFTypeRef?
        var query = keychain
        query[kSecReturnData as String] = true
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
           let saved = try? JSONDecoder().decode(Session.self, from: data), saved.user.isAnonymous != true {
            session = saved
        }
    }

    func signIn(email: String, password: String) async throws {
        let result = try await grant("password", ["email": email, "password": password])
        guard session == nil else { throw CancellationError() }
        try save(result)
    }

    func signOut() async throws {
        guard let session else { return }
        try clear()
        refresh?.cancel()
        refresh = nil
        var logout = request("logout", query: URLQueryItem(name: "scope", value: "local"))
        logout.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        // Local sign-out also works offline. Never end the user's other sessions.
        _ = try? await send(logout)
    }

    func token(for userID: UUID, forceRefresh: Bool = false) async throws -> String {
        guard let current = session, current.user.id == userID else { throw Failure.expired }
        // Supabase rotates refresh tokens. Share one exchange across concurrent requests.
        if refresh == nil, forceRefresh || needsTokenRefresh {
            refresh = Task {
                defer { if !Task.isCancelled { refresh = nil } }
                do {
                    let next = try await grant("refresh_token", ["refresh_token": current.refreshToken])
                    try Task.checkCancellation()
                    guard next.user.id == userID else { throw Failure.expired }
                    try save(next)
                } catch Failure.expired {
                    try Task.checkCancellation()
                    try clear()
                    throw Failure.expired
                }
            }
        }
        try await refresh?.value
        try Task.checkCancellation()
        guard let session, session.user.id == userID else { throw Failure.expired }
        return session.accessToken
    }

    private func request(_ path: String, query: URLQueryItem) -> URLRequest {
        let url = PhotoProject.url.appending(path: "auth/v1/\(path)").appending(queryItems: [query])
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue(PhotoProject.key, forHTTPHeaderField: "apikey")
        return request
    }

    private func grant(_ type: String, _ fields: [String: String]) async throws -> Session {
        var request = request("token", query: URLQueryItem(name: "grant_type", value: type))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(fields)
        let (data, response) = try await send(request)
        let denied: Failure = type == "password" ? .credentials : .expired
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let result = try? decoder.decode(Session.self, from: data) else { throw Failure.unavailable }
            guard result.user.isAnonymous != true else { throw denied }
            return result
        case 400, 401, 403, 422:
            throw denied
        case let code? where type == "refresh_token" && PhotoServiceError.http(code).retryable:
            throw PhotoServiceError.http(code)
        default:
            throw Failure.unavailable
        }
    }

    private func save(_ next: Session) throws {
        let values = [kSecValueData as String: try JSONEncoder().encode(next)]
        var status = SecItemUpdate(keychain as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var item = keychain.merging(values) { _, value in value }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain }
        session = next
    }

    private func clear() throws {
        let status = SecItemDelete(keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
        session = nil
    }
}
