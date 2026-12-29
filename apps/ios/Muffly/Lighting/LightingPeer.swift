import Foundation
import IrohLib
import Network
import Security

struct LightingIdentity: Codable {
    let secret: Data
    var ticket: String?
    // Absent on existing identities. A pending approval is never a pin.
    var approvalPending: Bool?

    var phoneID: String {
        get throws { try SecretKey.fromBytes(bytes: secret).public().description }
    }

    private static func query(_ owner: UUID?) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.neckardt.Muffly.lighting.v1",
         kSecAttrAccount as String: owner?.uuidString ?? "local"]
    }

    static func load(for owner: UUID?) throws -> Self {
        var query = query(owner)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound {
            let identity = Self(secret: SecretKey.generate().toBytes())
            try identity.store(for: owner)
            return identity
        }
        guard result == errSecSuccess, let data = item as? Data else { throw LightingFailure.keychain }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func store(for owner: UUID?) throws {
        var query = Self.query(owner)
        let attributes = [kSecValueData as String: try JSONEncoder().encode(self) as Any,
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            query.merge(attributes) { _, new in new }
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw LightingFailure.keychain }
        } else if result != errSecSuccess {
            throw LightingFailure.keychain
        }
    }

    static func forget(for owner: UUID?) throws {
        let result = SecItemDelete(query(owner) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw LightingFailure.keychain }
    }
}

@MainActor
final class LightingPeer {
    private static let alpn = Data("muffin-lighting/1".utf8)
    private var endpoint: Endpoint?
    private var connection: Connection?
    private var closed = false

    static func address(_ ticket: String) throws -> EndpointAddr {
        guard !ticket.isEmpty, ticket.utf8.count <= 4096,
              let addr = try? EndpointTicket.fromString(str: ticket).endpointAddr(),
              addr.relayUrl() != nil || !addr.directAddresses().isEmpty else { throw LightingFailure.pairing }
        return addr
    }

    static func pairingAddress(_ ticket: String) throws -> EndpointAddr {
        let hint = try address(ticket)
        // A discovery record is unauthenticated. Never adopt a relay from it.
        let addresses = hint.directAddresses()
        guard hint.relayUrl() == nil, !addresses.isEmpty, addresses.allSatisfy(enrollmentRoute) else {
            throw EnrollmentFailure.missing
        }
        return hint
    }

    // The Mini advertises private IPv4 only. The simulator fixture runs on
    // the same Mac and publishes loopback addresses instead.
    static func enrollmentRoute(_ address: String) -> Bool {
        guard let colon = address.lastIndex(of: ":"), let port = UInt16(address[address.index(after: colon)...]),
              port != 0 else { return false }
        let host = String(address[..<colon])
        #if targetEnvironment(simulator) || os(macOS)
        if host == "127.0.0.1" || host == "[::1]" { return true }
        #endif
        guard let bytes = IPv4Address(host)?.rawValue else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    var route: String? {
        guard let path = connection?.paths().first(where: \.isSelected) else { return nil }
        return path.isRelay ? "Iroh relay" : "Direct"
    }

    func close() {
        closed = true
        try? connection?.close(errorCode: 0, reason: Data())
        connection = nil
        if let endpoint { Task { try? await endpoint.close() } }
        endpoint = nil
    }

    // Cancelling a Swift task alone doesn't interrupt a pending UniFFI read.
    private func deadline(_ seconds: Int) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            close()
        }
    }

    private func connect(_ identity: LightingIdentity, pairing: Bool = false) async throws -> Connection {
        if let connection, connection.closeReason() == nil { return connection }
        let ticket = identity.ticket ?? ""
        let addr = try pairing ? Self.pairingAddress(ticket) : Self.address(ticket)
        let timeout = deadline(15)
        defer { timeout.cancel() }
        if endpoint == nil {
            let bound = try await Endpoint.bind(options: EndpointOptions(
                preset: presetMinimal(), secretKey: identity.secret,
                relayMode: addr.relayUrl() == nil ? .disabled() : .defaultMode()))
            guard !closed else {
                try? await bound.close()
                throw LightingFailure.timeout
            }
            endpoint = bound
        }
        guard let endpoint else { throw LightingFailure.offline }
        let conn = try await endpoint.connect(addr: addr, alpn: pairing ? LightingEnrollment.alpn : Self.alpn)
        guard !closed, conn.remoteId() == addr.id() else {
            try? conn.close(errorCode: 0, reason: Data())
            throw LightingFailure.offline
        }
        connection = conn
        return conn
    }

    // Each attempt owns a fresh endpoint and connection. Enrollment never
    // reuses a schedule connection or supplies its own public IDs in JSON.
    func enroll(identity: LightingIdentity, ticket: String, code: String,
                beforeConfirmation: () throws -> Void) async throws {
        guard identity.ticket == nil, identity.approvalPending != true, endpoint == nil, !closed else {
            throw EnrollmentFailure.rejected
        }
        var candidate = identity
        candidate.ticket = ticket
        defer { close() }
        do {
            let conn = try await connect(candidate, pairing: true)
            guard let endpoint else { throw EnrollmentFailure.unavailable }
            let timeout = deadline(30)
            defer { timeout.cancel() }
            try await LightingEnrollment.exchange(code: code, phone: endpoint.id().toBytes(),
                                                   mini: conn.remoteId().toBytes(),
                                                   beforeConfirmation: beforeConfirmation) { frame in
                let bytes = try JSONEncoder().encode(frame)
                guard bytes.count <= LightingEnrollment.limit else { throw EnrollmentFailure.protocolError }
                let data = try await self.stream(conn, bytes, limit: LightingEnrollment.limit)
                return try LightingEnrollment.Reply.parse(data)
            }
        } catch let failure as EnrollmentFailure {
            throw failure
        } catch {
            // A transport timeout does not tell us whether the code expired.
            // Only the advertised deadline or a withdrawn window establishes that.
            throw EnrollmentFailure.unavailable
        }
    }

    private func stream(_ conn: Connection, _ bytes: Data, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw LightingFailure.timeout }
        let stream = try await conn.openBi()
        try Task.checkCancellation()
        guard !closed else { throw LightingFailure.timeout }
        let send = stream.send()
        try await send.writeAll(buf: bytes)
        try await send.finish()
        let data = try await stream.recv().readToEnd(sizeLimit: UInt32(limit))
        guard !closed else { throw LightingFailure.timeout }
        return data
    }

    func perform(_ request: LightingRequest, as identity: LightingIdentity) async throws -> LightingState {
        let bytes = try JSONEncoder().encode(request)
        guard bytes.count <= LightingRequest.limit else { throw LightingFailure.invalid }
        do {
            let conn = try await connect(identity)
            let timeout = deadline(10)
            defer { timeout.cancel() }
            let data = try await stream(conn, bytes, limit: LightingRequest.limit)
            return try request.response(data)
        } catch {
            if closed { throw LightingFailure.timeout }
            throw error as? LightingFailure ?? LightingFailure.offline
        }
    }
}
