import Foundation
import Testing
@testable import Muffly

@MainActor
struct PhotoAccountTests {
    private let service = "MufflyTests.\(UUID())"
    private let user = UUID()
    private let email = "test@example.invalid"

    private func response(_ request: URLRequest, status: Int = 200, id: UUID? = nil, anonymous: Bool = false,
                          token: String = "original", expired: Bool = false) -> (Data, URLResponse) {
        let body = """
        {"user":{"id":"\(id ?? user)","email":"\(email)","is_anonymous":\(anonymous)},"access_token":"\(token)",
         "refresh_token":"\(token)-refresh","expires_at":\(expired ? 0 : Date.now.timeIntervalSince1970 + 3600)}
        """
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    @Test func anonymousSessionsCannotStartImports() async throws {
        let account = PhotoAccount(service: service) { response($0, anonymous: true) }
        await #expect(throws: PhotoAccount.Failure.credentials) {
            try await account.signIn(email: email, password: "synthetic")
        }
        #expect(PhotoAccount(service: service).userID == nil)
    }

    @Test func passwordSessionRestoresAndRotatesOnlyForItsOwner() async throws {
        let account = PhotoAccount(service: service) { request in
            #expect(request.url?.path == "/auth/v1/token")
            #expect(request.url?.query == "grant_type=password")
            #expect(request.value(forHTTPHeaderField: "apikey") == PhotoProject.key)
            let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
            #expect(body == ["email": email, "password": "synthetic"])
            return response(request)
        }
        try await account.signIn(email: email, password: "synthetic")
        var requests = [URLRequest]()
        let restored = PhotoAccount(service: service) { request in
            requests.append(request)
            return response(request, token: "new")
        }
        #expect(restored.userID == user)
        #expect(restored.email == email)
        #expect(try await restored.token(for: user) == "original")
        await #expect(throws: PhotoAccount.Failure.expired) {
            try await restored.token(for: UUID(), forceRefresh: true)
        }
        #expect(requests.isEmpty)
        #expect(try await restored.token(for: user, forceRefresh: true) == "new")
        let request = try #require(requests.first)
        #expect(request.url?.query == "grant_type=refresh_token")
        let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
        #expect(body == ["refresh_token": "original-refresh"])
        let latest = PhotoAccount(service: service) { request in
            #expect(request.url?.path == "/auth/v1/logout")
            #expect(request.url?.query == "scope=local")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer new")
            throw URLError(.notConnectedToInternet)
        }
        try await latest.signOut()
        #expect(latest.userID == nil)
        #expect(PhotoAccount(service: service).userID == nil)
    }

    @Test func offlineRefreshPreservesTheSessionUntilRejected() async throws {
        var online = false
        let account = PhotoAccount(service: service) { request in
            if request.url?.query == "grant_type=password" { return response(request, expired: true) }
            guard online else { throw URLError(.notConnectedToInternet) }
            return response(request, status: 400)
        }
        try await account.signIn(email: email, password: "synthetic")
        await #expect(throws: URLError.self) { try await account.token(for: user) }
        #expect(account.userID == user)
        online = true
        await #expect(throws: PhotoAccount.Failure.expired) { try await account.token(for: user) }
        #expect(PhotoAccount(service: service).userID == nil)
    }

    @Test func refreshCannotSubstituteAnotherUser() async throws {
        let account = PhotoAccount(service: service) { request in
            let id = request.url?.query == "grant_type=password" ? user : UUID()
            return response(request, id: id)
        }
        try await account.signIn(email: email, password: "synthetic")
        await #expect(throws: PhotoAccount.Failure.expired) {
            try await account.token(for: user, forceRefresh: true)
        }
        #expect(account.userID == nil)
    }
}
