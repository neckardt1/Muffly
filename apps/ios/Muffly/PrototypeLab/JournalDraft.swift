import AVFAudio
import SwiftUI

/// A fresh editor per presentation. Neither path receives the journal or a feedback API.
struct JournalDraft: View {
    enum Purpose: String, Identifiable {
        case note = "Journal note"
        case critique = "Demo feedback"
        var id: Self { self }
    }
    let purpose: Purpose
    var personal = false
    let save: (ObservationSample.Event) -> Bool
    @State private var failed = false
    @State private var voice = LabVoice()
    @State private var time = Date.now
    @State private var reviewText: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    private var words: String { voice.words.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var editable: Bool { voice.phase == .idle || voice.phase == .review }

    var body: some View {
        @Bindable var draft = voice
        NavigationStack {
            Form {
                Section {
                    if purpose == .note {
                        DatePicker("Observed", selection: $time, in: ...Date.now)
                    }
                    controls
                    if let message = voice.message { Text(message).font(.footnote) }
                } header: {
                    Text(purpose == .note ? (personal ? "Private · On this iPhone" : "Fictional examples only") : "App design only · No personal details")
                } footer: {
                    Text("On-device transcription where supported. Temporary audio is discarded when you leave. Only the text you review can be used.")
                }
                if editable {
                    Section(purpose == .note ? "Note · Never sent to Dot" : "Separate feedback · No journal attached") {
                        TextField(purpose == .note ? (personal ? "Describe your observation" : "Describe a fictional observation") : "What should change in the demo?",
                                  text: $draft.words, axis: .vertical)
                            .lineLimit(3...10).autocorrectionDisabled().textInputAutocapitalization(.never)
                        if purpose == .note {
                            Button("Add note to timeline") {
                                guard !words.isEmpty else { return }
                                if save(.init(time: time, kind: .entryNote, recordedAt: .now, note: words)) {
                                    discard()
                                } else { failed = true }
                            }.disabled(words.isEmpty)
                        } else {
                            Button("Review feedback") {
                                voice.stopPlayback()
                                reviewText = "Dose journal demo feedback\n" + words
                            }.disabled(words.isEmpty)
                        }
                    }
                }
            }
            .navigationTitle(purpose.rawValue).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Discard") { discard() } } }
            .sheet(isPresented: Binding(get: { reviewText != nil }, set: { if !$0 { reviewText = nil } })) {
                if let reviewText {
                    NavigationStack {
                        List {
                            Text(reviewText)
                            Section {
                                ShareLink(item: reviewText) { Label("Share reviewed text", systemImage: "square.and.arrow.up") }
                            } footer: {
                                Text("To give Dot feedback, copy this text into your chat. Nothing is sent automatically.")
                            }
                        }.navigationTitle("Review feedback").navigationBarTitleDisplayMode(.inline)
                            .toolbar { Button("Back") { self.reviewText = nil } }
                    }
                }
            }
        }
        .task(id: voice.phase == .recording || voice.playing) {
            while !Task.isCancelled && (voice.phase == .recording || voice.playing) {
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
        .onDisappear { voice.discard() }
        .journalSaveError($failed).journalPrivacy()
    }

    @ViewBuilder private var controls: some View {
        switch voice.phase {
        case .idle:
            Button("Record voice note", systemImage: "mic.fill") {
                voice.start(nil)
            }.disabled(!voice.words.isEmpty)
        case .requesting:
            ProgressView("Preparing mic…")
        case .recording:
            HStack {
                Label("\(voice.seconds)s / 90s", systemImage: "waveform").monospacedDigit()
                Spacer()
                Button("Stop", systemImage: "stop.fill") { voice.stop() }.buttonStyle(.bordered).tint(.red)
            }
        case .transcribing:
            ProgressView("Transcribing on iPhone…")
        case .review:
            if voice.needsModel && voice.words.isEmpty {
                Button("Download English (US) for local transcription") { voice.transcribe(download: true) }
            }
            if voice.interrupted { Text("Recording interrupted. Check the draft before using it.") }
            HStack {
                Button(voice.playing ? "Stop replay" : "Replay") { voice.play() }
                Spacer()
                Button("Discard clip & text", role: .destructive) { voice.discard() }
            }.buttonStyle(.bordered)
        }
    }

    private func discard() {
        voice.discard()
        dismiss()
    }
}
