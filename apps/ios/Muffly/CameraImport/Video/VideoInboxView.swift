import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVKit
import AVFoundation

private func volume(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct VideoInboxView: View {
    let model: ImportModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            Group {
                if let inbox = model.videos, inbox.current {
                    VideoList(model: model, inbox: inbox)
                } else if let error = model.videoError {
                    ContentUnavailableView("Can’t open video imports", systemImage: "film", description: Text(error))
                } else { ProgressView() }
            }
            .navigationTitle("Video clips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(model.videos?.copying != nil)
                }
            }
            .onChange(of: phase, initial: true) { if phase == .active { model.resumeVideos() } }
        }
    }
}

private struct VideoList: View {
    let model: ImportModel
    @Bindable var inbox: VideoInbox
    @State private var files = false
    @State private var picker = false
    @State private var retry: (UUID, Int)?
    @State private var inspecting: VideoBatchItem?
    @State private var dismissing: VideoBatchItem?

    var body: some View {
        List {
            Section {
                Button("Choose from Files", systemImage: "externaldrive") { retry = nil; files = true }
                Button("Choose from Photos", systemImage: "photo.on.rectangle") { picker = true }
            } footer: {
                Text("Choose up to 20 original SDR H.264 or HEVC clips. For Sony, use CLIP. For DJI, choose the movie, skipping .LRF files. Keep Muffly open during copying and export.")
            }.disabled(inbox.copying != nil)
            Section {
                Toggle("Allow cellular uploads", isOn: Binding(get: { model.allowsCellularPhotos },
                    set: { model.setAllowsCellularPhotos($0) }))
                    .disabled(model.changingPhotoNetwork)
            } footer: {
                Text("Shared with photo imports. Clips and sound stay here. Ask Dot sends sampled stills, times and details for ready clips only.")
            }
            if let error = inbox.error {
                Section { Text(error).foregroundStyle(.orange) }
            }
            ForEach(inbox.batches) { batch in
                Section {
                    status(batch)
                    ForEach(batch.clips) { clip in
                        clipRow(batch, clip)
                    }
                    editorial(batch)
                    if batch.complete && !batch.needsSync {
                        Button("Clear finished batch") { inbox.hide(batch.id) }
                    }
                } header: {
                    Text(batch.source.rawValue + " · " + batch.date.formatted(date: .abbreviated, time: .standard))
                }
            }
        }
        .refreshable { inbox.resume() }
        .fileImporter(isPresented: $files, allowedContentTypes: [.movie], allowsMultipleSelection: retry == nil) { result in
            guard inbox.current else { return }
            switch result {
            case .failure(let error): inbox.error = error.localizedDescription
            case .success(let urls):
                let target = retry
                Task {
                    await inbox.importClips(source: .files, names: urls.map(\.lastPathComponent), retry: target) { i, to in
                        try await VideoMedia.copyFile(urls[i], to: to)
                    }
                }
            }
        }
        .sheet(isPresented: $picker) { VideoPicker(inbox: inbox, presented: $picker) }
        .sheet(item: $inspecting) { item in
            VideoInspector(inbox: inbox, batch: item.batch, number: item.clip)
        }
        .confirmationDialog("Remove Muffly’s working copy?", isPresented: Binding(
            get: { dismissing != nil }, set: { if !$0 { dismissing = nil } }
        ), titleVisibility: .visible, presenting: dismissing) { item in
            Button("Dismiss clip", role: .destructive) { inbox.dismiss(item.batch, item.clip) }
        } message: { _ in Text("Your original in Photos or Files stays untouched.") }
    }

