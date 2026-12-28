import Foundation

enum TaskCapture {
    enum Failure: LocalizedError {
        case signedOut, empty, noInbox, offline, unconfirmed

        var errorDescription: String? {
            switch self {
            case .signedOut: "Open Muffly and sign in to add a task."
            case .empty: "Say a task title to add."
            case .noInbox: "Your private Muffly inbox is unavailable. Open Tasks and try again."
            case .offline: "Connect to the internet to add a Muffly task."
            case .unconfirmed: "Couldn’t confirm the save. Check your connection and Muffly Inbox before trying again."
            }
        }
    }

    private struct Snapshot: Decodable {
        struct List: Decodable { let id: UUID; let kind: String }
        let lists: [List]
    }

    // The same private, unscheduled items that Tasks shows under Inbox.
    @MainActor
    static func add(_ text: String, owner: UUID?,
                    rpc: (UUID, String, [String: Any]) async throws -> Data) async throws -> String {
        guard let owner else { throw Failure.signedOut }
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw Failure.empty }

        let actor = owner.uuidString.lowercased()
        let read: Data
        do {
            read = try await rpc(owner, "tasks_read", ["p_actor": actor])
        } catch let error as URLError where error.code == .notConnectedToInternet {
            throw Failure.offline
        }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: read)
        guard let inbox = snapshot.lists.first(where: { $0.kind == "private" }) else { throw Failure.noInbox }
        let fields: [String: Any] = [
            "title": title, "plannedDate": NSNull(), "plannedTime": NSNull(),
            "deadlineDate": NSNull(), "deadlineTime": NSNull(), "showAfterDate": NSNull(), "showAfterTime": NSNull()
        ]
        let args: [String: Any] = ["p_actor": actor, "p_list": inbox.id.uuidString.lowercased(),
                                   "p_request": UUID().uuidString.lowercased(), "p_fields": fields]
        // Reuse the receipt key if the connection dropped after the server committed.
        let receipt: Data
        do {
            receipt = try await rpc(owner, "tasks_create", args)
        } catch let error as URLError where error.code == .networkConnectionLost || error.code == .timedOut {
            try Task.checkCancellation()
            receipt = try await rpc(owner, "tasks_create", args)
        }
        guard (try? JSONDecoder().decode(UUID.self, from: receipt)) != nil else { throw Failure.unconfirmed }
        return title
    }
}
