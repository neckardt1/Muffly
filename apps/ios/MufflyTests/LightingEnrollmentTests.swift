import Foundation
import IrohLib
import Testing
@testable import Muffly

@MainActor
struct LightingEnrollmentTests {
    private typealias ProtocolV2 = LightingEnrollment
    private let window = Data(16..<32)
    private let salt = Data(0..<16)
    private let phone = Data(32..<64)
    private let mini = Data(64..<96)

    @Test func alphabeticCodesAreStrictASCIIWithOptionalGrouping() throws {
        for input in ["ABCDEFGHJK", "abcde-fghjk", " AbCde fGHJK ", "a-b\tC\nd\re\u{B}f\u{C}ghjK"] {
            let parsed = try #require(LightingCode(input))
            #expect(parsed.isComplete)
            #expect(parsed.canonical == "ABCDEFGHJK")
            #expect(parsed.grouped == "ABCDE-FGHJK")
        }
        #expect(LightingCode("a")?.isComplete == false)
        #expect(LightingCode("abcdefghj")?.isComplete == false)
        #expect(LightingCode("  --")?.isComplete == false)
        for invalid in ["012345678901", "ABCDE1GHJK", "ABCDEiGHJK", "ABCDEOGHJK", "ABCDEFGHJKL",
                        "ABCDE–FGHJK", "ABCDÉFGHJK", "ßCDEFGHJK", "ＡBCDEFGHJK", "ABCDEFＧHJK",
                        "ABCDE\u{a0}FGHJK", "ABCDE\u{200b}FGHJK", "ABCDE_FGHJK"] {
            #expect(LightingCode(invalid) == nil)
        }
    }

    @Test func discoveryIsOnlyABoundedAddressHint() {
        #expect(NearbyMini.hint(["v":"2","n":"2","t1":"two","t0":"one"]) == "onetwo")
        for malformed in [
            ["v":"1","n":"1","t0":"t"],
            ["v":"2","n":"0"],
            ["v":"2","n":"17"],
            ["v":"2","n":"2","t0":"partial"],
            ["v":"2","n":"1","t0":"a b"],
            ["v":"2","n":"1","t0":String(repeating: "x", count: 201)]
        ] {
            #expect(NearbyMini.hint(malformed) == nil)
        }
        for valid in ["10.20.30.40:1", "192.168.20.1:1234", "172.16.0.2:65535", "172.31.0.1:80"] {
            #expect(LightingPeer.enrollmentRoute(valid))
        }
        for invalid in ["0.0.0.0:1", "192.0.2.1:80", "172.15.0.1:1", "172.32.0.1:1", "192.168.1.1:0",
                        "10.0.0.1:65536", "example.invalid:1", "[ff02::1]:5353"] {
            #expect(!LightingPeer.enrollmentRoute(invalid))
        }
    }

    @Test func idOnlyTicketsAreOperationalPinsNotEnrollmentRoutes() throws {
        let id = SecretKey.generate().public()
        let address = EndpointAddr(id: id, relayUrl: nil, addresses: [])
        let ticket = try EndpointTicket.fromAddr(addr: address).description
        let pin = try LightingPeer.address(ticket)
        #expect(pin.id() == id)
        #expect(pin.directAddresses().isEmpty && pin.relayUrl() == nil)
        #expect(throws: EnrollmentFailure.missing) { try LightingPeer.pairingAddress(ticket) }

        let lan = EndpointAddr(id: id, relayUrl: nil, addresses: ["192.168.1.4:47581"])
        let oldTicket = try EndpointTicket.fromAddr(addr: lan).description
        #expect(try LightingPeer.address(oldTicket).id() == id)
        #expect(try LightingPeer.pairingAddress(oldTicket).id() == id)

        let relayed = EndpointAddr(id: id, relayUrl: "https://example.invalid/", addresses: ["192.168.1.4:47581"])
        let remoteTicket = try EndpointTicket.fromAddr(addr: relayed).description
        #expect(throws: EnrollmentFailure.missing) { try LightingPeer.pairingAddress(remoteTicket) }
    }

