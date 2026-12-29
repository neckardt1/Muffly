import CoreImage
import Foundation
import IrohLib
import Testing
@testable import Muffly

@MainActor
struct LightingKnownKeyTests {
    @Test func canonicalPublicKeysCreateNativeTickets() throws {
        let id = SecretKey.generate().public()
        let key = id.description
        let mini = try #require(LightingKnownMini(" \(key.uppercased())\n"))
        #expect(mini.id == key)
        #expect(mini.requiresRemoteDiscovery)
        let address = try EndpointTicket.fromString(str: mini.ticket).endpointAddr()
        #expect(address.id() == id)
        #expect(address.directAddresses().isEmpty)
        #expect(address.relayUrl() == nil)
        // The direct-only fallback is a native ticket, not a new wire format.
        let direct = try EndpointTicket.fromAddr(addr: EndpointAddr(id: id, relayUrl: nil, addresses: ["127.0.0.1:47581"])).description
        #expect(LightingKnownMini(direct)?.id == key)
        #expect(LightingKnownMini(direct)?.ticket == direct)
        #expect(LightingKnownMini(direct)?.requiresRemoteDiscovery == false)
        for invalid in [String(key.dropLast()), key + "0", key + "\n0", key.replacingOccurrences(of: "a", with: "g") + "!",
                        "https://example.invalid", String(repeating: "0", count: 4097)] {
            #expect(LightingKnownMini(invalid) == nil)
        }
    }

    @Test func actualQRCodeDecodesOnlyThePublicKey() throws {
        let key = SecretKey.generate().public().description
        let image = try #require(LightingPublicQR.image(key)?.cgImage)
        let decoder = try #require(CIDetector(ofType: CIDetectorTypeQRCode,
                                               context: CIContext(options: [.useSoftwareRenderer: true]),
                                               options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let features = decoder.features(in: CIImage(cgImage: image)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #expect(features == [key])
        #expect(LightingPublicQR.image("not-a-public-key") == nil)
    }

    @Test func remoteDiscoveryNeedsExplicitConsent() throws {
        let owner = UUID()
        defer { try? LightingIdentity.forget(for: owner) }
        let store = LightingStore()
        store.open(owner: owner)
        let previous = try LightingIdentity.load(for: owner)
        #expect(previous.remoteEnabled != true)
        let mini = try #require(LightingKnownMini(SecretKey.generate().public().description))
        store.connectApprovedMini(mini, owner: UUID(), allowRemote: true)
        #expect(!store.busy)
        store.connectApprovedMini(mini, owner: owner)
        #expect(!store.busy)
        #expect(try LightingIdentity.load(for: owner).remoteEnabled != true)
        #expect(try LightingIdentity.load(for: owner).ticket == nil)
        #expect(try LightingIdentity.load(for: owner).phoneID == previous.phoneID)
    }

    @Test(.timeLimit(.minutes(1))) func lateSyntheticReplyCannotPinAfterCancel() async throws {
        let owner = UUID()
        defer { try? LightingIdentity.forget(for: owner) }
        let store = LightingStore()
        store.open(owner: owner)
        let original = try LightingIdentity.load(for: owner)
        let mini = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(), bindAddr: "127.0.0.1:0",
            alpns: [Data("muffin-lighting/1".utf8)], relayMode: .disabled()))
        let local = try #require(mini.boundSockets().first(where: { $0.hasPrefix("127.0.0.1:") }))
        let ticket = try EndpointTicket.fromAddr(addr: EndpointAddr(id: mini.id(), relayUrl: nil, addresses: [local])).description
        let candidate = try #require(LightingKnownMini(ticket))

        func delayedRead() async throws -> (Connection, BiStream, String) {
            let incoming = try #require(await mini.acceptNext())
            let conn = try await incoming.accept().connect()
            let stream = try await conn.acceptBi()
            let data = try await stream.recv().readToEnd(sizeLimit: 65536)
            let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try #require(request["id"] as? String)
            #expect(request["op"] as? String == "getState")
            return (conn, stream, id)
        }
        func reply(_ id: String) -> Data {
            Data("""
            {"v":1,"id":"\(id)","ok":true,"state":{"revision":0,"mode":"fixture","controlEnabled":true,
            "rooms":[],"schedule":{"zone":"UTC","roomIds":[],"sunrise":{"enabled":false,"start":"07:00","durationMin":30},
            "sunset":{"enabled":false,"start":"22:00","durationMin":30}},"status":{"phase":"idle","progress":0,"message":"Synthetic"}}}
            """.utf8)
        }
        do {
            store.connectApprovedMini(candidate, owner: owner)
            let (conn, stream, id) = try await delayedRead()
            // The peer has authenticated and dispatched getState. The fixture
            // intentionally withholds a valid reply until the user cancels.
            #expect(store.keyConnectionPending)
            store.cancelKeyConnection(owner: UUID())
            #expect(store.keyConnectionPending)
            store.cancelKeyConnection(owner: owner)
            #expect(!store.busy && !store.keyConnectionPending)
            // This would have been a successful pin without cancellation.
            try? await stream.send().writeAll(buf: reply(id))
            try? await stream.send().finish()
            _ = await conn.closed()
            try await Task.sleep(for: .milliseconds(100))
            let canceled = try LightingIdentity.load(for: owner)
            #expect(try canceled.phoneID == original.phoneID)
            #expect(canceled.ticket == nil && canceled.remoteEnabled != true)
            #expect(store.miniID == nil && store.confirmed == nil && !store.busy)

            // A second attempt is independent. Once it succeeds, navigation
            // away must not close or erase the authenticated pin.
            store.connectApprovedMini(candidate, owner: owner)
            let (_, second, nextID) = try await delayedRead()
            try await second.send().writeAll(buf: reply(nextID))
            try await second.send().finish()
            for _ in 0..<100 where store.busy {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.miniID == candidate.id && !store.keyConnectionPending)
            store.cancelKeyConnection(owner: owner)
            #expect(store.miniID == candidate.id && store.confirmed != nil)
            #expect(try LightingIdentity.load(for: owner).ticket == ticket)
            store.close()
            try await mini.close()
        } catch {
            store.close()
            try? await mini.close()
            throw error
        }
    }

    @Test func separateAccountAndPendingApprovalCannotBeSilentlyReplaced() throws {
        let a = UUID(), b = UUID()
        defer {
            try? LightingIdentity.forget(for: a)
            try? LightingIdentity.forget(for: b)
        }
        let miniID = SecretKey.generate().public()
        let ticket = try EndpointTicket.fromAddr(addr: EndpointAddr(id: miniID, relayUrl: nil, addresses: ["127.0.0.1:9"])).description
        var identity = try LightingIdentity.load(for: a)
        identity.ticket = ticket
        try identity.store(for: a)
        let store = LightingStore()
        store.open(owner: a)
        store.close()
        let different = try #require(LightingKnownMini(SecretKey.generate().public().description))
        store.connectApprovedMini(different, owner: a, allowRemote: true)
        #expect(!store.busy)
        #expect(try LightingIdentity.load(for: a).ticket == ticket)
        var pending = try LightingIdentity.load(for: b)
        pending.approvalPending = true
        try pending.store(for: b)
        let other = LightingStore()
        other.open(owner: b)
        #expect(other.needsApprovalReview)
        other.connectApprovedMini(different, owner: b, allowRemote: true)
        #expect(!other.busy)
        #expect(try LightingIdentity.load(for: b).ticket == nil)
        #expect(try LightingIdentity.load(for: b).phoneID != identity.phoneID)
    }
}
