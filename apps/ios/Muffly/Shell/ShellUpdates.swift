import Foundation

// Supabase private Broadcast over the Phoenix v1 JSON protocol. An event
// carries no data or authority. Re-read through the current account on join
// (including after a disconnect) and after each change.
struct ShellUpdates {
    let owner: UUID
    var topic: String { "realtime:muffly:" + owner.uuidString.lowercased() }

    private static let client = URLSession(configuration: .ephemeral, delegate: PhotoRedirectBlocker.shared,
                                           delegateQueue: nil)
    static var request: URLRequest {
        var url = URLComponents(url: PhotoProject.url, resolvingAgainstBaseURL: false)!
        url.scheme = "wss"
        url.path = "/realtime/v1/websocket"
        url.queryItems = [URLQueryItem(name: "vsn", value: "1.0.0"),
                          URLQueryItem(name: "apikey", value: PhotoProject.key)]
        return URLRequest(url: url.url!, timeoutInterval: 20)
    }

    func join(token: String) throws -> String {
        let config: [String: Any] = ["private": true, "broadcast": ["ack": false, "self": false],
                                     "presence": ["enabled": false, "key": ""], "postgres_changes": []]
        let data = try JSONSerialization.data(withJSONObject: [
            "topic": topic, "event": "phx_join", "ref": "1", "join_ref": "1",
            "payload": ["config": config, "access_token": token]
        ])
        return String(decoding: data, as: UTF8.self)
    }

    enum Signal { case joined, changed, heartbeat, closed }
    func signal(_ text: String) -> Signal? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let event = message["event"] as? String, let source = message["topic"] as? String else { return nil }
        let payload = message["payload"] as? [String: Any]
        let status = payload?["status"] as? String
        if source == "phoenix", event == "phx_reply", status == "ok" { return .heartbeat }
        guard source == topic else { return nil }
        if event == "phx_error" || event == "phx_close" || status == "error" { return .closed }
        if event == "phx_reply", status == "ok", message["ref"] as? String == "1" { return .joined }
        if event == "broadcast", payload?["event"] as? String == "changed" { return .changed }
        return nil
    }

    @MainActor
    func watch(_ account: PhotoAccount, refresh: () async -> Void) async {
        // Keep listening through a slow read or PhotoKit prompt. A burst of
        // changes needs at most one more fetch after the current one.
        let (changes, output) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listener = Task {
            defer { output.finish() }
            var delay = 3
            while !Task.isCancelled && account.userID == owner {
                do {
                    try await listen(account) {
                        delay = 3
                        output.yield()
                    }
                } catch {
                    guard !Task.isCancelled, account.userID == owner else { return }
                    if delay == 60 { output.yield() } // foreground fallback if WebSockets are blocked
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(60, delay * 3)
                }
            }
        }
        defer { listener.cancel() }
        output.yield()
        for await _ in changes {
            guard !Task.isCancelled, account.userID == owner else { return }
            await refresh()
        }
    }

    @MainActor private final class Channel {
        var joined = false
        var waiting = false
    }

    @MainActor
    private func listen(_ account: PhotoAccount, changed: () -> Void) async throws {
        let token = try await account.token(for: owner)
        let socket = Self.client.webSocketTask(with: Self.request)
        try await withTaskCancellationHandler {
            socket.resume()
            let channel = Channel()
            let heartbeat = Task {
                defer { socket.cancel() }
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(25))
                    // Rejoin with a fresh ticket after a Keychain rotation.
                    guard channel.joined, !channel.waiting, try await account.token(for: owner) == token else { return }
                    channel.waiting = true
                    try await socket.send(.string(#"{"topic":"phoenix","event":"heartbeat","payload":{},"ref":"2"}"#))
                }
            }
            defer { heartbeat.cancel(); socket.cancel() }
            try await socket.send(.string(join(token: token)))
            while !Task.isCancelled && account.userID == owner {
                guard case .string(let text) = try await socket.receive() else { continue }
                switch signal(text) {
                case .joined: channel.joined = true; changed()
                case .changed: if channel.joined { changed() }
                case .heartbeat: channel.waiting = false
                case .closed: throw URLError(.networkConnectionLost)
                case nil: break
                }
            }
        } onCancel: { socket.cancel() }
    }
}
