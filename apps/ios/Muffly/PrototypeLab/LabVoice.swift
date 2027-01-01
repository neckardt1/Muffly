import AVFoundation
import Speech
import SwiftUI

/// The only context the trial can contribute is a fixed screen name and a relative time.
enum LabScreen: String {
    case gallery = "Gallery", score = "Score", time = "Time", changes = "Changes"
    case source = "Source", importing = "Import", shortlist = "Shortlist", processing = "Processing", results = "Results"
    case photo = "Photo", compare = "Compare", review = "Review", compose = "New round", done = "Finished"
}

struct LabScreenKey: PreferenceKey {
    static let defaultValue = LabScreen.gallery
    static func reduce(value: inout LabScreen, nextValue: () -> LabScreen) { value = nextValue() }
}

extension View {
    func labScreen(_ screen: LabScreen) -> some View { preference(key: LabScreenKey.self, value: screen) }
}

struct LabTrace {
    private var skipped = false
    private(set) var visits: [(Int, LabScreen)] = []

    mutating func visit(_ screen: LabScreen, seconds: Int) {
        guard visits.last?.1 != screen else { return }
        if visits.count == 10 {
            skipped = true
            visits.remove(at: 1)
        }
        visits.append((seconds, screen))
    }

    var text: String {
        var labels = visits.map { String(format: "%d:%02d ", $0.0 / 60, $0.0 % 60) + $0.1.rawValue }
        if skipped { labels.insert("…", at: 1) }
        return labels.joined(separator: " → ")
    }

    func comment(_ transcript: String) -> String? {
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        return words + "\n\n" + text
    }
}

/// Excluded from backup. Releasing the draft also removes its recording.
final class LabVoiceClip {
    let url: URL

    init(folder: URL = FileManager.default.temporaryDirectory) {
        _ = Self.cleanAtFirstEntry
        url = folder.appendingPathComponent("Lab-\(UUID()).m4a")
    }

    func protect() throws {
        let files = FileManager.default
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        // Simulator doesn't expose the iPhone data protection class.
        #if !targetEnvironment(simulator)
        let attributes = try files.attributesOfItem(atPath: url.path)
        guard attributes[.protectionKey] as? FileProtectionType == .complete else {
            throw CocoaError(.fileWriteNoPermission)
        }
        #endif
    }

