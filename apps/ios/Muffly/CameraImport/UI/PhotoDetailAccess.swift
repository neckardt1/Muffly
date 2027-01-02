#if DEBUG || MUFFLY_EVIDENCE_CANARY
import SwiftUI

/// One directed import. The optional permission never holds back previews,
/// never repeats an approval and never selects or removes a photo.
@MainActor @Observable
final class PhotoDetailAccess {
    enum Phase { case available, requesting, allowed, stopping, retryStop, stopped, closed }
    enum StopIssue { case server, unreadable, changedServer }
    private(set) var stopIssue = StopIssue.server
    let batch: UUID
    let filename: String
    private(set) var phase = Phase.available
    private let client: SupabasePhotoService?
    private let journal: EvidenceStopJournal?
    private weak var pipeline: CameraImport?
    private let current: () -> Bool
    private var offer: SupabasePhotoService.EvidenceOffer?
    private var trial: PhotoEvidenceTrial?
    var sample: Bool { client == nil }
    var confirmedStop: Bool { phase == .stopped && offer != nil }

    init(batch: UUID, filename: String, client: SupabasePhotoService, pipeline: CameraImport,
         history: ImportHistory, current: @escaping () -> Bool) {
        journal = EvidenceStopJournal(history)
        self.batch = batch
        self.filename = filename
        self.client = client
        self.pipeline = pipeline
        self.current = current
    }

    init?(recovering journal: EvidenceStopJournal, client: SupabasePhotoService) {
        guard journal.owner == client.userID else { return nil }
        let pending: SupabasePhotoService.EvidenceOffer?
        do {
            pending = try journal.pending()
            if pending == nil { return nil }
        } catch {
            pending = nil
            stopIssue = .unreadable
        }
        // A placeholder view identity is never used in a request.
        batch = pending?.batch ?? UUID()
        filename = ""
        self.client = client
        self.journal = journal
        offer = pending
        phase = .retryStop
        current = { false }
    }

    #if DEBUG && targetEnvironment(simulator)
    // Rehearse only the control with the existing signed-out sample import.
    init() {
        batch = UUID()
        filename = "DSC00001.DNG"
        client = nil
        journal = nil
        current = { true }
        phase = .allowed
        if ProcessInfo.processInfo.arguments.contains("-SampleUnreadableStop") {
            stopIssue = .unreadable
            phase = .retryStop
        }
    }
    #endif

    func windowClosed() {
        if phase == .available || (phase == .requesting && offer == nil) { phase = .closed }
    }

    // Queue completion may race approval. A server-side revoke in either
    // lock order prevents a late success from re-enabling this offer.
    func finishImport() {
        guard phase != .stopping && phase != .retryStop else { return }
        guard offer != nil, phase == .allowed || phase == .requesting else { invalidate(); return }
        phase = .retryStop
        trial?.retire()
        trial = nil
        Task { await self.stop() }
    }

    func invalidate() {
        phase = .closed
        trial?.retire()
        trial = nil
    }

    func allow(fresh: @escaping @MainActor () -> Bool) async {
        guard phase == .available, current(), UIApplication.shared.applicationState == .active else { return }
        guard fresh() else { windowClosed(); return }
        phase = .requesting
        guard let client else { phase = .allowed; return }
        do {
            guard let journal, journal.owner == client.userID else { phase = .closed; return }
            do {
                guard try journal.pending() == nil else { phase = .retryStop; return }
            } catch {
                stopIssue = .unreadable
                phase = .retryStop
                return
            }
            let pending = try await client.prepareEvidence(batch: batch)
            guard phase == .requesting, current(), fresh() else { windowClosed(); return }
            // No approval may leave this process without its withdrawal identity on disk.
            try journal.remember(pending)
            offer = pending
            let grant = try await client.approveEvidence(pending) { [weak self] in
                guard let self else { return false }
                return phase == .requesting && current() && fresh() && UIApplication.shared.applicationState == .active
            }
            guard phase == .requesting, current(), let pipeline else {
                if phase == .requesting { phase = .retryStop }
                return
            }
            guard fresh() else { finishImport(); return }
            let inspector = PhotoEvidenceTrial(grant: grant) { [weak self] owner, batch in
                guard let self else { return false }
                return phase == .allowed && current() && client.userID == owner && self.batch == batch
            }
            inspector.onRetire = { [weak self] in
                if self?.phase == .allowed { self?.finishImport() }
            }
            phase = .allowed
            trial = inspector
            pipeline.evidenceTrial = inspector
        } catch {
            if phase == .requesting, offer != nil, !fresh() { finishImport(); return }
            if phase == .requesting { phase = offer == nil ? .closed : .retryStop }
        }
    }

    func stop() async {
        if phase == .available || (phase == .requesting && offer == nil) {
            // A prepare response may still arrive. It cannot trigger approval.
            phase = .stopped
            return
        }
        guard phase == .allowed || phase == .requesting || phase == .retryStop else { return }
        phase = .stopping
        trial?.retire()
        trial = nil
        guard let client, let journal else {
            phase = stopIssue == .unreadable ? .retryStop : .stopped
            return
        }
        // A retry may follow a device unlock. Never interpret a missing,
        // undecodable or foreign marker as a confirmed server stop.
        func retry(_ issue: StopIssue) {
            guard phase == .stopping else { return }
            stopIssue = issue
            phase = .retryStop
        }
        do {
            guard let pending = try offer ?? journal.pending(), pending.owner == client.userID else {
                return retry(.unreadable)
            }
            guard pending.origin == client.evidenceOrigin else { return retry(.changedServer) }
            offer = pending
            do { try await client.withdrawEvidence(pending) }
            catch { return retry(.server) }
            try journal.confirmed(pending)
            if phase == .stopping { phase = .stopped }
        } catch {
            retry(.unreadable)
        }
    }
}

struct PhotoDetailRow: View {
    let access: PhotoDetailAccess
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Detail checks", systemImage: "viewfinder")
                    .foregroundStyle(.secondary)
                Spacer()
                switch access.phase {
                case .stopping: ProgressView()
                case .available, .requesting, .allowed:
                    Button("Stop") { Task { await access.stop() } }
                        .accessibilityIdentifier("photo.detail.stop")
                case .retryStop:
                    Button("Retry stop") { Task { await access.stop() } }
                case .stopped: Text(access.confirmedStop ? "Stop confirmed" : "Stopped")
                case .closed: Text("Unavailable")
                }
            }
            .buttonStyle(.bordered)
            .font(.subheadline)
            if access.phase == .retryStop {
                Group {
                    switch access.stopIssue {
                    case .server:
                        Text("Stopped on this iPhone. Server confirmation pending.")
                    case .changedServer:
                        Text("Stop unconfirmed. Connect to the original test server with this account and retry.")
                    case .unreadable:
                        Text("Stop unconfirmed. Unlock this iPhone and retry. If it still fails, ask Dot to check the original server before allowing more detail checks.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            } else if [.available, .requesting, .allowed].contains(access.phase) {
                Text(access.sample
                     ? "Sample only. Dot can check focus and compare small crops. Nothing leaves this iPhone."
                     : "Dot can check focus and compare small crops for this import for up to 10 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
#endif