    private func status(_ batch: VideoBatch) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let busy = inbox.copying == batch.id
            Text("\(batch.copied)/\(batch.clips.count) copied · " + volume(batch.totalBytes)).font(.headline)
            if busy {
                ProgressView(value: Double(batch.copied), total: Double(batch.clips.count))
                Text("Copying · Keep the source connected")
            } else if !batch.allCopied {
                Text("Incomplete · Keep originals. Only the copied clips are available.").foregroundStyle(.orange)
            } else if batch.source == .files && !batch.complete &&
                      inbox.batches.first(where: { $0.source == .files })?.id == batch.id {
                if model.copying || inbox.copying != nil {
                    Text("Another copy is in progress. Keep connected.")
                } else {
                    Label("Originals copied · Safe to unplug for this batch", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                }
            }
            let saved = batch.clips.filter { $0.stage == .saved }.count
            let dismissed = batch.clips.filter { $0.stage == .dismissed }.count
            Text("\(saved) saved · \(dismissed) dismissed · \(batch.clips.filter { !$0.decided }.count) remaining")
                .foregroundStyle(.secondary)
        }.font(.footnote)
    }

    @ViewBuilder private func clipRow(_ batch: VideoBatch, _ clip: VideoClip) -> some View {
        let item = VideoBatchItem(batch: batch.id, clip: clip.id)
        let exporting = inbox.exporting?.batch == batch.id && inbox.exporting?.clip == clip.id
        let preparing = inbox.preparing?.batch == batch.id && inbox.preparing?.clip == clip.id
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(clip.id) · " + clip.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if clip.bytes > 0 { Text(volume(clip.bytes)).font(.caption).foregroundStyle(.secondary) }
            }
            if let info = clip.info {
                Text("\(info.width)×\(info.height) · \(info.codec) · \(String(format: "%.2f", info.fps)) fps · \(ClipRange.clock(info.duration))" + (info.audio ? " · Audio" : " · Silent"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if exporting { Label("Exporting and saving…", systemImage: "film") }
            else if preparing { Label("Preparing local preview…", systemImage: "film.stack") }
            else {
                switch clip.stage {
                case .missing:
                    if inbox.copying != batch.id {
                        if batch.source == .files {
                            Button("Resume with this file") { retry = (batch.id, clip.id); files = true }
                                .disabled(inbox.copying != nil)
                        } else { Text("Missing · Choose this clip again from Photos.") }
                    }
                case .staged:
                    if let problem = clip.problem {
                        Text(problem).font(.footnote).foregroundStyle(.orange)
                        Button("Retry preview") { inbox.retryPreparation(batch.id, clip.id) }
                    } else { Text("Copied · Waiting for preview").font(.footnote) }
                case .ready:
                    if let image = UIImage(contentsOfFile: inbox.store.sheet(batch.id, clip.id).path) {
                        Button { inspecting = item } label: {
                            Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 7))
                        }.accessibilityLabel("Inspect clip \(clip.id)")
                    }
                    if let hint = batch.hints.first(where: { $0.clip == clip.id }) {
                        Text("Dot · " + hint.note).font(.subheadline)
                    }
                    Button("Play and trim", systemImage: "play.circle") { inspecting = item }
                case .writing:
                    Text("Save interrupted. Check Photos → Library → Sort by Recently Added before retrying.")
                    Button("Already in Photos") { inbox.checkedPhotos(batch.id, clip.id, present: true) }
                    Button("I checked · Return to review") { inbox.checkedPhotos(batch.id, clip.id, present: false) }
                case .saved, .verified:
                    if let range = clip.range {
                        Text((clip.stage == .saved ? "Saved" : "Marked present") + " · " +
                            ClipRange.clock(range.start) + " – " + ClipRange.clock(range.end)).font(.footnote)
                    }
                case .dismissed: Text("Dismissed").font(.footnote).foregroundStyle(.secondary)
                }
                if !clip.decided && clip.stage != .writing && inbox.copying != batch.id {
                    Button("Dismiss", role: .destructive) { dismissing = item }.font(.footnote)
                }
            }
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private func editorial(_ batch: VideoBatch) -> some View {
        let waiting = !model.allowsCellularPhotos && PhotoConnectivity.shared.wifiOrWired == false
        let count = batch.reviewIDs.count
        let excluded = batch.clips.count - count
        switch batch.review {
        case .local:
            if inbox.canAsk(batch) {
                VStack(alignment: .leading, spacing: 6) {
                    Button("Ask Dot · \(count) of \(batch.clips.count) · " + volume(Int64(batch.uploadBytes)),
                           systemImage: "bubble.left") { inbox.ask(batch.id) }
                    if excluded > 0 {
                        Text("\(excluded) excluded · Saved, dismissed or unavailable")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        case .queued, .waiting, .closing:
            VStack(alignment: .leading, spacing: 6) {
                if batch.review == .queued {
                    Text((waiting ? "Waiting for Wi-Fi" : "Sending stills") + " · " + volume(Int64(batch.uploadBytes)))
                } else if batch.review == .closing { Text("Clearing shared previews…") }
                else { Text("Sent \(count) of \(batch.clips.count) · Awaiting Dot’s picks") }
                if let error = inbox.networkErrors[batch.id] {
                    Text(error).font(.caption).foregroundStyle(.orange)
                    Button("Retry") { inbox.refresh(only: batch.id) }
                }
                if batch.review != .closing {
                    Button("Withdraw preview request") { inbox.stopReview(batch.id) }
                }
            }.font(.subheadline).buttonStyle(.borderless)
        case .ready:
            Text("Dot reviewed \(count) of \(batch.clips.count) · \(batch.hints.count) to consider")
                .font(.subheadline)
        case .closed: Text("Review closed").foregroundStyle(.secondary)
        }
    }
}

private struct VideoBatchItem: Identifiable {
    let batch: UUID
    let clip: Int
    var id: String { batch.uuidString + "-" + String(clip) }
}

private struct VideoPicker: UIViewControllerRepresentable {
    let inbox: VideoInbox
    @Binding var presented: Bool
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var options = PHPickerConfiguration()
        options.filter = .videos
        options.selectionLimit = 20
        options.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: options)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let host: VideoPicker
        init(_ host: VideoPicker) { self.host = host }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            host.presented = false
            guard !results.isEmpty, host.inbox.current else { return }
            let providers = results.map(\.itemProvider)
            let types = providers.map { provider in
                provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .movie) == true }
                    ?? UTType.movie.identifier
            }
            let names = types.enumerated().map { i, type in
                let ext = type == UTType.mpeg4Movie.identifier ? "mp4" : "mov"
                return "Video \(i + 1)." + ext
            }
            Task { @MainActor [host] in
                await host.inbox.importClips(source: .picker, names: names) { i, url in
                    try await withCheckedThrowingContinuation { continuation in
                        providers[i].loadFileRepresentation(forTypeIdentifier: types[i]) { file, error in
                            guard let file, error == nil else {
                                continuation.resume(throwing: VideoIssue.incomplete)
                                return
                            }
                            continuation.resume(with: Result { try VideoStore.stage(file, to: url) })
                        }
                    }
                }
            }
        }
    }
}