    // A crash may skip deinit. Only clean this feature’s files, once per process.
    static let cleanAtFirstEntry = removeOrphans(in: FileManager.default.temporaryDirectory)
    static func removeOrphans(in folder: URL) -> Int {
        let files = FileManager.default
        var removed = 0
        for file in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? [] {
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "m4a", name.hasPrefix("Lab-"),
                  UUID(uuidString: String(name.dropFirst(4))) != nil,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            do { try files.removeItem(at: file); removed += 1 } catch { continue }
        }
        return removed
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

@available(iOS 26, *)
enum LabDictation {
    enum Problem: Error { case missingModel, installFailed, unsupported, noWords }

    static func transcribe(_ url: URL, download: Bool = false) async throws -> String {
        let module = DictationTranscriber(locale: Locale(identifier: "en-US"), preset: .longDictation)
        let status = await AssetInventory.status(forModules: [module])
        guard status != .unsupported else { throw Problem.unsupported }
        if status != .installed {
            guard download else { throw Problem.missingModel }
            do {
                let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
                try await request?.downloadAndInstall()
            } catch {
                throw Problem.installFailed
            }
            try Task.checkCancellation()
            guard await AssetInventory.status(forModules: [module]) == .installed else { throw Problem.missingModel }
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        let file = try AVAudioFile(forReading: url)
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            var parts = [String]()
            for try await result in module.results where result.isFinal {
                try Task.checkCancellation()
                parts.append(String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Problem.noWords }
            return text
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}

@MainActor @Observable
final class LabVoice {
    enum Phase { case idle, requesting, recording, transcribing, review }
    private(set) var phase = Phase.idle
    private(set) var variant: GalleryVariant?
    private(set) var trace = LabTrace()
    private(set) var seconds = 0
    private(set) var playing = false
    var screen = LabScreen.gallery {
        didSet {
            if variant != nil && phase == .recording { trace.visit(screen, seconds: Int(recorder?.currentTime ?? Double(seconds))) }
        }
    }
    var words = ""
    var message: String?
    private(set) var needsModel = false
    private(set) var interrupted = false
    var receipt: UUID?
    var editor = false
    @ObservationIgnored private var clip: LabVoiceClip?
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    var comment: String? { trace.comment(words) }
    var localAudio: URL? { phase == .review ? clip?.url : nil }

    func reply(for decision: CameraDecision) -> PilotReply? {
        guard phase == .review, let variant, decision.variants.contains(variant),
              let comment, comment.count <= 2000 else { return nil }
        return PilotReply(.comment, variant: variant, note: comment, live: false, decision: decision)
    }

    // No camera variant means no feedback payload or screen trace.
    func start(_ target: GalleryVariant?) {
        guard phase == .idle else { return }
        receipt = nil
        variant = target
        message = nil
        phase = .requesting
        work = Task { [weak self] in
            let granted = await AVAudioApplication.requestRecordPermission()
            guard let self, !Task.isCancelled, phase == .requesting else { return }
            guard granted else {
                discard()
                message = "Microphone is off. Allow it in Settings to record, or type instead."
                return
            }
            // The permission prompt can close just before the scene becomes active.
            for _ in 0..<10 where UIApplication.shared.applicationState == .inactive {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, phase == .requesting else { return }
            guard UIApplication.shared.applicationState == .active else {
                discard()
                message = "Tap Voice note again when the app is active."
                return
            }
            do {
                let audio = LabVoiceClip()
                clip = audio
                try activate(.record)
                let input = try AVAudioRecorder(url: audio.url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
                    AVSampleRateKey: 44100, AVEncoderBitRateKey: 64000
                ])
                recorder = input
                guard input.prepareToRecord() else { throw CocoaError(.fileWriteUnknown) }
                try audio.protect()
                guard input.record(forDuration: 90) else { throw CocoaError(.fileWriteUnknown) }
                phase = .recording
                if target != nil { trace.visit(screen, seconds: 0) }
            } catch {
                discard()
                message = "Recording couldn’t start. Check the microphone or try a typed comment."
            }
        }
    }

    func tick() {
        if phase == .recording {
            if let recorder, recorder.isRecording { seconds = Int(recorder.currentTime) }
            else { stop(interrupted: seconds < 89) }
        }
        if playing && player?.isPlaying != true { stopPlayback() }
    }

    func interrupt() {
        if phase == .requesting { discard() }
        if phase == .recording { stop(interrupted: true) }
        stopPlayback()
    }

    func stop(interrupted: Bool = false) {
        guard phase == .recording else { return }
        recorder?.stop()
        recorder = nil
        restore()
        self.interrupted = interrupted
        transcribe()
    }

    func transcribe(download: Bool = false) {
        guard let url = clip?.url, words.isEmpty, phase == .recording || phase == .review else { return }
        stopPlayback()
        phase = .transcribing
        work = Task { [weak self] in
            var draft = ""
            var warning: String?
            var missing = false
            do {
                if #available(iOS 26, *) {
                    do {
                        draft = try await LabDictation.transcribe(url, download: download)
                    } catch LabDictation.Problem.missingModel {
                        missing = true
                        warning = "Download English (US) for on-device transcription, or type your note."
                    } catch LabDictation.Problem.installFailed {
                        missing = true
                        warning = "Download failed. Check your connection or type a note."
                    } catch LabDictation.Problem.unsupported {
                        warning = "Local dictation isn’t available on this device. Listen and type your note."
                    }
                } else {
                    warning = "On-device transcription needs iOS 26. Listen and type your note."
                }
            } catch {
                warning = "No words recognized. Listen and type, or retry."
            }
            guard let self, !Task.isCancelled, phase == .transcribing else { return }
            words = draft
            needsModel = missing
            message = warning
            phase = .review
            editor = true
        }
    }

    func play() {
        if playing { stopPlayback(); return }
        guard phase == .review, let clip else { return }
        do {
            try activate(.playback)
            let sound = try AVAudioPlayer(contentsOf: clip.url)
            player = sound
            guard sound.play() else { throw CocoaError(.fileReadCorruptFile) }
            playing = true
        } catch {
            stopPlayback()
            message = "Couldn’t replay this clip. You can still edit the text."
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = false
        if recorder == nil { restore() }
    }

    private func activate(_ category: AVAudioSession.Category) throws {
        let session = AVAudioSession.sharedInstance()
        previous = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(category, mode: .default)
        try session.setActive(true)
    }

    private func restore() {
        guard let previous else { return }
        self.previous = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
    }

    func discard() {
        work?.cancel()
        work = nil
        recorder?.stop()
        recorder = nil
        stopPlayback()
        clip = nil
        editor = false
        words = ""
        needsModel = false
        interrupted = false
        message = nil
        trace = LabTrace()
        seconds = 0
        variant = nil
        phase = .idle
    }
}

struct LabVoiceBar: View {
    @Bindable var voice: LabVoice
    let decision: CameraDecision
    let running: GalleryVariant?
    let select: (GalleryVariant) -> Void
    let signedIn: Bool
    let history: [PilotReply]
    let sending: Set<UUID>
    let save: (PilotReply, URL?) -> Bool
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss

    private func control(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.headline).foregroundStyle(Color.coastAccent)
            .frame(width: 38, height: 38).background(Color.coastAccent.opacity(0.15), in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                if running != nil {
                    Button {
                        voice.interrupt()
                        dismiss()
                    } label: { control("chevron.left") }
                    .buttonStyle(.plain).accessibilityLabel("Back to Prototype Lab")
                    .accessibilityIdentifier("lab-back")
                }
                switch voice.phase {
                case .idle:
                    if let running {
                        LabSwitcher(decision: decision, selected: running, select: select)
                            .frame(maxWidth: .infinity)
                        Button { voice.start(running) } label: { control("mic.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Voice note")
                            .accessibilityHint("Record feedback on " + decision.title(running))
                            .accessibilityIdentifier("voice-start")
                    }
                case .requesting:
                    Text("Preparing mic…")
                    Spacer()
                    Button("Cancel") { voice.discard() }
                case .recording:
                    if let target = voice.variant {
                        Text(decision.title(target)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(String(format: "%d:%02d", voice.seconds / 60, voice.seconds % 60))
                        .monospacedDigit().foregroundStyle(.red).fixedSize()
                    Button("Discard", systemImage: "trash") { voice.discard() }
                        .labelStyle(.iconOnly).accessibilityIdentifier("voice-cancel")
                    Button("Stop", systemImage: "stop.fill") { voice.stop() }
                        .tint(.red).accessibilityIdentifier("voice-stop")
                case .transcribing:
                    ProgressView(voice.needsModel ? "Preparing English…" : "Transcribing on iPhone…")
                    Spacer()
                    Button("Discard") { voice.discard() }
                case .review:
                    if let running {
                        LabSwitcher(decision: decision, selected: running, select: select)
                            .frame(maxWidth: .infinity)
                    } else if let target = voice.variant {
                        Text(decision.title(target)).foregroundStyle(.secondary)
                        Spacer()
                    }
                    Button("Review note", systemImage: "waveform") { voice.editor = true }
                        .accessibilityIdentifier("voice-review")
                }
            }
            .font(.subheadline.weight(.semibold)).buttonStyle(.bordered).buttonBorderShape(.capsule)
            .padding(.horizontal, 10).frame(minHeight: 50)
            if voice.phase == .idle, voice.receipt != nil {
                HStack {
                    if let id = voice.receipt, let reply = history.first(where: { $0.id == id }) {
                        if let variant = reply.variant, running != variant {
                            Text(decision.title(variant)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if sending.contains(id) {
                            ProgressView("Sending…")
                        } else if reply.delivery == .failed || reply.delivery == .pending {
                            Button(reply.delivery == .pending ? "Check delivery" : "Retry send", systemImage: "arrow.clockwise") { _ = save(reply, nil) }
                                .accessibilityIdentifier("voice-retry")
                        } else if reply.delivery == .pendingExpired {
                            Button("Pending · Audio expired", systemImage: "arrow.clockwise") { _ = save(reply, nil) }
                                .accessibilityHint("Check delivery")
                        } else if reply.delivery == .sentExpired {
                            Text("Sent · Audio expired")
                        } else if reply.delivery == .missing {
                            Text("Not sent · Record again")
                        } else {
                            Label(reply.delivery == .sent ? "Sent with audio" : "Saved here", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }.font(.footnote.weight(.medium)).padding(.bottom, 5)
            }
            if voice.phase == .idle, let message = voice.message {
                Text(message).font(.footnote).padding(.horizontal).padding(.bottom, 6)
            }
        }
        .background(.bar)
        .tint(.coastAccent)
        .task(id: voice.phase) {
            while !Task.isCancelled && voice.phase == .recording {
                voice.tick()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onChange(of: scene) { _, state in
            if state == .background || (state == .inactive && voice.phase != .requesting) { voice.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notice in
            if notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                voice.interrupt()
            }
        }
        .sheet(isPresented: $voice.editor, onDismiss: { voice.stopPlayback() }) {
            if let target = voice.variant { editor(target) }
        }
    }

    private func editor(_ target: GalleryVariant) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label(decision.title(target), systemImage: "waveform").font(.headline)
                        Spacer()
                        Button(voice.playing ? "Stop" : "Play", systemImage: voice.playing ? "stop.fill" : "play.fill") {
                            voice.play()
                        }.accessibilityIdentifier("voice-play")
                    }
                    Text(voice.trace.text).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityIdentifier("voice-context")
                    if voice.interrupted {
                        Text("Recording stopped early. Review the captured portion.").font(.footnote)
                    }
                    if let message = voice.message {
                        Text(message).font(.subheadline)
                        if voice.words.isEmpty {
                            Button(voice.needsModel ? "Download and transcribe" : "Retry transcription") {
                                voice.editor = false
                                voice.transcribe(download: voice.needsModel)
                            }
                        }
                    }
                    TextField("Add or edit your note", text: $voice.words, axis: .vertical)
                        .lineLimit(3...10).padding(14).background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                        .privacySensitive().accessibilityIdentifier("voice-words")
                    Text(signedIn
                        ? "Dot gets your note, screen timeline and original audio, even if you edit the text. Audio expires after 24 hours."
                        : "This note saves on this iPhone. Audio is deleted when you save, discard or leave the Lab.")
                        .font(.footnote).foregroundStyle(.primary)
                    let count = voice.comment?.count ?? 0
                    if count > 2000 { Text("Trim \(count - 2000) characters to send.").font(.footnote) }
                    Button {
                        guard let reply = voice.reply(for: decision), let audio = voice.localAudio else { return }
                        if save(reply, signedIn ? audio : nil) {
                            voice.receipt = reply.id
                            voice.discard()
                        } else {
                            voice.message = "Couldn’t save. Your draft is still here."
                        }
                    } label: {
                        Text(signedIn ? "Send to Dot" : "Save on iPhone")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black).tint(.coastAmber)
                    .disabled(count == 0 || count > 2000).accessibilityIdentifier("voice-send")
                    if !signedIn, let url = voice.localAudio {
                        ShareLink(item: url) {
                            Label("Share audio separately…", systemImage: "square.and.arrow.up")
                                .font(.footnote.weight(.medium))
                        }.frame(maxWidth: .infinity, minHeight: 36)
                    }
                }.padding(.horizontal, 20).padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Voice note").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard", role: .destructive) { voice.discard() }.accessibilityIdentifier("voice-discard")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Later") { voice.editor = false } }
            }
        }
        .presentationDetents([.fraction(0.65), .large])
        .task(id: voice.playing) {
            while !Task.isCancelled && voice.playing {
                voice.tick()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
