import Photos
import SwiftUI
import UniformTypeIdentifiers

extension ImportModel {
    // The queue can finish while the camera is still copying another burst.
    var showsImportCompletion: Bool {
        progress.stage == .finished && !needsSignIn && !isRunning && !stopped && !isStopping &&
            error == nil && copyError == nil && cardHint == nil && issues.isEmpty &&
            (input == .sample || (inboxProgress == nil && inboxError == nil))
    }
}

struct CameraImportView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    enum Command { case activity, setup, review, folder, phone, videos, reprocess }
    let model: ImportModel
    @Binding var command: Command?
    var presented = true
    @State private var accountPresented = false
    @State private var cancelPresented = false
    @State private var skipIssue: PhotoIssue?
    @State private var setupPresented = false
    @State private var reviewPresented = false
    @State private var selectionPresented = false
    @State private var activityPresented = false
    @State private var folderPresented = false
    @State private var phonePresented = false
    @State private var videosPresented = false
    @State private var reprocessPresented = false
    @State private var folderError: String?
    @State private var previewIndex = 0
    @State private var cameraDetails = false
    @State private var expandedStage: String?
    @State private var photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)

    private var state: ImportProgress { model.progress }
    private var work: ImportWorkload { model.workload }
    private var watchingEdits: Bool { presented && scenePhase == .active && !sample && model.signedIn }
    private var folder: CameraFolder { model.cameraFolder }
    private var watchFolder: Bool {
        scenePhase == .active && !folderPresented && !reprocessPresented && !accountPresented && !setupPresented && folder.name != nil
    }
    private var complete: Bool { state.stage == .finished }
    private var working: Bool { model.isRunning }
    private var sample: Bool { model.input == .sample }
    private var photosBlocked: Bool { photos == .denied || photos == .restricted }
    private var presenting: Bool {
        accountPresented || cancelPresented || setupPresented || reviewPresented || selectionPresented || reprocessPresented ||
            activityPresented || folderPresented || phonePresented || videosPresented || folderError != nil || skipIssue != nil || cameraDetails
    }

    private let accent = Color(red: 1, green: 0.48, blue: 0.32)
    private let backdrop = Color(uiColor: .systemGroupedBackground)

    var body: some View {
        let finished = model.showsImportCompletion
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 21)
                .padding(.vertical, 8)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !model.needsSignIn && !finished {
                        importOptions
                        transferDetails
                    }
                    #if DEBUG || MUFFLY_EVIDENCE_CANARY
                    if !model.needsSignIn, let access = model.detailAccess, access.sample == sample,
                       expandedStage == "Shortlist" || access.phase != .closed {
                        PhotoDetailRow(access: access).id(access.batch)
                    }
                    #endif
                    summary
                    if !model.needsSignIn {
                        if photosBlocked && !sample {
                            notice("Add to Photos is off. Edits can continue; enable access to save approved photos.")
                        }
                        if !sample && !finished { receipt }
                        if !model.issues.isEmpty { issues }
                    }
                    if let error = model.reviewError { notice(error) }
                    if !sample && model.signedIn && !model.selectionBatches.isEmpty {
                        let ready = model.selectionBatches.contains { $0.protected && !$0.locked }
                        Button { selectionPresented = true } label: {
                            Label(ready ? "Review and lock picks" : "Camera selections", systemImage: "checklist")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityIdentifier("camera.selection")
                    }
                    if let first = model.suggestions.first {
                        Button { reviewPresented = true } label: {
                            HStack(spacing: 12) {
                                if let image = UIImage(contentsOfFile: first.preview.path) {
                                    Image(uiImage: image).resizable().scaledToFill()
                                        .frame(width: 64, height: 54).clipShape(RoundedRectangle(cornerRadius: 8))
                                        .accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(model.suggestions.count == 1 ? "Review 1 suggestion" : "Review \(model.suggestions.count) suggestions")
                                        .font(.headline)
                                    Text("Optional · " + first.rating)
                                        .foregroundStyle(.secondary).font(.subheadline)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(accent)
                            }
                            .padding(12)
                            .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.canDecide)
                    }
                    if folder.saveFailed {
                        notice("Muffly couldn’t remember this folder. Choose DCIM again to set up automatic import.")
                    }
                    if complete && !state.previews.isEmpty {
                        PhotoStrip(previews: state.previews, index: $previewIndex)
                    }
                    if finished {
                        DisclosureGroup("Transfer details") {
                            transferDetails
                            if !sample { receipt }
                        }
                    }
                    actions
                    if finished { importOptions }
                    Button { activityPresented = true } label: {
                        RecentActivity(events: model.activity.events)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Show the activity log")
                }
                .padding(.horizontal, 21)
                .padding(.top, 12)
                .padding(.bottom, 26)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(backdrop.ignoresSafeArea())
        .modifier(PhotoDisplay(visible: presented && !presenting, preparing: model.preparingLocalPhotos))
        .onChange(of: command, initial: true) {
            guard let action = command else { return }
            command = nil
            switch action {
            case .activity: activityPresented = true
            case .setup: setupPresented = true
            case .review: reviewPresented = true
            case .folder: folderPresented = true
            case .phone: phonePresented = true
            case .videos: videosPresented = true
            case .reprocess: reprocessPresented = true
            }
        }
        .tint(accent)
        .onChange(of: presenting, initial: true) { model.presentingUI = presenting }
        .sheet(isPresented: $accountPresented) { PhotoAccountView(account: model.account, photoContext: true) }
        .sheet(isPresented: $reviewPresented) { SuggestionReview(model: model).tint(accent) }
        .sheet(isPresented: $selectionPresented) { CameraSelectionView(model: model).tint(accent) }
        .sheet(isPresented: $phonePresented) {
            if let owner = model.account.userID { PhonePicker(model: model, owner: owner, presented: $phonePresented).id(owner) }
        }
        .sheet(isPresented: $reprocessPresented, onDismiss: model.finishChoosingReprocess) {
            if let owner = model.account.userID {
                ReprocessPhotos(model: model, owner: owner, presented: $reprocessPresented).id(owner)
            }
        }
        .fullScreenCover(isPresented: $videosPresented) {
            VideoInboxView(model: model).id(model.account.userID)
        }
        .onChange(of: model.account.userID) {
            cancelPresented = false
            skipIssue = nil
            reviewPresented = false
            selectionPresented = false
            phonePresented = false
            reprocessPresented = false
            videosPresented = false
        }
        #if targetEnvironment(simulator)
        .onChange(of: model.suggestions.isEmpty) { _, empty in
            if !empty && sample && ProcessInfo.processInfo.arguments.contains("-SampleReview") { reviewPresented = true }
        }
        #endif
        .confirmationDialog(state.selected == nil ? "Cancel this burst?" : "Cancel this edit?", isPresented: $cancelPresented, titleVisibility: .visible) {
            Button(state.selected == nil ? "Cancel burst" : "Cancel edit", role: .destructive) { model.start(.camera, recovery: .cancel) }
        } message: {
            Text("Muffly pauses work with copied RAWs. Retry to resume or Skip to stop processing. If no RAW was copied, the server discards this work. Files on the camera stay untouched.")
        }
        .confirmationDialog("Skip this work?", isPresented: Binding(
            get: { skipIssue != nil }, set: { if !$0 { skipIssue = nil } }), titleVisibility: .visible, presenting: skipIssue) { issue in
                Button("Skip", role: .destructive) {
                    model.resolveIssue(issue, recovery: .skip)
                    skipIssue = nil
                }
            } message: { issue in
                Text("Stop processing " + issue.name + "? Muffly keeps copied camera RAWs on this iPhone and skips these shots on reconnect. Files on the camera stay untouched.")
            }
        .sheet(isPresented: $setupPresented) { CameraSetupView(model: model) }
        .sheet(isPresented: $activityPresented) { ActivityView(model: model) }
        .fileImporter(isPresented: $folderPresented, allowedContentTypes: [.folder]) { selection in
            switch selection {
            case .success(let url): model.start(.folder(url))
            case .failure(let error):
                model.pickerFailed(error)
                folderError = error.localizedDescription
            }
        }
        .alert("Camera connection", isPresented: $cameraDetails) {
            if !model.copying {
                Button("Choose folder") { folderPresented = true }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(model.cameraDiagnostic) }
        .alert("Can’t open folder", isPresented: Binding(
            get: { folderError != nil }, set: { if !$0 { folderError = nil } }
        )) { Button("OK") {} } message: { Text(folderError ?? "") }
        .onChange(of: scenePhase, initial: true) { _, new in
            if new == .background { model.pauseCameraIfNeeded() }
            if new == .active {
                photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                model.activate()
            }
        }
        .onChange(of: state.stage) { old, new in
            if new == .connecting || old == .finished { previewIndex = 0 }
            if old == .authorizingPhotos { photos = PHPhotoLibrary.authorizationStatus(for: .addOnly) }
        }
        .task(id: watchingEdits) {
            guard watchingEdits else { return }
            while !Task.isCancelled {
                await model.refreshEditQueue()
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .task(id: watchFolder) {
            if watchFolder { await model.watchFolder() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Photos").font(.title2.bold())
            Spacer()
            Button { accountPresented = true } label: {
                Image(systemName: model.signedIn ? "person.crop.circle.fill" : "person.crop.circle")
                    .frame(width: 44, height: 44)
            }
            .disabled(working)
            .accessibilityLabel("Muffly account")
            Button { activityPresented = true } label: {
                Image(systemName: "clock.arrow.circlepath").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Import activity")
            Button { setupPresented = true } label: {
                Image(systemName: "questionmark.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Camera setup and import help")
        }
        .font(.title3)
        .tint(.primary)
    }

    @ViewBuilder private var importOptions: some View {
        if !sample {
            HStack {
                Button("Video clips", systemImage: "film") { videosPresented = true }
                Button("Reprocess photos", systemImage: "arrow.clockwise") { reprocessPresented = true }
            }.buttonStyle(.bordered)
            BatchNoteField(text: Binding(get: { model.nextFocus }, set: model.setNextFocus))
            DisclosureGroup(model.requireCameraSelection ? "Camera · Final selection required" : model.savePolicy.summary) {
                Toggle("Lock camera picks before saving", isOn: Binding(
                    get: { model.requireCameraSelection }, set: model.setRequireCameraSelection))
                    .accessibilityIdentifier("camera.requireSelection")
                Text("New camera imports wait for your choices. Reprocessing and iPhone photos use their own save settings.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.requireCameraSelection { Text("Other imports").font(.subheadline.bold()) }
                SavePolicyControls(policy: Binding(get: { model.savePolicy }, set: model.setSavePolicy))
                    .padding(.top, 8)
            }
            PhoneInboxPanel(model: model) { phonePresented = true }
        }
    }

    @ViewBuilder private var transferDetails: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in stages }
        if model.lastReceipt == nil && !sample {
            Text("Muffly stages originals on this iPhone. Dot compares previews before requesting full-size files.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var summary: some View {
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            VStack(alignment: .leading, spacing: 8) {
                if model.needsSignIn {
                    Text("Sign in to copy camera originals, process your picks and review the finished edits.")
                } else {
                    if model.showsImportCompletion {
                        Text(model.latestSelection?.locked == false ? "Review final selection" : "Import complete").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        results
                    }
                    if let error = model.copyError { notice(error) }
                    if let hint = model.cardHint, !model.copying { notice(hint) }
                    if let message = model.error {
                        notice(message)
                        if let hint = model.recoveryHint { Text(hint).font(.subheadline) }
                    } else if model.waitingForWiFi {
                        Text("Saved on this iPhone. Connect to Wi-Fi or enable cellular transfers to continue.")
                            .foregroundStyle(.secondary)
                    } else if model.stopped {
                        Text("Resume whenever you’re ready. Work already on the server may finish while paused.")
                            .foregroundStyle(.secondary)
                    } else if model.waiting && model.copyError == nil {
                        Text(waitingHint).foregroundStyle(.secondary)
                    } else if complete && !model.copying {
                        Text(resultHint).foregroundStyle(.secondary)
                    } else if model.processing, let note = state.item {
                        Text(note).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if model.copying && !sample {
                        Text("Keep the camera connected until the copy is complete.").foregroundStyle(.secondary)
                    } else if model.canSwitchApps && !sample {
                        Text("iOS can pause work. Reopen Muffly to resume after a force quit.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let seconds = model.delay(at: clock.date) {
                        notice("No update for \(seconds)s. " + delayHint)
                    }
                }
            }
        }
    }

    private var results: some View {
        let review = model.reviewStatus
        return row("Results", review.text, "photo.stack", color: review.hasResults ? doneColor : .secondary)
    }

    private var stages: some View {
        let copy = sample ? state : model.copy
        let reading = sample ? !state.safeToUnplug && working : model.copying
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                row("Camera", model.cameraStatus, "camera")
                Button { cameraDetails = true } label: {
                    Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                        .frame(width: 26, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Camera connection details")
            }
            expandable("Originals", detail: copy.timing.breakdown + "\n\(copy.knownShots) previously imported. Copied RAWs stay on this iPhone, including skipped shots. Keep your card as a backup.") {
                meter("Originals", copy.copied, copy.total, "tray.and.arrow.down", "photos",
                      empty: reading ? "Counting" : (copy.stage == .checking ? "No new RAWs" : "Waiting"),
                      rate: dataRate(copy.liveRates(running: reading && !model.stopped).copy), color: copy.safeToUnplug ? doneColor : .secondary)
            }
            if copy.recovered > 0 {
                row("Recovered", "\(copy.recovered) on this iPhone", "checkmark.shield", color: doneColor)
            }
            row("Camera copy", copy.safeToUnplug && !sample ? "Safe to unplug" :
                (reading ? "Keep connected" : (model.copyError != nil ? "Interrupted" : "Idle")), "cable.connector")
                .foregroundStyle(copy.safeToUnplug && !sample ? doneColor : Color.primary)
            Divider()
            transferStages
            row("Background", reading || model.inboxProgress != nil ? "Keep Muffly open" :
                (model.waitingForUnlock ? "Unlock to renew access" :
                    (model.processing ? (model.canSwitchApps ? "Can switch apps" : "Queuing transfers") : "Idle")),
                "app.badge.checkmark")
            if !model.showsImportCompletion {
                Divider()
                results
            }
            if !sample {
                Divider()
                row("Network", model.changingPhotoNetwork ? "Applying preference" :
                    (model.waitingForWiFi ? "Waiting for Wi-Fi" : (model.allowsCellularPhotos ? "Wi-Fi or cellular" : "Wi-Fi only")), "wifi")
                Toggle("Allow cellular transfers", isOn: Binding(
                    get: { model.allowsCellularPhotos }, set: { model.setAllowsCellularPhotos($0) }
                ))
                .font(.subheadline).disabled(model.changingPhotoNetwork)
                expandable("Transfer data", detail: "Sent includes partial attempts. Confirmed counts only uploads acknowledged by photo storage this run. Time uses recent confirmations on this connection. Time covers known missing files and parts. New requests can change it. Downloads assume 8 MB per edit until measured.") {
                    VStack(spacing: 5) {
                        row("Sent", bytes(state.usage.uploaded), "arrow.up", color: uploadColor)
                        row("Confirmed", bytes(state.usage.confirmed.bytes), "checkmark.circle", color: uploadColor)
                        if let estimate = uploadEstimate {
                            row("Upload estimate", estimate, "clock")
                        }
                        row("Known upload", "\(bytes(state.plannedUploadBytes))\(state.burstsDone < state.bursts ? " +" : "")", "chart.bar")
                        row("Received", "\(bytes(state.usage.downloaded))", "arrow.down", color: downloadColor)
                        row("Est. download", state.edits == 0 && state.burstsDone < state.bursts ? "Awaiting shortlist" : "~" + bytes(state.estimatedDownloadBytes), "chart.bar")
                    }
                }
            }
        }
        .padding(16).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
    }

    // Keep text in the system foreground. Icons and bars add a direction or location cue.
    private var uploadColor: Color { scheme == .dark ? .blue : Color(red: 0, green: 0.32, blue: 0.72) }
    private var downloadColor: Color { scheme == .dark ? .teal : Color(red: 0, green: 0.40, blue: 0.39) }
    private var serverColor: Color { scheme == .dark ? .orange : Color(red: 0.52, green: 0.31, blue: 0) }
    private var doneColor: Color { scheme == .dark ? .green : Color(red: 0.12, green: 0.40, blue: 0.20) }

    private var queueStatus: String {
        if model.queueCurrent { return "\(model.queuedEdits) queued · \(model.activeEdits) active" }
        if model.waitingForWiFi { return "Waiting for Wi-Fi" }
        return model.queueUnavailable ? "Queue unavailable" : "Checking queue…"
    }

    private var editDetail: String {
        let summary = model.queueCurrent && !work.outstanding.isEmpty
            ? "\(model.waitingEdits) waiting for upload · \(model.blockedEdits) blocked. " : ""
        return summary + "Progress includes unfinished batches. The total grows with the shortlist. Only uploaded originals queue. Dot compares the edits before this phone downloads the picks."
    }

    @ViewBuilder private var transferStages: some View {
        let bursts = sample ? state.bursts : work.bursts
        let ranked = sample ? state.burstsDone : work.ranked
        let edits = sample ? state.edits : work.edits
        let edited = sample ? state.serverEditsDone : work.edited
        let received = sample ? state.editDownloadsDone : work.received
        let rates = state.liveRates(
            running: model.processing && !model.stopped && !model.waitingForWiFi && !model.changingPhotoNetwork,
            workload: sample ? nil : work,
            activeEditRate: model.queueCurrent && model.activeEdits > 0 ? model.editRate : nil
        )
        expandable("Previews", detail: "\(state.previewBurstsInFlight) active · \(state.previewBurstsQueued) queued. Up to two bursts upload small JPEGs from this phone at once. \(bytes(state.usage.previewUploaded)) sent of \(bytes(state.plannedPreviewBytes)) planned.") {
            meter("Upload previews", sample ? state.previewsSent : work.previews, sample ? state.previewTotal : work.frames, "arrow.up.circle.fill", "",
                  rate: dataRate(rates.previews), color: uploadColor)
        }
        expandable("Shortlist", detail: "Dot compares previews in each batch. Only shortlisted originals upload.") {
            meter("Shortlist", ranked, bursts, "server.rack", "bursts",
                  rate: countRate(rates.shortlists), color: serverColor)
        }
        expandable("Original uploads", detail: "\(state.rawUploadsInFlight) active · \(state.rawUploadsQueued) queued. Up to three originals upload at once. \(bytes(state.usage.rawUploaded)) sent of \(bytes(state.plannedRAWBytes)) planned.") {
            row("Original uploads", transferStatus(state.rawUploadsInFlight, state.rawUploadsQueued, rate: rates.raws),
                "arrow.up.circle.fill", color: uploadColor)
        }
        expandable("Server edits", detail: editDetail) {
            VStack(alignment: .leading, spacing: 4) {
                meter("Server edits", edited, edits, "server.rack", "edited",
                      empty: ranked < bursts ? "Awaiting shortlist" : nil,
                      rate: countRate(rates.edits), color: serverColor)
                if !sample && edited < edits {
                    Text(queueStatus)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        expandable("Edit downloads", detail: "\(state.editDownloadsInFlight) active · \(state.editDownloadsQueued) queued on this phone. Unchanged stills use the local file. Up to two downloads at once. \(bytes(state.usage.downloaded)) received this run.") {
            let transferring = state.editDownloadsInFlight + state.editDownloadsQueued > 0
            let detail = transferring ? " · " + transferStatus(state.editDownloadsInFlight, state.editDownloadsQueued,
                                                               rate: rates.downloads) : ""
            row("Edit downloads", "\(received) received" + detail, "arrow.down.circle.fill", color: downloadColor)
        }
    }

    private func transferStatus(_ active: Int, _ queued: Int, rate: RollingRate) -> String {
        if active + queued > 0 && model.waitingForWiFi { return "Waiting for Wi-Fi" }
        let idle = "Idle"
        return withRate(active > 0 ? "\(active) active" : (queued > 0 ? "\(queued) queued" : idle), dataRate(rate))
    }

    private func expandable<Content: View>(_ id: String, detail: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expandedStage = expandedStage == id ? nil : id
            } label: {
                HStack(spacing: 8) {
                    content()
                    Image(systemName: expandedStage == id ? "chevron.up" : "chevron.down")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Show stage details")
            if expandedStage == id {
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func dataRate(_ rate: RollingRate) -> String? {
        guard let value = rate.perSecond() else { return nil }
        return value >= 100_000 ? String(format: "~%.1f MB/s", value / 1_000_000) :
            String(format: "~%.1f KB/s", value / 1_000)
    }

    private var uploadEstimate: String? {
        guard let remaining = state.remainingUploadBytes, model.processing, !model.stopped, !model.isStopping, !model.waitingForWiFi,
              state.stage != .offline, state.rawUploadsInFlight + state.previewBurstsInFlight > 0,
              remaining > 0, let rate = state.usage.confirmed.perSecond(route: PhotoConnectivity.shared.revision)
        else { return nil }
        let seconds = Double(remaining) / rate
        let time = seconds < 60 ? "\(Int(ceil(seconds)))s" : "\(Int(ceil(seconds / 60))) min"
        return String(format: "~%.1f Mbps · %@", rate * 8 / 1_000_000, time)
    }

    private func countRate(_ rate: RollingRate) -> String? {
        guard let value = rate.perSecond() else { return nil }
        return String(format: "~%.1f/min", value * 60)
    }

    private func withRate(_ text: String, _ rate: String?) -> String {
        rate.map { text + " · " + $0 } ?? text
    }

    @ViewBuilder private var receipt: some View {
        if let recent = model.lastReceipt, recent.source != "Muffly Inbox" {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Latest import").font(.headline)
                    Spacer()
                    Text(recent.date, format: .dateTime.month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("\(recent.copied)/\(recent.planned) copied · \(recent.saved) saved · \(recent.suggestions) to review")
                    .font(.subheadline.monospacedDigit())
                if let note = recent.focusNote { Text(note).font(.subheadline).lineLimit(3) }
                if recent.issues > 0 || recent.pending > 0 {
                    Text("\(recent.issues) issues · \(recent.pending) jobs pending").font(.caption).foregroundStyle(.secondary)
                }
                if model.workingBytes > 0 {
                    Text("Muffly working storage · " + ByteCountFormatter.string(fromByteCount: model.workingBytes, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var issues: some View {
        let permission = model.issues.filter { $0.issue.needsAccess }
        let failed = Dictionary(grouping: model.issues.filter { !$0.issue.needsAccess }, by: \.retryGroup)
        return VStack(alignment: .leading, spacing: 12) {
            if !permission.isEmpty {
                Text("\(permission.count) approved \(permission.count == 1 ? "edit" : "edits") awaiting Photos")
                    .font(.headline)
                Text("Finished picks are saved in Muffly until Photos access is available.")
                    .font(.caption).foregroundStyle(.secondary)
                if permission.contains(where: { $0.issue.kind == .photos }) {
                    Button("Allow Photos") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }.font(.subheadline.bold())
                } else {
                    Button("Resume saves") { Task { await model.resumeSaved() } }
                        .font(.subheadline.bold())
                        .disabled(model.stopped)
                }
            }
            ForEach(failed.keys.sorted(), id: \.self) { group in
                let items = failed[group] ?? []
                let count = items.count(where: \.canRetryTogether)
                if !permission.isEmpty || failed.count > 1 { Divider() }
                HStack {
                    Text("\(items.count) \(items.count == 1 ? "item needs" : "items need") attention").font(.headline)
                    Spacer()
                    if count > 1 {
                        Button("Retry all (\(count))") { model.retryAll(in: group) }
                            .font(.subheadline.bold())
                            .buttonStyle(.bordered)
                            .disabled(model.retriesDisabled)
                    }
                }
                if failed.count > 1, items.count > 3, let first = items.first {
                    Text("Includes " + first.name).font(.caption).foregroundStyle(.secondary)
                }
                if items.count > 3 {
                    DisclosureGroup("Show failed items") {
                        ForEach(items) { issue in issueRow(issue) }
                    }
                } else {
                    ForEach(items) { issue in issueRow(issue) }
                }
            }
            if !permission.isEmpty {
                DisclosureGroup("Manage waiting saves") {
                    ForEach(permission) { issue in issueRow(issue) }
                }.font(.subheadline)
            }
        }
        .padding(14).background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
    }

    private func issueRow(_ issue: PhotoIssue) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(issue.name + (issue.shots > 1 ? " · \(issue.shots) shots" : ""))
                .font(.subheadline.bold())
            if !issue.issue.needsAccess {
                Text(issue.issue.message).font(.caption).foregroundStyle(.secondary)
            }
            if issue.issue.kind == .interrupted {
                Button("Already in Photos") { Task { await model.verifyAutomaticSave(issue) } }
                    .disabled(model.retriesDisabled)
            }
            HStack {
                if !issue.issue.needsAccess && !issue.issue.damagedParts {
                    Button("Retry") { model.resolveIssue(issue, recovery: .retry) }
                        .disabled(model.retriesDisabled)
                }
                Spacer()
                Button("Skip", role: .destructive) { skipIssue = issue }
                    .disabled(model.retriesDisabled)
            }.font(.subheadline.bold())
        }
    }

    private func meter(_ name: String, _ done: Int, _ total: Int, _ icon: String, _ unit: String,
                       empty: String? = nil, rate: String? = nil, color: Color) -> some View {
        VStack(spacing: 5) {
            let count = "\(done) / \(total)" + (unit.isEmpty ? "" : " " + unit)
            row(name, withRate(total > 0 ? count : (empty ?? (complete ? "None" : "Waiting")), rate), icon, color: color)
            ProgressView(value: Double(max(0, min(done, total))), total: Double(max(1, total)))
                .tint(color)
                .accessibilityHidden(total <= 0)
                .opacity(total > 0 ? 1 : 0.25)
                .accessibilityLabel(name)
        }
    }

    private var waitingHint: String {
        if folder.name != nil {
            switch folder.availability {
            case .unchecked, .available: return "Checking whether Files can open your saved camera folder."
            case .missing: return "Connect the camera in Mass Storage mode. Muffly checks the saved folder every two seconds."
            case .denied: return "Files denied access. Select the camera folder again to renew access."
            case .unavailable(let reason): return reason + " If the card appears in Files, reconnect the folder."
            }
        }
        if model.sourceEvent == .authorizing {
            return "Waiting for iOS to allow access to the photos on your camera."
        }
        return "If the Sony appears in Files, select its DCIM folder once to enable automatic import."
    }

    private var resultHint: String {
        if !model.issues.isEmpty { return "Available edits are finished. Retry or skip the remaining issues below." }
        if state.total == 0, state.rawFiles == 0 { return "Choose a folder with ARW or DNG originals. JPEGs work as companions." }
        if let batch = model.latestSelection {
            return batch.locked ? "See Camera selections for individual decisions and save receipts." :
                "Choose which edits to save and review originals without edits. All originals stay in Muffly."
        }
        if state.skipped > 0 { return "Canceled shots stay on the camera." }
        if state.total == 0 { return "No new originals on this card." }
        if state.picked == 0 && state.suggestionsAdded > 0 {
            return model.suggestions.isEmpty ? "All suggestions dismissed." : "Review the finished edits and keep any you like."
        }
        if state.picked == 0 {
            return "No photos were selected from this import."
        }
        return model.previewOnly ? "Sample only. No uploads or changes to Photos." : "Find your copies in Photos → Library → Sort by Recently Added."
    }

    private var delayHint: String {
        if state.stage == .authorizingPhotos || model.sourceEvent == .authorizing {
            return "Check for a permission prompt or review Muffly in Settings."
        }
        if model.waiting { return "If the card is visible in Files, select its folder again." }
        if state.stage == .connecting || state.stage == .transferring || state.stage == .reading {
            return "The camera may still be busy. Check its power and USB connection."
        }
        if [.selecting, .developing, .queued].contains(state.stage) {
            return "Still checking the server every three seconds. You can reopen Muffly to resume."
        }
        return "This step is taking longer than usual. You can pause and resume."
    }

    private func row(_ name: String, _ value: String, _ icon: String, color: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).frame(width: 18).foregroundStyle(color).accessibilityHidden(true)
            Text(name).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(value).fontWeight(.medium).lineLimit(2).minimumScaleFactor(0.8)
                .multilineTextAlignment(.trailing).monospacedDigit()
        }
        .font(.subheadline).accessibilityElement(children: .combine)
    }

    private func notice(_ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: {
            Image(systemName: "exclamationmark.triangle")
        }.font(.subheadline).foregroundStyle(.orange)
    }

    private var actions: some View {
        VStack(spacing: 6) {
            if model.needsSignIn {
                Button("Sign in") { accountPresented = true }.buttonStyle(ImportButton())
                Button("Try sample import") { model.start(.sample) }
            } else if working {
                if !sample && !model.copying && !model.isStopping {
                    Button("Import a folder") { folderPresented = true }
                    if model.copyError != nil { Button("Check camera") { model.start(.camera) } }
                }
                Button(model.isStopping ? "Pausing…" : "Pause import") { model.stop() }
                    .buttonStyle(ImportButton()).disabled(model.isStopping)
            } else {
                if (model.needsSettings || photosBlocked) && !model.issues.contains(where: { $0.issue.kind == .photos }) {
                    Button("Open Muffly settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }.buttonStyle(ImportButton())
                }
                if model.waiting {
                    if model.cardHint != nil && state.jobID != nil {
                        Button(state.selected == nil ? "Cancel this burst" : "Cancel this edit") { cancelPresented = true }
                    }
                    Button { folderPresented = true } label: {
                        Label(folder.name == nil ? "Import a folder" : "Reconnect folder", systemImage: "folder")
                    }.buttonStyle(ImportButton())
                    HStack {
                        if folder.name == nil {
                            Button("Restart USB search") { model.start(.camera) }
                        }
                        Spacer()
                        Button("Try sample import") { model.start(.sample) }
                        if folder.name != nil { Spacer() }
                    }
                } else {
                    Button(primaryAction) {
                        if sample && model.error != nil { model.start(.sample) }
                        else if model.error != nil {
                            model.start(.camera, recovery: state.stage == .failed ? .retry : nil)
                        } else { model.start(.camera) }
                    }.buttonStyle(ImportButton())
                    if model.error != nil, state.pending > 0, state.jobID != nil, !sample,
                       ![.confirming, .recording, .saving].contains(state.stage) {
                        Button(state.selected == nil ? "Cancel this burst" : "Cancel this edit") { cancelPresented = true }
                    }
                    HStack {
                        if model.signedIn { Button("Import a folder") { folderPresented = true } }
                        Spacer()
                        if model.input == .camera {
                            Button("Try sample import") { model.start(.sample) }
                        } else if model.error != nil {
                            Button("Back to camera") { model.start(.camera) }
                        }
                    }
                }
            }
        }
        .font(.subheadline.weight(.semibold)).tint(Color.primary.opacity(0.85))
        .buttonStyle(SecondaryImportButton())
    }

    private var primaryAction: String {
        if model.stopped { return "Resume import" }
        if model.error != nil { return "Try again" }
        return sample ? "Done" : "Check for new shots"
    }
}

private struct SecondaryImportButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(minHeight: 44).contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

private struct ImportButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Color.primary.opacity(configuration.isPressed ? 0.7 : 0.96), in: RoundedRectangle(cornerRadius: 15))
    }
}
