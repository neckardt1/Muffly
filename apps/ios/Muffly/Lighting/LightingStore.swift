import Foundation
import Observation

@Observable @MainActor
final class LightingStore {
    private var identity: LightingIdentity?
    private var peer: LightingPeer?
    private var request: Task<Void, Never>?
    private(set) var phoneID = ""
    private(set) var miniID: String?
    private(set) var confirmed: LightingState?
    private(set) var synced: Date?
    private(set) var route: String?
    private(set) var lastActivity: (title: String, date: Date)?
    private(set) var failure: LightingFailure?
    private(set) var saving = false
    private(set) var pairingFailure: EnrollmentFailure?
    var draft: LightingSchedule?

    var busy: Bool { request != nil }
    var needsApprovalReview: Bool { !busy && miniID == nil && identity?.approvalPending == true }
    var changed: Bool { draft != confirmed?.schedule }
    var paused: Bool { confirmed?.recovery != nil }
    var problem: String? {
        guard !paused, let confirmed else { return nil }
        return draft?.problem(rooms: confirmed.rooms, controlEnabled: confirmed.controlEnabled)
    }
    var canSave: Bool { !paused && changed && !busy && failure == nil && synced != nil && problem == nil }

    func open(owner: UUID?) {
        guard !busy else { return }
        do {
            let identity = try LightingIdentity.load(for: owner)
            phoneID = try identity.phoneID
            self.identity = identity
            if let ticket = identity.ticket {
                miniID = try LightingPeer.address(ticket).id().description
                refresh()
            } else {
                failure = nil
            }
        } catch {
            failure = .keychain
        }
    }

    func pair(ticket: String, code: String, owner: UUID?) {
        guard !busy, !needsApprovalReview, var identity, identity.ticket == nil, miniID == nil,
              let address = try? LightingPeer.pairingAddress(ticket) else {
            pairingFailure = .missing
            return
        }
        pairingFailure = nil
        let attempt = LightingPeer()
        peer = attempt
        request = Task {
            do {
                try await attempt.enroll(identity: identity, ticket: ticket, code: code) {
                    try Task.checkCancellation()
                    var pending = identity
                    pending.approvalPending = true
                    do { try pending.store(for: owner) }
                    catch { throw EnrollmentFailure.keychain }
                    self.identity = pending
                }
                try Task.checkCancellation()
                // One Keychain update replaces the pending record with a pin.
                identity.ticket = ticket
                do { try identity.store(for: owner) }
                catch { throw EnrollmentFailure.keychain }
                self.identity = identity
                miniID = address.id().description
                peer = nil
                request = nil
                refresh()
            } catch {
                guard !Task.isCancelled else { return }
                pairingFailure = error as? EnrollmentFailure ?? .unavailable
                peer = nil
                request = nil
            }
        }
    }

    func cancelPairing() {
        guard miniID == nil else { return }
        close()
        pairingFailure = needsApprovalReview ? .interrupted : .canceled
    }

    func clearPairingError() {
        pairingFailure = nil
    }

    func forget(owner: UUID?) {
        close()
        do {
            try LightingIdentity.forget(for: owner)
            identity = nil
            miniID = nil
            phoneID = ""
            pairingFailure = nil
            draft = nil
            confirmed = nil
            lastActivity = nil
            open(owner: owner)
        } catch {
            failure = .keychain
        }
    }

    func close() {
        request?.cancel()
        request = nil
        peer?.close()
        peer = nil
        saving = false
        synced = nil
        route = nil
    }

    func refresh(discard: Bool = false) {
        guard !busy && miniID != nil else { return }
        send(LightingRequest(), discard: discard)
    }

    func save() {
        guard canSave, let confirmed, let draft else { return }
        send(LightingRequest(revision: confirmed.revision, schedule: draft), discard: true)
    }

    private func send(_ operation: LightingRequest, discard: Bool) {
        guard let identity else { return }
        let peer = self.peer ?? LightingPeer()
        self.peer = peer
        saving = operation.schedule != nil
        request = Task {
            do {
                let state = try await peer.perform(operation, as: identity)
                guard !Task.isCancelled else { return }
                try receive(state, discard: discard)
                route = peer.route
                synced = .now
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                // A failed read after an uncertain write is still uncertain.
                let reason = error as? LightingFailure ?? .offline
                if failure != .unknown || reason == .conflict { failure = reason }
                peer.close()
                self.peer = nil
                route = nil
            }
            let checkReceipt = saving && failure == .unknown
            request = nil
            saving = false
            // Read once to look for a recovery hold. Never resubmit the write.
            if checkReceipt { refresh() }
        }
    }

    // A status refresh must never silently rebase unsaved edits onto someone
    // else's schedule. A matching read also reconciles a lost save response.
    func receive(_ state: LightingState, discard: Bool) throws {
        if state.recovery != nil {
            // Recovery takes precedence over edit conflicts. Keep the user's
            // local draft for reconciliation after the Mini is back online.
            if !changed { draft = state.schedule }
        } else if !discard, changed, state.schedule != draft {
            guard state.revision == confirmed?.revision && state.schedule == confirmed?.schedule else {
                throw LightingFailure.conflict
            }
        } else {
            draft = state.schedule
        }
        confirmed = state
        // v1 has no run history. Only report transitions actually observed.
        switch state.status.phase {
        case .sunrise: lastActivity = ("Sunrise", .now)
        case .sunset: lastActivity = ("Sunset", .now)
        default: break
        }
    }
}
