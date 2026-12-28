import Foundation
import Testing
@testable import Muffly

@MainActor
struct TaskCaptureTests {
    @Test func lostReplyReusesPrivateInboxRequest() async throws {
        let owner = UUID(), inbox = UUID(), household = UUID(), receipt = UUID()
        var writes = [Data]()
        let title = try await TaskCapture.add("  Call Sam tomorrow\n", owner: owner) { user, name, args in
            #expect(user == owner)
            #expect(args["p_actor"] as? String == owner.uuidString.lowercased())
            if name == "tasks_read" {
                return Data("""
                {"lists":[{"kind":"household","id":"\(household)"},{"kind":"private","id":"\(inbox)"}]}
                """.utf8)
            }
            #expect(name == "tasks_create")
            #expect(args["p_list"] as? String == inbox.uuidString.lowercased())
            #expect(UUID(uuidString: args["p_request"] as? String ?? "") != nil)
            let fields = try #require(args["p_fields"] as? [String: Any])
            #expect(fields["title"] as? String == "Call Sam tomorrow")
            for key in ["plannedDate","plannedTime","deadlineDate","deadlineTime","showAfterDate","showAfterTime"] {
                #expect(fields[key] is NSNull)
            }
            writes.append(try JSONSerialization.data(withJSONObject: args, options: .sortedKeys))
            if writes.count == 1 { throw URLError(.networkConnectionLost) }
            return try JSONEncoder().encode(receipt)
        }
        #expect(title == "Call Sam tomorrow")
        #expect(writes.count == 2)
        #expect(writes.first == writes.last)
    }

    @Test func noImplicitHouseholdOrUnconfirmedSuccess() async {
        for (owner, text, expected) in [(nil as UUID?, "Task", TaskCapture.Failure.signedOut),
                                       (UUID(), "  ", .empty), (UUID(), "Task", .noInbox)] {
            await #expect(throws: expected) {
                try await TaskCapture.add(text, owner: owner) { _, name, _ in
                    #expect(name == "tasks_read" && expected == .noInbox)
                    return Data("""
                    {"lists":[{"kind":"household","id":"\(UUID())"}]}
                    """.utf8)
                }
            }
        }
        await #expect(throws: TaskCapture.Failure.offline) {
            try await TaskCapture.add("Call Sam", owner: UUID()) { _, name, _ in
                #expect(name == "tasks_read")
                throw URLError(.notConnectedToInternet)
            }
        }
        await #expect(throws: TaskCapture.Failure.unconfirmed) {
            try await TaskCapture.add("Call Sam", owner: UUID()) { _, name, _ in
                if name == "tasks_read" {
                    return Data("""
                    {"lists":[{"kind":"private","id":"\(UUID())"}]}
                    """.utf8)
                }
                return Data("null".utf8)
            }
        }
    }
}
