// Compile with the actual Muffly LightingPeer. The Node fixture creates only
// disposable keys and fake lights; this probe never uses the phone Keychain.
import Foundation
import IrohLib

@main struct RemoteProbe {
    @MainActor static func main() async throws {
        umask(0o077)
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        let raw = try Data(contentsOf: dir.appendingPathComponent("remote.json"))
        let tickets = try JSONDecoder().decode([String: String].self, from: raw)
        var phone = LightingIdentity(secret: SecretKey.generate().toBytes())
        try Data(phone.phoneID.utf8).write(to: dir.appendingPathComponent("phone-id.txt"),
                                          options: .withoutOverwriting)
        // Old records and explicit opt-out must fail on a stale or absent
        // address even though this synthetic Mini is publicly discoverable.
        func localOnlyFailure(_ ticket: String, consent: Bool?) async throws {
            phone.ticket = ticket
            phone.remoteEnabled = consent
            let peer = LightingPeer()
            defer { peer.close() }
            do {
                _ = try await peer.perform(LightingRequest(), as: phone)
                preconditionFailure("Local-only identity used remote discovery")
            } catch let failure as LightingFailure {
                precondition(failure == .offline || failure == .timeout)
                print("Local-only stale or ID-only route rejected (consent: \(String(describing: consent)))")
            }
        }
        try await localOnlyFailure(tickets["old"]!, consent: nil)
        try await localOnlyFailure(tickets["pin"]!, consent: false)
        for key in ["direct", "old", "pin"] {
            phone.remoteEnabled = key == "direct" ? nil : true
            phone.ticket = tickets[key]!
            let peer = LightingPeer()
            let start = Date()
            do {
                let state = try await peer.perform(LightingRequest(), as: phone)
                precondition(state.mode == .fixture && state.revision == 0)
                print("\(key) worked in \(Date().timeIntervalSince(start))s over \(peer.route ?? "unknown")")
                if key == "direct" { precondition(peer.route == "Direct") }
            } catch {
                peer.close()
                throw error
            }
            peer.close()
            try await Task.sleep(for: .milliseconds(400))
        }
        try await localOnlyFailure(tickets["old"]!, consent: false)
        phone.remoteEnabled = true
        // Even when a supplied socket reaches the real synthetic Mini, a
        // different pinned key must never authenticate or fall back to that Mini.
        phone.ticket = tickets["wrong"]!
        let wrongPeer = LightingPeer()
        defer { wrongPeer.close() }
        do {
            _ = try await wrongPeer.perform(LightingRequest(), as: phone)
            preconditionFailure("Wrong Mini identity was accepted")
        } catch let failure as LightingFailure {
            precondition(failure == .offline || failure == .timeout)
            print("Wrong identity rejected without a request")
        }
    }
}
