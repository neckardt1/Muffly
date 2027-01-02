#if DEBUG || MUFFLY_EVIDENCE_CANARY
import Foundation

// The only persistent detail-check state is the identity required to
// withdraw one offer. No credentials, observations, previews or grant epoch.
// The account directory is already excluded from backup by ImportHistory.
@MainActor
struct EvidenceStopJournal {
    let owner: UUID
    let path: URL

    init(_ history: ImportHistory) {
        owner = history.owner
        path = history.directory.appendingPathComponent("pending-detail-stop.json")
    }

    func pending() throws -> SupabasePhotoService.EvidenceOffer? {
        let data: Data
        do { data = try Data(contentsOf: path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let offer = try JSONDecoder().decode(SupabasePhotoService.EvidenceOffer.self, from: data)
        guard offer.owner == owner else { throw CancellationError() }
        return offer
    }

    func remember(_ offer: SupabasePhotoService.EvidenceOffer) throws {
        guard owner == offer.owner, try pending() == nil else { throw CancellationError() }
        try JSONEncoder().encode(offer).write(to: path, options: [.atomic, .completeFileProtection])
    }

    func confirmed(_ offer: SupabasePhotoService.EvidenceOffer) throws {
        // A late reply from an old model cannot remove another retry.
        guard try pending() == offer else { return }
        try FileManager.default.removeItem(at: path)
    }
}

#if DEBUG
/// Only intercepted test sessions may exercise this protocol in ordinary Debug builds.
protocol SyntheticEvidenceTransport: AnyObject {}
#endif

extension SupabasePhotoService {
    struct EvidenceOffer: Codable, Equatable {
        let owner, batch, nonce: UUID
        let origin: String
    }

    struct EvidenceGrant {
        let offer: EvidenceOffer
        let epoch: UUID
        var owner: UUID { offer.owner }
        var batch: UUID { offer.batch }
        let until: ContinuousClock.Instant
    }

    /// Preparing an offer never authorizes a measurement. The same foreground
    /// import must still be current when approval is dispatched.
    func prepareEvidence(batch: UUID) async throws -> EvidenceOffer {
        guard let origin = evidenceOrigin else { throw CancellationError() }
        let result = try await permission(batch, "prepare")
        guard let nonce = result.nonce else { throw PhotoServiceError.invalidResponse }
        return EvidenceOffer(owner: userID, batch: batch, nonce: nonce, origin: origin)
    }

    enum ConsentError: Error { case confirmationUnknown }

    func approveEvidence(_ offer: EvidenceOffer, stillAuthorized: @escaping @MainActor () -> Bool) async throws -> EvidenceGrant {
        guard userID == offer.owner, evidenceOrigin == offer.origin, stillAuthorized() else { throw CancellationError() }
        let start = ContinuousClock.now
        var dispatching = false
        do {
            let reply = try await permission(offer.batch, "approve", offer.nonce) {
                dispatching = stillAuthorized()
                return dispatching
            }
            guard let epoch = reply.epoch, let ttl = reply.ttl, (1...600).contains(ttl) else {
                throw PhotoServiceError.invalidResponse
            }
            let until = start.advanced(by: .seconds(ttl))
            guard !Task.isCancelled, stillAuthorized(), until > .now else { throw CancellationError() }
            return EvidenceGrant(offer: offer, epoch: epoch, until: until)
        } catch {
            // No automatic replay. Withdraw by the original offer even if the server reply was lost.
            if dispatching { throw ConsentError.confirmationUnknown }
            throw error
        }
    }

    /// May also be used to withdraw a pending offer or an acknowledgement
    /// lost in transit. No local success substitutes for server confirmation.
    func withdrawEvidence(_ offer: EvidenceOffer) async throws {
        guard userID == offer.owner, evidenceOrigin == offer.origin else { throw CancellationError() }
        guard try await permission(offer.batch, "revoke", offer.nonce).revoked == true
        else { throw PhotoServiceError.invalidResponse }
    }

    private struct PermissionReply: Decodable {
        let nonce, epoch: UUID?
        let ttl: Int?
        let revoked: Bool?
    }

    private func permission(_ batch: UUID, _ action: String, _ nonce: UUID? = nil,
                            _ current: @escaping @MainActor () -> Bool = { true }) async throws -> PermissionReply {
        struct Request: Encodable {
            let p_owner, p_batch: UUID
            let p_action: String
            let p_nonce: UUID?
        }
        let body = try JSONEncoder().encode(Request(p_owner: userID, p_batch: batch, p_action: action, p_nonce: nonce))
        let reply = try await sendEvidencePermission(body) {
            guard current() else { throw CancellationError() }
        }
        return try JSONDecoder().decode(PermissionReply.self, from: reply)
    }
}
#endif
