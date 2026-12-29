import Foundation
import IrohLib
import LightingPAKE

// Reject non-ASCII before case folding. Unicode casing can turn one
// character into multiple letters or silently accept a lookalike.
struct LightingCode {
    let canonical: String
    var isComplete: Bool { canonical.utf8.count == 10 }
    var grouped: String {
        canonical.count <= 5 ? canonical : String(canonical.prefix(5)) + "-" + canonical.dropFirst(5)
    }

    init?(_ input: String) {
        var bytes = [UInt8]()
        for byte in input.utf8 {
            if (9...13).contains(byte) || byte == 32 || byte == 45 { continue }
            let upper = (97...122).contains(byte) ? byte - 32 : byte
            guard bytes.count < 10, "ABCDEFGHJKLMNPQRSTUVWXYZ".utf8.contains(upper) else { return nil }
            bytes.append(upper)
        }
        canonical = String(decoding: bytes, as: UTF8.self)
    }
}

enum EnrollmentFailure: String, Error {
    case missing = "Choose a nearby Mini and enter its 10-letter code."
    case expired = "Pairing expired or closed. Open a new code on the Mini."
    case canceled = "Pairing canceled. No Mini saved on this iPhone."
    case unavailable = "Can’t reach this Mini. Check your Wi-Fi and Local Network access, then open a new code."
    case busy = "The Mini is busy. Wait a few seconds before trying again."
    case invalid = "The code or Mini identity didn’t match. Check both and try again."
    case rejected = "The Mini rejected pairing. Open a new code and try again."
    case interrupted = "Pairing wasn’t confirmed. Check the Mini’s approved phones before trying again."
    case keychain = "Couldn’t access this iPhone’s lighting key. Unlock your phone and try again."
    case protocolError = "This Mini sent an unexpected pairing response."
}

// The opaque Botan context never crosses the wire. Only generate confirmP
// after process_message has accepted the verifier's share and confirmation.
private final class LightingProver: @unchecked Sendable {
    private let state: OpaquePointer
    let share: Data

    init(code: String, salt: Data, context: Data) throws {
        guard let normalized = LightingCode(code), normalized.isComplete else { throw EnrollmentFailure.missing }
        var letters = Array(normalized.canonical.utf8)
        defer { letters.resetBytes(in: letters.indices) }
        var bytes = [UInt8](repeating: 0, count: 65)
        guard let state = lighting_start(letters, letters.count, Array(salt), salt.count,
                                         Array(context), context.count, &bytes, 65) else {
            throw EnrollmentFailure.protocolError
        }
        self.state = state
        share = Data(bytes)
    }

    deinit { lighting_destroy(state) }

    func confirm(_ response: Data) throws -> Data {
        var proof = [UInt8](repeating: 0, count: 32)
        guard lighting_confirm(state, Array(response), response.count, &proof, 32) == 1 else {
            throw EnrollmentFailure.invalid
        }
        return Data(proof)
    }
}

enum LightingEnrollment {
    static let alpn = Data("muffin-lighting-pair/2".utf8)
    static let limit = 4096

    struct Frame: Encodable {
        let v = 2
        let op: String
        var share: Data?
        var confirmation: Data?
    }

    struct Reply: Decodable {
        let v: Int
        let ok: Bool
        let error, window, salt, response: String?
        let expiresAt: Int64?
        let paired: Bool?

        static func parse(_ data: Data) throws -> Self {
            guard data.count <= limit, let reply = try? JSONDecoder().decode(Self.self, from: data),
                  reply.v == 2 else { throw EnrollmentFailure.protocolError }
            guard reply.ok && reply.error == nil else {
                throw reply.error == "busy" ? EnrollmentFailure.busy : EnrollmentFailure.rejected
            }
            return reply
        }
    }

    static func decode(_ field: String?, size: Int) throws -> Data {
        guard let field, let data = Data(base64Encoded: field), data.count == size,
              data.base64EncodedString() == field else { throw EnrollmentFailure.protocolError }
        return data
    }

    static func context(window: Data, salt: Data, phone: Data, mini: Data) throws -> Data {
        guard window.count == 16, salt.count == 16, phone.count == 32, mini.count == 32 else {
            throw EnrollmentFailure.protocolError
        }
        return alpn + Data([0]) + window + salt + phone + mini
    }

    static func checkDeadline(_ expiry: Int64, now: Date = .now) throws {
        try Task.checkCancellation()
        guard TimeInterval(expiry) > now.timeIntervalSince1970 else { throw EnrollmentFailure.expired }
    }

    @MainActor
    static func exchange(code: String, phone: Data, mini: Data,
                         beforeConfirmation: () throws -> Void,
                         send: (Frame) async throws -> Reply) async throws {
        let hello = try await send(Frame(op: "begin"))
        guard let expiry = hello.expiresAt else { throw EnrollmentFailure.protocolError }
        try checkDeadline(expiry)
        let salt = try decode(hello.salt, size: 16)
        let binding = try context(window: decode(hello.window, size: 16), salt: salt, phone: phone, mini: mini)
        // Argon2id is memory intensive. Keep the iPhone responsive while
        // deriving the secret, and check cancellation again before sending.
        let prover = try await Task.detached(priority: .userInitiated) {
            try LightingProver(code: code, salt: salt, context: binding)
        }.value
        try checkDeadline(expiry)
        let reply = try await send(Frame(op: "prove", share: prover.share))
        try checkDeadline(expiry)
        let proof = try prover.confirm(decode(reply.response, size: 97))
        try checkDeadline(expiry)
        // The Mini can authorize the phone as soon as this proof arrives.
        // Record uncertainty before any part of the proof leaves the phone.
        try beforeConfirmation()
        try checkDeadline(expiry)
        do {
            let receipt = try await send(Frame(op: "confirm", confirmation: proof))
            guard receipt.paired == true else { throw EnrollmentFailure.interrupted }
        } catch {
            throw EnrollmentFailure.interrupted
        }
        try Task.checkCancellation()
    }
}