    @Test func contextHasBothAuthenticatedIDsInRoleOrder() throws {
        let binding = try ProtocolV2.context(window: window, salt: salt, phone: phone, mini: mini)
        var expected = Data("muffin-lighting-pair/2\0".utf8)
        expected.append(window)
        expected.append(salt)
        expected.append(phone)
        expected.append(mini)
        #expect(binding == expected)
        #expect(binding.count == 119)
        #expect(try binding != ProtocolV2.context(window: window, salt: salt, phone: mini, mini: phone))
        #expect(throws: EnrollmentFailure.protocolError) {
            try ProtocolV2.context(window: window, salt: salt, phone: phone.dropLast(), mini: mini)
        }
    }

    @Test func requestsNeverIncludeCodeOrIdentity() throws {
        let proof = Data(repeating: 1, count: 32)
        let frames: [(ProtocolV2.Frame, Set<String>)] = [
            (.init(op: "begin"), ["v", "op"]),
            (.init(op: "prove", share: Data(repeating: 2, count: 65)), ["v", "op", "share"]),
            (.init(op: "confirm", confirmation: proof), ["v", "op", "confirmation"])
        ]
        for (frame, keys) in frames {
            let bytes = try JSONEncoder().encode(frame)
            let payload = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            #expect(Set(payload.keys) == keys)
            #expect(payload["op"] as? String == frame.op)
            #expect(payload["v"] as? Int == 2)
        }
        #expect(try ProtocolV2.decode(proof.base64EncodedString(), size: 32) == proof)
        #expect(throws: EnrollmentFailure.protocolError) { try ProtocolV2.decode("YQ", size: 1) }
        #expect(throws: EnrollmentFailure.protocolError) { try ProtocolV2.decode("YQ==", size: 16) }
    }

    @Test func rejectsMalformedOrBusyResponses() {
        for bytes in [
            Data(#"{"ok":true,"v":1}"#.utf8),
            Data(repeating: 32, count: 4097),
            Data("bad".utf8)
        ] {
            #expect(throws: EnrollmentFailure.protocolError) { try ProtocolV2.Reply.parse(bytes) }
        }
        #expect(throws: EnrollmentFailure.busy) {
            try ProtocolV2.Reply.parse(Data(#"{"v":2,"ok":false,"error":"busy"}"#.utf8))
        }
        #expect(throws: EnrollmentFailure.rejected) {
            try ProtocolV2.Reply.parse(Data(#"{"v":2,"ok":false,"error":"rejected","paired":true}"#.utf8))
        }
    }

    @Test func expiredWindowStopsBeforePasswordProcessing() async throws {
        var sent: [String] = []
        do {
            try await ProtocolV2.exchange(code: "", phone: phone, mini: mini, beforeConfirmation: {
                Issue.record("Expired enrollment marked for approval")
            }) { request in
                sent.append(request.op)
                return try ProtocolV2.Reply.parse(Data(#"{"v":2,"ok":true,"expiresAt":1}"#.utf8))
            }
            Issue.record("Expired enrollment unexpectedly succeeded")
        } catch EnrollmentFailure.expired {}
        #expect(sent == ["begin"])
        let now = Date(timeIntervalSince1970: 100)
        #expect(throws: EnrollmentFailure.expired) { try ProtocolV2.checkDeadline(100, now: now) }
        try ProtocolV2.checkDeadline(101, now: now)
    }

    @Test func canceledBeforeApprovalIsSafeToRetry() throws {
        let owner = UUID()
        defer { try? LightingIdentity.forget(for: owner) }
        let store = LightingStore()
        store.open(owner: owner)
        store.cancelPairing()
        #expect(store.pairingFailure == .canceled)
        #expect(!store.needsApprovalReview)
        let identity = try LightingIdentity.load(for: owner)
        #expect(identity.ticket == nil)
        #expect(identity.approvalPending == nil)
        #expect(try identity.phoneID == store.phoneID)
    }

    @Test func lostReceiptRequiresReviewAcrossRelaunchUntilIdentityIsReplaced() throws {
        let owner = UUID()
        defer { try? LightingIdentity.forget(for: owner) }
        var pending = try LightingIdentity.load(for: owner)
        let id = try pending.phoneID
        pending.approvalPending = true
        try pending.store(for: owner)
        let store = LightingStore()
        store.open(owner: owner)
        store.cancelPairing()
        #expect(store.pairingFailure == .interrupted)
        #expect(store.needsApprovalReview)
        #expect(!store.canSave)
        #expect(store.miniID == nil)
        #expect(try LightingIdentity.load(for: owner).ticket == nil)
        let reopened = LightingStore()
        reopened.open(owner: owner)
        #expect(reopened.needsApprovalReview)
        #expect(reopened.phoneID == id)
        reopened.forget(owner: owner)
        #expect(!reopened.needsApprovalReview)
        #expect(!reopened.phoneID.isEmpty)
        #expect(reopened.phoneID != id)
        #expect(try LightingIdentity.load(for: owner).approvalPending == nil)
    }

    @Test func remoteConsentIsOwnerScopedAndPreservesExistingPin() throws {
        let owner = UUID(), other = UUID()
        defer {
            try? LightingIdentity.forget(for: owner)
            try? LightingIdentity.forget(for: other)
        }
        var identity = try LightingIdentity.load(for: owner)
        let originalPhone = try identity.phoneID
        let mini = SecretKey.generate().public()
        let ticket = try EndpointTicket.fromAddr(addr: EndpointAddr(id: mini, relayUrl: nil, addresses: ["127.0.0.1:1"])).description
        identity.ticket = ticket
        try identity.store(for: owner)
        let legacy = try LightingIdentity.load(for: owner)
        #expect(legacy.remoteEnabled == nil)
        let store = LightingStore()
        store.open(owner: owner)
        store.close()
        #expect(!store.remoteEnabled)
        store.setRemoteEnabled(true, owner: other)
        #expect(!store.remoteEnabled)
        store.setRemoteEnabled(true, owner: owner)
        store.close()
        #expect(store.remoteEnabled)
        let enabled = try LightingIdentity.load(for: owner)
        #expect(enabled.remoteEnabled == true)
        #expect(try enabled.phoneID == originalPhone)
        #expect(enabled.ticket == ticket)
        #expect(try LightingIdentity.load(for: other).remoteEnabled == nil)
        let reopened = LightingStore()
        reopened.open(owner: owner)
        reopened.close()
        #expect(reopened.remoteEnabled)
        reopened.setRemoteEnabled(false, owner: owner)
        reopened.close()
        let disabled = try LightingIdentity.load(for: owner)
        #expect(disabled.remoteEnabled == false)
        #expect(try disabled.phoneID == originalPhone)
        #expect(disabled.ticket == ticket)
    }

}