private struct VideoInspector: View {
    @Bindable var inbox: VideoInbox
    let batch: UUID
    let number: Int
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var player = AVPlayer()
    @State private var range = ClipRange(start: 0, end: 1)
    @State private var fullQuality = false
    @State private var loaded = false
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            if let group = inbox.batch(batch), let clip = group.clips.first(where: { $0.id == number }),
               let info = clip.info, inbox.current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VideoPlayer(player: player)
                            .frame(height: info.height > info.width ? 370 : 230)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        if clip.proxyBytes > 0 {
                            Toggle("Play original · " + volume(clip.bytes), isOn: $fullQuality)
                                .onChange(of: fullQuality) { load(clip) }
                            Text("Local preview " + volume(clip.proxyBytes) + " · Keeper always uses the original.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let hint = group.hints.first(where: { $0.clip == number }) {
                            Text("Dot · " + hint.note)
                            Button("Use \(ClipRange.clock(hint.start_ms)) – \(ClipRange.clock(hint.end_ms))") {
                                range = hint.range
                                playRange()
                            }
                        }
                        if loaded {
                            trimControl(start: true, duration: info.duration)
                            trimControl(start: false, duration: info.duration)
                            HStack {
                                Button("Play selection", systemImage: "play.fill") { playRange() }
                                Spacer()
                                Button("Reset") { range = info.full; seek(0) }
                            }
                            Text("Selection · " + ClipRange.clock(range.length)).monospacedDigit()
                            if let error = inbox.error { Text(error).foregroundStyle(.orange) }
                            if inbox.exporting != nil {
                                ProgressView("Saving · Keep Muffly open")
                            } else if clip.stage == .writing {
                                Text("Check Photos before retrying. Return to the list to confirm.")
                            } else {
                                Button(range == info.full ? "Keep full clip" : "Keep trimmed copy") {
                                    player.pause()
                                    Task {
                                        await inbox.keep(batch, clip: number, range: range)
                                        if inbox.batch(batch)?.clips.first(where: { $0.id == number })?.stage == .saved {
                                            dismiss()
                                        }
                                    }
                                }.buttonStyle(.borderedProminent).controlSize(.large)
                                Text("Adds a new copy to Photos. Trims are re-encoded at source dimensions with source audio if present. No grading or stabilization.")
                                    .font(.footnote).foregroundStyle(.secondary)
                                Button("Dismiss clip", role: .destructive) { confirming = true }
                            }
                        }
                    }
                    .padding()
                }
                .navigationTitle(clip.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Back") { dismiss() } }
                }
                .onAppear {
                    if !loaded { range = clip.range ?? info.full; loaded = true }
                    load(clip)
                }
                .confirmationDialog("Discard only Muffly’s copy?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Dismiss clip", role: .destructive) {
                        player.pause()
                        inbox.dismiss(batch, number)
                        dismiss()
                    }
                }
            }
        }
        .onChange(of: phase) {
            if phase != .active && loaded { inbox.remember(batch, clip: number, range: range) }
        }
        .onDisappear {
            player.pause()
            player.replaceCurrentItem(with: nil)
            if loaded { inbox.remember(batch, clip: number, range: range) }
        }
    }

    private func load(_ clip: VideoClip) {
        let file = !fullQuality && clip.proxyBytes > 0 ? inbox.store.proxy(batch, number) : inbox.store.movie(batch, clip)
        player.replaceCurrentItem(with: AVPlayerItem(url: file))
        seek(range.start)
    }

    private func seek(_ ms: Int) {
        player.pause()
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.seek(to: CMTime(value: Int64(ms), timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func playRange() {
        seek(range.start)
        player.currentItem?.forwardPlaybackEndTime = range.timeRange.end
        player.play()
    }

    private func trimControl(start: Bool, duration: Int) -> some View {
        let binding = Binding<Double>(get: { Double(start ? range.start : range.end) }, set: { value in
            let ms = Int(value.rounded())
            if start { range.start = min(range.end - 1, max(0, ms)) }
            else { range.end = max(range.start + 1, min(duration, ms)) }
            seek(start ? range.start : range.end - 1)
        })
        return VStack(spacing: 0) {
            HStack {
                Text((start ? "In  " : "Out  ") + ClipRange.clock(Int(binding.wrappedValue)))
                    .font(.subheadline.monospacedDigit())
                Spacer()
                Button("Set here") {
                    let seconds = player.currentTime().seconds
                    if seconds.isFinite { binding.wrappedValue = seconds * 1000 }
                }.font(.subheadline)
            }
            Slider(value: binding, in: 0...Double(duration), step: 1)
                .accessibilityLabel(start ? "Start time" : "End time")
        }
    }
}
