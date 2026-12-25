import Photos
import SwiftUI
import UniformTypeIdentifiers

struct CameraImportView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    enum Command { case activity, setup, review, folder }
    let model: ImportModel
    @Binding var command: Command?
    @State private var accountPresented = false
    @State private var cancelPresented = false
    @State private var setupPresented = false
    @State private var reviewPresented = false
    @State private var activityPresented = false
    @State private var folderPresented = false
    @State private var folderError: String?
    @State private var wasBackgrounded = false
    @State private var previewIndex = 0
    @State private var photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)

    private var state: ImportProgress { model.progress }
    private var folder: CameraFolder { model.cameraFolder }
    private var watchFolder: Bool {
        scenePhase == .active && !folderPresented && !accountPresented && !setupPresented && folder.name != nil
    }
    private var complete: Bool { state.stage == .finished }
    private var working: Bool { model.isRunning && !model.waiting && !complete && model.error == nil }
    private var sample: Bool { model.input == .sample }
    private var photosBlocked: Bool { photos == .denied || photos == .restricted }

    private let accent = Color(red: 1, green: 0.48, blue: 0.32)
    private let backdrop = Color(uiColor: .systemGroupedBackground)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                summary
                if let error = model.reviewError { notice(error) }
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
                                Text("Optional · " + first.frame.rating)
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
                if model.waiting {
                    connection
                } else if state.stage != .connecting {
                    counts
                }
                if complete && !state.previews.isEmpty {
                    PhotoStrip(previews: state.previews, index: $previewIndex)
                }
                if !model.waiting, !model.isRunning, !sample, folder.name != nil {
                    folderStatus
                }
                actions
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
        .background(backdrop.ignoresSafeArea())
        .onChange(of: command, initial: true) {
            guard let action = command else { return }
            command = nil
            switch action {
            case .activity: activityPresented = true
            case .setup: setupPresented = true
            case .review: reviewPresented = true
            case .folder: folderPresented = true
            }
        }
        .tint(accent)
        .sheet(isPresented: $accountPresented) { PhotoAccountView(account: model.account) }
        .sheet(isPresented: $reviewPresented, onDismiss: {
            if scenePhase == .active && (model.waiting || wasBackgrounded) {
                wasBackgrounded = false
                model.activate()
            }
        }) { SuggestionReview(model: model).tint(accent) }
        .onChange(of: model.account.userID) { reviewPresented = false }
        #if targetEnvironment(simulator)
        .onChange(of: model.suggestions.isEmpty) { _, empty in
            if !empty && sample && ProcessInfo.processInfo.arguments.contains("-SampleReview") { reviewPresented = true }
        }
        #endif
        .confirmationDialog(state.selected == nil ? "Cancel this burst?" : "Cancel this edit?", isPresented: $cancelPresented, titleVisibility: .visible) {
            Button(state.selected == nil ? "Cancel burst" : "Cancel edit", role: .destructive) { model.start(.camera, recovery: .cancel) }
        } message: {
            Text("The server will discard this work. Your camera originals stay untouched.")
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
        .alert("Can’t open folder", isPresented: Binding(
            get: { folderError != nil }, set: { if !$0 { folderError = nil } }
        )) { Button("OK") {} } message: { Text(folderError ?? "") }
        .onChange(of: scenePhase, initial: true) { old, new in
            if new == .background {
                // The USB browser and Files scope require the foreground. The
                // durable queue and system-owned transfers do not.
                wasBackgrounded = model.pauseCameraIfNeeded()
            }
            guard new == .active, !reviewPresented, command != .review else { return }
            photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if !model.isRunning && (old == new || wasBackgrounded || model.activity.events.isEmpty) {
                wasBackgrounded = false
                model.activate()
            }
        }
        .onChange(of: model.isRunning) { _, running in
            if !running && wasBackgrounded && scenePhase == .active {
                wasBackgrounded = false
                model.activate()
            }
        }
        .onChange(of: state.stage) { old, new in
            if new == .connecting { previewIndex = 0 }
            if old == .authorizingPhotos { photos = PHPhotoLibrary.authorizationStatus(for: .addOnly) }
        }
        .task(id: watchFolder && !reviewPresented) {
            if watchFolder && !reviewPresented { await model.watchFolder() }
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

    private var source: String {
        switch model.input {
        case .sample: "Simulated camera and server"
        case .folder(let url): "Files · " + url.lastPathComponent
        case .camera:
            if model.needsSignIn { "Sony camera import" }
            else if state.sourceName == "Saved queue" && !model.waiting { "Saved queue" }
            else if let name = folder.name { "Auto import · " + name }
            else if !state.sourceName.isEmpty { state.sourceName }
            else { "USB camera" }
        }
    }

    private var summary: some View {
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Label(source, systemImage: sourceIcon)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(accent)
                    Spacer(minLength: 4)
                    if !model.needsSignIn {
                        Label(model.activity.elapsed(at: clock.date), systemImage: "stopwatch")
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            .accessibilityLabel("Elapsed time " + model.activity.elapsed(at: clock.date))
                    }
                }
                Text(model.title)
                    .font(.largeTitle.bold()).tracking(-1)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.needsSignIn && !model.waiting { milestones }
                if model.needsSignIn {
                    Text("Connect your Sony and sign in with your Neckardt Apps account. Codex ranks small previews. Muffly saves automatic picks to Photos and lets you review other suggestions.").foregroundStyle(.secondary)
                } else if let message = model.error {
                    Text(failedOperation).font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                    Text(message).foregroundStyle(.secondary)
                    if !model.stopped, !model.needsSettings, let hint = model.recoveryHint {
                        Text(hint).font(.subheadline)
                    }
                } else if model.waiting {
                    if let hint = model.cardHint { Text(hint).font(.callout.bold()) }
                    Text(waitingHint).foregroundStyle(.secondary)
                } else if complete {
                    Text(resultHint).foregroundStyle(.secondary)
                } else {
                    activeStep
                }
                if let seconds = model.delay(at: clock.date) {
                    notice("No update for \(seconds)s. " + delayHint)
                }
            }
        }
    }

    @ViewBuilder private var milestones: some View {
        if state.safeToUnplug {
            Label(sample || state.sourceName == "Saved queue" ? "1 · Copied to iPhone" : "1 · Safe to unplug",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.headline)
            if !sample && state.sourceName != "Saved queue" {
                Text("Keep the card as your backup.").font(.subheadline).foregroundStyle(.secondary)
            }
            if complete {
                Label("3 · Review", systemImage: "photo.stack").font(.headline)
            } else if model.error == nil && !model.isStopping {
                if state.canBackground {
                    Label(sample ? "2 · Processing" : "2 · You can switch apps", systemImage: "arrow.up.circle")
                        .font(.headline)
                    if !sample {
                        Text("iOS can pause work. Reopen Muffly to finish if needed, especially after a force quit.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else if state.stage == .offline {
                    Text("Saved offline. Reopen Muffly when you’re online to resume.").font(.subheadline)
                } else {
                    Text("Keep Muffly open while it queues the uploads.").font(.subheadline)
                }
            }
        } else if !complete && [.connecting, .preparing, .transferring, .reading].contains(state.stage) {
            Label(sample ? "1 · Copying to iPhone" : "1 · Keep the camera connected", systemImage: "cable.connector")
                .font(.headline)
            if state.total > 0 {
                Text("\(state.copied) of \(state.total) originals copied · Keep Muffly open")
                    .font(.subheadline.monospacedDigit())
                ProgressView(value: Double(state.copied), total: Double(state.total))
                    .accessibilityLabel("Originals copied")
            }
        }
        if !sample, let speed = state.timing.speed {
            Text(speed).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var sourceIcon: String {
        if model.error != nil { return model.stopped ? "pause.circle" : "exclamationmark.triangle" }
        if complete { return "checkmark.circle" }
        if sample { return "play.circle" }
        if case .folder = model.input { return "folder" }
        return folder.name == nil ? "cable.connector" : "folder"
    }

    private var failedOperation: String {
        let step = model.activity.source?.title ?? state.operation
        let detail = model.activity.source?.detail ?? state.item
        return step + (detail.map { " · " + $0 } ?? "")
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
        if model.activity.source == .authorizing {
            return "Waiting for iOS to allow access to the photos on your camera."
        }
        return "If the Sony appears in Files, select its DCIM folder once to enable automatic import."
    }

    private var resultHint: String {
        if state.total == 0, state.rawFiles == 0 { return "Choose a folder with ARW or DNG originals. JPEGs work as companions." }
        if state.skipped > 0 { return "Canceled shots stay on the camera." }
        if state.total == 0 { return "Muffly has already reviewed every supported shot here." }
        if state.picked == 0 && state.suggestionsAdded > 0 {
            return model.suggestions.isEmpty ? "All suggestions dismissed." : "No automatic picks. Keep any suggestions you like or continue importing."
        }
        if state.picked == 0 {
            return "Codex didn’t choose a frame from these bursts."
        }
        return model.previewOnly ? "Sample only. No uploads or changes to Photos." : "Find your edited JPEGs in Photos under Recently Saved."
    }

    private var delayHint: String {
        if state.stage == .authorizingPhotos || model.activity.source == .authorizing {
            return "Check for a permission prompt or review Muffly in Settings."
        }
        if model.waiting { return "If the card is visible in Files, select its folder again." }
        if state.stage == .connecting || state.stage == .transferring || state.stage == .reading {
            return "The camera may still be busy. Check its power and USB connection."
        }
        if [.selecting, .developing, .queued].contains(state.stage) {
            return "Still checking the server every three seconds. You can reopen Muffly to resume."
        }
        return "This step is taking longer than usual. You can stop and retry."
    }

    @ViewBuilder private var activeStep: some View {
        let note = model.activity.source?.detail ?? state.item
        if let note {
            HStack(spacing: 12) {
                if let data = state.current, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: 60, height: 48).clipShape(RoundedRectangle(cornerRadius: 7))
                        .accessibilityHidden(true)
                }
                Text(note).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        if case .cataloging(_, let percent, _) = model.activity.source, percent > 0 {
            ProgressView(value: Double(min(percent, 100)), total: 100)
        } else if state.stage == .connecting || state.stage == .preparing || state.stage == .authorizingPhotos {
            ProgressView().controlSize(.small)
        }
    }

    private var connection: some View {
        VStack(spacing: 13) {
            if folder.name != nil {
                folderStatus
            } else {
                row("Camera access", model.activity.source == .browsing ? "Allowed" : "Checking", "lock.open")
                Divider()
                row("USB discovery", model.activity.source == .browsing ? "Listening" : "Pending", "cable.connector")
                Divider()
                row("Saved folder", "None selected", "folder")
            }
            Divider()
            row("Save to Photos", photosLabel, "photo.on.rectangle")
        }
        .padding(16).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var folderStatus: some View {
        if let name = folder.name {
            VStack(spacing: 12) {
                row(name, folder.availability.label, "folder")
                if let last = folder.lastChecked {
                    row("Last check", last.formatted(date: .omitted, time: .standard), "clock")
                }
                if model.waiting {
                    row("Checks completed", String(folder.checkCount), "arrow.triangle.2.circlepath")
                }
            }
        }
    }

    private var photosLabel: String {
        switch photos {
        case .authorized, .limited: "Allowed"
        case .notDetermined: "Ask on first save"
        case .denied: "Denied"
        case .restricted: "Restricted"
        @unknown default: "Unknown"
        }
    }

    private func row(_ name: String, _ value: String, _ icon: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(name).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(value).fontWeight(.medium).multilineTextAlignment(.trailing).monospacedDigit()
        }
        .font(.subheadline).accessibilityElement(children: .combine)
    }

    private var counts: some View {
        VStack(alignment: .leading, spacing: 13) {
            if state.stage != .preparing {
                if state.total > 0 && ![.reading, .transferring].contains(state.stage) {
                    HStack {
                        Text("\(state.reviewed) of \(state.total) \(state.skipped > 0 ? "processed" : "reviewed")")
                        Spacer()
                        Text("\(state.picked) \(model.previewOnly ? "picked" : "saved")").bold()
                    }
                    .font(.subheadline.monospacedDigit())
                    if !complete {
                        ProgressView(value: Double(state.reviewed), total: Double(state.total))
                            .accessibilityLabel("Shots reviewed")
                    }
                }
                row("Already reviewed", String(state.knownShots), "clock.arrow.circlepath")
                if state.pending > 0 { row("Jobs remaining", String(state.pending), "tray.full") }
            }
            if state.sourceName != "Saved queue" { row("RAW files", String(state.rawFiles), "doc.on.doc") }
        }
        .padding(16).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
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
                Button(model.isStopping ? "Stopping…" : "Stop import") { model.stop() }
                    .buttonStyle(ImportButton()).disabled(model.isStopping)
            } else {
                if model.needsSettings || model.waiting && photosBlocked {
                    Button("Open Muffly settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }.buttonStyle(ImportButton())
                }
                if model.waiting {
                    if model.cardHint != nil {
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
        if model.error != nil { return model.stopped ? "Start again" : "Try again" }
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
