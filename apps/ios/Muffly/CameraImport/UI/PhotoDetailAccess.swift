#if DEBUG || MUFFLY_EVIDENCE_CANARY
import SwiftUI

/// One directed import. The optional permission never holds back previews,
/// never repeats an approval and never selects or removes a photo.
@MainActor @Observable
final class PhotoDetailAccess {
    enum Phase { case available, requesting, allowed, stopping, retryStop, stopped, closed }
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

    init(batch: UUID, filename: String, client: SupabasePhotoService, pipeline: CameraImport,
         history: ImportHistory, current: @escaping () -> Bool) {
        journal = EvidenceStopJournal(history)
        self.batch = batch
        self.filename = filename
        self.client = client
        self.pipeline = pipeline
        self.current = current
    }

    init(recovering pending: SupabasePhotoService.EvidenceOffer, client: SupabasePhotoService,
         journal: EvidenceStopJournal) {
        batch = pending.batch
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

    func allow() async {
        guard phase == .available, current(), UIApplication.shared.applicationState == .active else { return }
        phase = .requesting
        guard let client else { phase = .allowed; return }
        do {
            guard let journal, journal.owner == client.userID, try journal.pending() == nil else {
                phase = .closed
                return
            }
            let pending = try await client.prepareEvidence(batch: batch)
            guard phase == .requesting, current() else { return }
            // No approval may leave this process without its withdrawal identity on disk.
            try journal.remember(pending)
            offer = pending
            let grant = try await client.approveEvidence(pending) { [weak self] in
                guard let self else { return false }
                return phase == .requesting && current() && UIApplication.shared.applicationState == .active
            }
            guard phase == .requesting, current(), let pipeline else {
                if phase == .requesting { phase = .retryStop }
                return
            }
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
            if phase == .requesting { phase = offer == nil ? .closed : .retryStop }
        }
    }

    func stop() async {
        guard phase == .allowed || phase == .retryStop else { return }
        phase = .stopping
        trial?.retire()
        trial = nil
        guard let client, let offer else { phase = .stopped; return }
        do {
            try await client.withdrawEvidence(offer)
            try journal?.confirmed(offer)
            if phase == .stopping { phase = .stopped }
        } catch {
            if phase == .stopping { phase = .retryStop }
        }
    }
}

struct PhotoDetailRow: View {
    let access: PhotoDetailAccess
    @State private var confirming = false
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Detail checks", systemImage: "viewfinder")
                    .foregroundStyle(.secondary)
                Spacer()
                switch access.phase {
                case .available:
                    Button("Allow…") { confirming = true }
                        .accessibilityIdentifier("photo.detail.offer")
                case .requesting, .stopping: ProgressView()
                case .allowed:
                    Button("Stop") { Task { await access.stop() } }
                        .accessibilityIdentifier("photo.detail.stop")
                case .retryStop:
                    Button("Retry stop") { Task { await access.stop() } }
                case .stopped: Text(access.sample ? "Stopped" : "Stop confirmed")
                case .closed: Text("Unavailable")
                }
            }
            .buttonStyle(.bordered)
            .font(.subheadline)
            if access.phase == .retryStop {
                Text("Stopped on this iPhone. Server confirmation pending.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if access.sample {
                Text("Sample only. Nothing leaves this iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if access.phase == .available {
                Text("Import including \(access.filename)").lineLimit(1).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary)
            } else if access.phase == .allowed {
                Text("On for this import for up to 10 minutes. Dot can compare focus and small crops.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert("Allow detail checks for this import?", isPresented: $confirming) {
            Button("Allow for this import") {
                guard scene == .active else { return }
                Task { await access.allow() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(access.sample
                 ? "Practice sharing focus scores and small crops with Dot. This sample stays on this iPhone."
                 : "For up to 10 minutes, Dot can request composition, face quality and focus scores, file sizes, upload speed and small crops from the import including \(access.filename). Original uploads are separate.")
        }
    }
}
#endif
