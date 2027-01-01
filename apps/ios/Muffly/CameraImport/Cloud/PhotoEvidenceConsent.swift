#if DEBUG || MUFFLY_EVIDENCE_CANARY
import Foundation

extension SupabasePhotoService {
    struct EvidenceOffer {
        let owner, batch, nonce: UUID
    }

    struct EvidenceGrant {
        let owner, batch, epoch, offerID: UUID
        let until: ContinuousClock.Instant
    }

    /// Preparing an offer never authorizes a measurement. Keep this step
    /// separate from an owner's affirmative decision in the foreground.
    func prepareEvidence(batch: UUID) async throws -> EvidenceOffer {
        let result = try await permission(batch, "prepare")
        guard let nonce = result.nonce else { throw PhotoServiceError.invalidResponse }
        return EvidenceOffer(owner: userID, batch: batch, nonce: nonce)
    }

    enum ConsentError: Error { case confirmationUnknown }

    func approveEvidence(_ offer: EvidenceOffer, stillAuthorized: @escaping @MainActor () -> Bool) async throws -> EvidenceGrant {
        guard userID == offer.owner, stillAuthorized() else { throw CancellationError() }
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
            return EvidenceGrant(owner: userID, batch: offer.batch, epoch: epoch, offerID: offer.nonce, until: until)
        } catch {
            // No automatic replay. Withdraw by the original offer even if the server reply was lost.
            if dispatching { throw ConsentError.confirmationUnknown }
            throw error
        }
    }

    /// May also be used to withdraw a pending offer or an acknowledgement
    /// lost in transit. No local success substitutes for server confirmation.
    func withdrawEvidence(_ offer: EvidenceOffer) async throws {
        guard userID == offer.owner else { throw CancellationError() }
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
