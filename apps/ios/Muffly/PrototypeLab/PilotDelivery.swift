import Foundation

extension PilotReply {
    enum Delivery: String, Codable { case pending, failed, sent }

    // Construct the wire format explicitly. The source prompts and account never enter the detail.
    var detail: [String: Any] {
        [
            "decision": decisionID, "revision": revisionID, "build": build,
            "action": action.rawValue.lowercased(), "variant": variant?.letter as Any? ?? NSNull(),
            "comment": note, "comment_on": commentOn?.letter as Any? ?? NSNull(), "live": live
        ]
    }

    func updating(_ value: Delivery) -> Self {
        var copy = self
        copy.delivery = value
        return copy
    }

    func acknowledgement(_ data: Data) throws -> Delivery {
        struct Response: Decodable {
            let id: UUID
            let sent: Bool
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.id == id else { throw URLError(.badServerResponse) }
        return response.sent ? .sent : .pending
    }

    @MainActor func submit(using api: AccountAPI) async throws -> Delivery {
        guard api.active else { throw CancellationError() }
        let response = try await api.rpc("muffly_prototype_feedback", [
            "p_owner": api.id, "p_request": id.uuidString, "p_detail": detail
        ])
        guard api.active else { throw CancellationError() }
        return try acknowledgement(response)
    }
}
