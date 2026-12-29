import Foundation
import Observation

@Observable @MainActor
final class LightingStore {
    private var identity: LightingIdentity?
    private var identityOwner: UUID?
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
    private(set) var sending = false
    private(set) var uncertain: LightingRequest?
    var canControl: Bool {
        !busy && failure == nil && synced != nil && confirmed?.controlEnabled == true &&
            confirmed?.lights != nil && !paused && uncertain == nil
    }
    var watchingAction: Bool {
        confirmed?.lights?.contains { $0.action?.active == true } == true
    }
    private(set) var pairingFailure: EnrollmentFailure?
    private(set) var keyConnectionFailure: String?
    private(set) var keyConnectionPending = false
    var draft: LightingSchedule?

    var busy: Bool { request != nil }
    var remoteEnabled: Bool { identity?.remoteEnabled == true }
    var needsApprovalReview: Bool { !busy && miniID == nil && identity?.approvalPending == true }
    var changed: Bool { draft != confirmed?.schedule }
    var paused: Bool { confirmed?.recovery != nil }
    var problem: String? {
        guard !paused, let confirmed else { return nil }
        return draft?.problem(rooms: confirmed.rooms, controlEnabled: confirmed.controlEnabled)
    }
    var canSave: Bool { changed && !paused && uncertain == nil && !busy && failure == nil && synced != nil && problem == nil }

    func open(owner: UUID?) {
        guard !busy else { return }
        do {
            let identity = try LightingIdentity.load(for: owner)
            phoneID = try identity.phoneID
            self.identity = identity
            identityOwner = owner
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

    // This route never enrolls the phone on the network. The operator has
    // separately approved its public key. A trusted Mini ID is pinned only
    // after the ordinary authenticated getState call proves both identities.
    func connectApprovedMini(_ mini: LightingKnownMini, owner: UUID?, allowRemote: Bool = false) {
        guard !busy, owner == identityOwner, !needsApprovalReview, var identity, identity.ticket == nil, miniID == nil,
              mini.id != phoneID,
              !mini.requiresRemoteDiscovery || allowRemote else { return }
        keyConnectionFailure = nil
        keyConnectionPending = true
        let attempt = LightingPeer()
        peer = attempt
        identity.ticket = mini.ticket
        identity.remoteEnabled = mini.requiresRemoteDiscovery
        request = Task {
            do {
                let state = try await attempt.perform(LightingRequest(), as: identity)
                try Task.checkCancellation()
                guard keyConnectionPending, peer === attempt, owner == identityOwner, miniID == nil else { return }
                // Persist the authenticated Mini only after a successful RPC.
                try identity.store(for: owner)
                self.identity = identity
                miniID = mini.id
                keyConnectionPending = false
                try receive(state, discard: true)
                route = attempt.route
                synced = .now
                failure = nil
                request = nil
            } catch {
                guard !Task.isCancelled else { return }
                attempt.close()
                peer = nil
                request = nil
                keyConnectionPending = false
                keyConnectionFailure = "Could not connect to this Mini. Ask its owner to update the Mini service, approve this iPhone’s exact public key, and confirm the Mini key. Nearby setup with a code remains available."
            }
        }
    }

    // Leaving the key screen cancels only this in-flight approval check.
    // The original device identity and any completed pin are not changed.
    func cancelKeyConnection(owner: UUID?) {
        guard keyConnectionPending, miniID == nil, owner == identityOwner else { return }
        close()
        keyConnectionFailure = nil
    }

    func clearKeyConnectionError() {
        keyConnectionFailure = nil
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
            keyConnectionFailure = nil
            draft = nil
            confirmed = nil
            lastActivity = nil
            uncertain = nil
            open(owner: owner)
        } catch {
            failure = .keychain
        }
    }

    func close() {
        request?.cancel()
        request = nil
        keyConnectionPending = false
        peer?.close()
        peer = nil
        saving = false
        sending = false
        synced = nil
        route = nil
    }

    // Consent belongs to this Keychain identity, not to the Mini or a global
    // app setting. Never interrupt an in-flight write to change routes.
    func setRemoteEnabled(_ enabled: Bool, owner: UUID?) {
        guard !busy, owner == identityOwner, var identity, identity.ticket != nil,
              identity.remoteEnabled != enabled else { return }
        identity.remoteEnabled = enabled
        do { try identity.store(for: owner) }
        catch { failure = .keychain; return }
        close()
        self.identity = identity
        refresh()
    }

    func refresh(discard: Bool = false) {
        guard !busy && miniID != nil else { return }
        send(LightingRequest(), discard: discard)
    }

    func save() {
        guard canSave, let confirmed, let draft else { return }
        send(LightingRequest(revision: confirmed.revision, schedule: draft), discard: true)
    }

    func control(_ command: LightingCommand, rooms: [String]) {
        guard canControl, let confirmed else { return }
        do { send(try LightingRequest(command, rooms: rooms, state: confirmed), discard: false) }
        catch { failure = error as? LightingFailure ?? .invalid }
    }

    // Retry only a user-confirmed, unchanged request. Never repeat an intent
    // with a fresh UUID after an uncertain transport outcome.
    func retry() {
        guard !busy, failure == nil, synced != nil, let uncertain,
              confirmed?.lights != nil, confirmed?.revision == uncertain.revision,
              !paused, confirmed?.controlEnabled == true else { return }
        send(uncertain, discard: false)
    }

    func dismissUncertain() {
        guard !busy, failure == nil, synced != nil else { return }
        uncertain = nil
    }

    private func send(_ operation: LightingRequest, discard: Bool) {
        guard let identity else { return }
        let peer = self.peer ?? LightingPeer()
        self.peer = peer
        saving = operation.schedule != nil
        sending = operation.manual
        if operation.manual { uncertain = operation }
        request = Task {
            do {
                let state = try await peer.perform(operation, as: identity)
                guard !Task.isCancelled else { return }
                try receive(state, discard: discard)
                if operation.manual || state.recovery != nil || state.lights == nil || state.revision != uncertain?.revision {
                    uncertain = nil
                }
                route = peer.route
                synced = .now
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                // A failed read after an uncertain write is still uncertain.
                let reason = error as? LightingFailure ?? .offline
                if failure != .unknown || reason == .conflict { failure = reason }
                if failure == .unknown || (operation.manual && [.conflict, .locked, .invalid].contains(failure)) { uncertain = nil }
                peer.close()
                self.peer = nil
                route = nil
            }
            let checkReceipt = saving && failure == .unknown
            request = nil
            saving = false
            sending = false
            // Read once after an uncertain schedule save. Never resubmit the write.
            if checkReceipt { refresh() }
        }
    }

    // A status refresh must never silently rebase unsaved edits onto someone
    // else's schedule. A matching read also reconciles a lost save response.
    func receive(_ state: LightingState, discard: Bool) throws {
        if state.recovery != nil {
            if !changed { draft = state.schedule }
        } else if !discard, changed, state.schedule != draft {
            // Manual writes share the revision. Only preserve the draft if its
            // original daily schedule is still identical on a manual-capable Mini.
            guard state.schedule == confirmed?.schedule,
                  state.lights != nil || state.revision == confirmed?.revision else {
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
