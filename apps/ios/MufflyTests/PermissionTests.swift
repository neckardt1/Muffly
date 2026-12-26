import Foundation
import Testing
import UserNotifications
@testable import Muffly

struct PermissionTests {
    @Test func unrequestedPermissionIsDifferentFromDenial() {
        #expect(!UNAuthorizationStatus.notDetermined.canNotify)
        #expect(!UNAuthorizationStatus.denied.canNotify)
        #expect(UNAuthorizationStatus.notDetermined.permissionLabel != UNAuthorizationStatus.denied.permissionLabel)
        #expect(UNAuthorizationStatus.authorized.canNotify)
        #expect(UNAuthorizationStatus.provisional.canNotify)
        #expect(UNAuthorizationStatus.ephemeral.canNotify)
    }

    @Test func remoteTapAcceptsOnlyAnOpaqueDotNotice() {
        let id = UUID().uuidString
        let fields: [AnyHashable: Any] = ["muffly": "dot", "dotNotice": id, "target": "photos",
            "dotOwner": UUID().uuidString, "custom": true, "aps": ["alert": ["body": "Test"]]]
        #expect(PushAction.remote(fields) == .dot(id))
        #expect(PushAction.remote(["muffly": "dot", "dotNotice": 123, "device": id]) == .unknown)
        #expect(PushAction.remote(["reviewOwner": id]) == .unknown)
        #expect(PushAction.remote(["muffly": "photos", "device": id]) == .device("photos", id, nil))
    }

    @MainActor @Test func activationCanOnlyConsumeTheLatestTap() async throws {
        let phone = PushDevice()
        phone.enqueue(.dot(UUID().uuidString))
        let first = try #require(phone.pendingTap?.id)
        phone.enqueue(.unknown)
        let next = try #require(phone.pendingTap?.id)
        #expect(next != first)
        await phone.resolvePendingTap(first)
        #expect(phone.pendingTap?.id == next)
        phone.cancelPendingTap()
        await phone.resolvePendingTap(next)
        #expect(phone.pendingTap == nil)
        #expect(phone.destination == nil)
    }

    @Test func pushNeedsMatchingReceiptIncludingWhenItArrivesBeforeTheReply() {
        var test = PushTest()
        let first = UUID(), second = UUID()
        test.queued(first)
        test.arrived(UUID())
        #expect(test.state == .queued(first))
        test.arrived(first)
        #expect(test.state == .received)
        test.queued(first)
        #expect(test.state == .received)
        test.queued(second)
        #expect(test.state == .queued(second))
        test.state = .sending
        test.arrived(second)
        test.queued(second)
        #expect(test.state == .received)
        test.arrived(first)
        #expect(test.state == .received)
    }
}
