// Compile with Muffly's actual client. No Keychain access or persistent test secret.
import Foundation
import IrohLib

@main struct MufflyProbe {
    @MainActor static func main() async throws {
        umask(0o077)
#if ENROLLMENT
        struct Window: Decodable { let code, ticket: String }
        let raw = FileHandle.standardInput.readDataToEndOfFile()
        let window = try JSONDecoder().decode(Window.self, from: raw)
        let ticket = try await discover(expected: window.ticket)
        print("Network.framework discovered the fixture via Bonjour")
        var temp = LightingIdentity(secret: SecretKey.generate().toBytes(), ticket: nil)
        var confirming = false
        try await LightingPeer().enroll(identity: temp, ticket: ticket, code: window.code) {
            precondition(!confirming)
            confirming = true
        }
        precondition(confirming)
        temp.ticket = ticket
        print("Muffly confirmed SPAKE2+ with the Mini")
#else
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        let data = try Data(contentsOf: dir.appendingPathComponent("endpoint.json"))
        let info = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(info["mode"] as? String == "fixture")
        let temp = LightingIdentity(secret: SecretKey.generate().toBytes(), ticket: info["ticket"] as? String)
        try Data(temp.phoneID.utf8).write(to: dir.appendingPathComponent("phone-id.txt"), options: .withoutOverwriting)
#endif
        let peer = LightingPeer()
        defer { peer.close() }
        let initial = try await peer.perform(LightingRequest(), as: temp)
        precondition(initial.revision == 0 && initial.mode == .fixture)
        var settings = initial.schedule
        settings.roomIds = ["bedroom-1", "office"]
        settings.sunrise = .init(enabled: true, start: "06:45", durationMin: 25)
        settings.sunset = .init(enabled: true, start: "22:15", durationMin: 50)
        let edit = LightingRequest(revision: initial.revision, schedule: settings)
        let saved = try await peer.perform(edit, as: temp)
        let check = try await peer.perform(LightingRequest(), as: temp)
        precondition(saved.revision == 1 && saved.schedule == check.schedule && check.schedule == settings)
        do {
            _ = try await peer.perform(edit, as: temp)
            preconditionFailure("Expected stale revision to be rejected")
        } catch LightingFailure.conflict {}
        print("Muffly LightingPeer saved, read back and detected a stale revision via", peer.route ?? "unknown path")
    }
}
