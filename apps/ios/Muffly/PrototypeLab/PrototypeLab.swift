import SwiftUI

// The six original raw strings are persisted on device. New entries persist
// only their stable slug. Neither button order nor translated copy is an ID.
struct GalleryVariant: RawRepresentable, Identifiable, Codable, Hashable {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }
    static let originalCut = Self(rawValue: "Original Cut")
    static let closeLook = Self(rawValue: "Close Look")
    static let lightTable = Self(rawValue: "Light Table")
    static let cut = Self(rawValue: "The Cut")
    static let compare = Self(rawValue: "Compare changes")
    static let grid = Self(rawValue: "Switch rounds")

    var id: String {
        switch self {
        case .originalCut: "original-cut"
        case .closeLook: "close-look"
        case .lightTable: "light-table"
        case .cut: "cut"
        case .compare: "compare"
        case .grid: "grid"
        default: rawValue
        }
    }

    var wireID: String {
        switch self {
        case .originalCut, .compare, .lightTable: "A"
        case .closeLook, .grid, .cut: "B"
        default: rawValue
        }
    }
}

struct PilotReply: Codable, Identifiable, Equatable {
    enum Action: String, Codable {
        case comment = "Comment"
        case pick = "Pick"
        case neither = "Neither"
    }
    // Historical design revision, preserved across shared Lab chrome changes.
    // The app build separately identifies the exact compiled shell.
    static let decision = CameraDecision.rounds.id
    static let revision = "coast-9b0aeafa639b"
    let id: UUID
    let date: Date
    let decisionID: String
    let revisionID: String
    let build: String
    let variant: GalleryVariant?
    let action: Action
    let note: String
    let live: Bool
    let commentOn: GalleryVariant?
    var delivery: Delivery?
    var audioSHA256: String?
    private var variantTitle: String?

    init(_ action: Action, variant: GalleryVariant?, note: String, live: Bool, decision: CameraDecision = .rounds,
         commentOn: GalleryVariant? = nil) {
        id = UUID()
        date = .now
        decisionID = decision.contractID
        revisionID = decision.revision
        build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        self.action = action
        self.variant = action == .neither ? nil : variant
        if case .experiment = decision { variantTitle = self.variant.map(decision.title) }
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.live = live
        self.commentOn = self.note.isEmpty ? nil : commentOn ?? self.variant
    }

    var title: String {
        let name = variant.map { " · " + (variantTitle ?? (decisionID == CameraDecision.marks.id ? CameraDecision.marks.title($0) : $0.rawValue)) } ?? ""
        return action.rawValue + name + (live ? " · Live" : "")
    }

    var receipt: String {
        "\(decisionID) / \(revisionID) / build \(build)\n\(title)\n\(note)\n\(date.ISO8601Format()) · \(id.uuidString)"
    }

    static func current(in replies: [Self], decision: CameraDecision = .rounds) -> Self? {
        replies.last { decision.contains($0) && $0.action != .comment }
    }
}

// Each account and the local signed-out device have separate, non-roaming histories.
struct PilotJournal {
    let file: URL
    let owner: UUID?
    init(owner: UUID?, root: URL = .applicationSupportDirectory) {
        self.owner = owner
        file = root.appending(path: "PrototypeLab", directoryHint: .isDirectory)
            .appending(path: (owner?.uuidString ?? "device") + ".json")
    }
    func read() throws -> [PilotReply] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([PilotReply].self, from: Data(contentsOf: file))
    }
    func record(_ reply: PilotReply) throws -> [PilotReply] {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var protection = URLResourceValues()
        protection.isExcludedFromBackup = true
        try folder.setResourceValues(protection)
        var history = try read()
        if let index = history.firstIndex(where: { $0.id == reply.id }) {
            let saved = history[index]
            guard saved.updating(.pending) == reply.updating(.pending) else { throw URLError(.badServerResponse) }
            if saved.delivery == .sent || saved.delivery == .sentExpired { return history }
            history[index] = reply
        } else {
            history.append(reply)
        }
        try JSONEncoder().encode(history).write(to: file, options: [.atomic, .completeFileProtection])
        return history
    }
}

enum CameraDecision: Identifiable, Equatable {
    case inspection, pair, rounds, marks, experiment(LabExperiment)

    static var allCases: [Self] {
        LabExperiment.catalog.map(Self.experiment) + [.inspection, .pair, .rounds, .marks]
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.revision == rhs.revision }

    var id: String {
        switch self {
        case .inspection: "inspection"
        case .pair: "pair"
        case .rounds: "camera.review.second-round"
        case .marks: "camera.review.selection-marks"
        case .experiment(let trial): trial.id + ":" + trial.revision
        }
    }
    // Earlier trials revisited the same question. The wire identity is (decision, revision).
    var contractID: String {
        switch self {
        case .experiment(let trial): trial.id
        case .inspection, .pair: Self.rounds.id
        case .rounds, .marks: id
        }
    }
    var revision: String {
        switch self {
        case .experiment(let trial): trial.revision
        // Preserve the original design IDs. Shared Lab navigation is not a new comparison.
        case .inspection: "look-5bc458d092f1"
        case .pair: "pair-6106d7b2bec3"
        case .marks, .rounds: PilotReply.revision
        }
    }
    func contains(_ reply: PilotReply) -> Bool {
        reply.decisionID == contractID && reply.revisionID == revision
    }
    var variants: [GalleryVariant] {
        switch self {
        case .experiment(let trial): trial.variants.map { GalleryVariant(rawValue: $0.id) }
        case .inspection: [.originalCut, .closeLook]
        case .pair: [.lightTable, .cut]
        case .marks, .rounds: [.compare, .grid]
        }
    }
    // Display badges are positional. Past submissions use their own stable identity.
    func badge(_ variant: GalleryVariant) -> String {
        guard let index = variants.firstIndex(of: variant) else { return "–" }
        if index < 26 { return String(UnicodeScalar(65 + index)!) }
        return String(index + 1)
    }

    var expanded: Bool {
        if case .experiment = self { return true }
        return self == .inspection
    }
    var namedChoices: Bool { self == .inspection || self == .pair }
    var heading: String {
        switch self {
        case .experiment(let trial): trial.heading
        case .inspection: "Inspecting photos"
        case .pair: "Reviewing picks"
        case .rounds: "Earlier galleries"
        case .marks: "Selection marks"
        }
    }
    var question: String {
        if case .experiment(let trial) = self { return trial.question }
        if self == .inspection { return "Which view helps you decide what to keep?" }
        if self == .pair { return "Which review feels more natural?" }
        return self == .rounds ? "Which view makes changes easier to spot?" : "Which style makes your picks easier to spot?"
    }
    var task: String {
        if case .experiment(let trial) = self { return trial.task }
        if self == .inspection { return "In Time, compare the two cliff portraits at 6:21 and 6:22. Try 9.0+ in Close Look." }
        if self == .pair { return "Uncheck the first portrait in each gallery, then review the remaining 11 picks." }
        return self == .rounds ? "Tap “Pick top 3” in both galleries." : "Deselect a few photos, then scan the grid."
    }
    func title(_ variant: GalleryVariant) -> String {
        if case .experiment(let trial) = self {
            return trial.variants.first { $0.id == variant.id }?.title ?? variant.id
        }
        if self != .marks { return variant.rawValue }
        return variant == .compare ? "Checks only" : "Checks + border"
    }
    func detail(_ variant: GalleryVariant) -> String {
        switch (self, variant) {
        case (.experiment(let trial), _): trial.variants.first { $0.id == variant.id }?.detail ?? ""
        case (.inspection, .originalCut):
            "The Cut as before. Switch to Time and open a portrait to see its score."
        case (.inspection, .closeLook):
            "Try 9.0+ in Time, tap a score below a photo and pinch to inspect it. The filter only changes what you see. This trial uses the first cut."
        case (.pair, .lightTable):
            "Pi · Swipe through large previews. Tap New round to refine your picks, then step through changes one at a time."
        case (.pair, .cut):
            "Claude · Scan the grid by confidence. Ask for a new cut, then switch rounds to compare your picks."
        case (.rounds, .compare):
            "See which photos joined or left the selection. Tap a changed photo, then keep the first round or use the new one."
        case (.rounds, .grid):
            "Stay in the grid. Switch between Round 1 and Round 2 to check or edit either set of picks."
        case (.marks, .compare):
            "A check in the corner marks each pick. The rest of the photo stays clear."
        case (.marks, .grid):
            "A gold edge surrounds every checked photo, so you can follow the selection across the grid."
        default: variant.rawValue
        }
    }
}

struct PrototypeLab: View {
    let journal: PilotJournal
    let api: AccountAPI?
    @Environment(\.dismiss) private var dismiss
    @State private var replies = [PilotReply]()
    @State private var voices = Dictionary(uniqueKeysWithValues: CameraDecision.allCases.map { ($0.id, LabVoice()) })
    @State private var confirmExit = false
    @State private var sending = Set<UUID>()
    @State private var failed = false
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    NavigationLink {
                        let activeOwner = api?.active == true && api?.owner == journal.owner ? journal.owner : nil
                        ObservationTrial(owner: activeOwner, email: api?.account.email) {
                            api?.active == true ? api?.owner : nil
                        }.id(activeOwner)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "waveform.path.ecg").font(.title2).foregroundStyle(Color(uiColor: .systemTeal))
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Dose journal").font(.headline)
                                Text("Private on this iPhone or try a demo").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }.padding().background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
                    }.buttonStyle(.plain).accessibilityLabel("Dose journal")
                    .disabled(voices.values.contains { $0.phase != .idle })
                    ForEach(CameraDecision.allCases) { decision in
                        if decision == .inspection {
                            VStack(alignment: .leading, spacing: 7) {
                                Text("Photo review").font(.largeTitle.bold())
                                Text(
                                    "Try a closer look at The Cut. Both views start with the same 24 photos and 12 picks."
                                )
                                .foregroundStyle(.primary.opacity(0.76)).fixedSize(horizontal: false, vertical: true)
                            }.padding(.horizontal, 4)
                        }
                        if decision == .pair {
                            Text("Earlier trials").font(.title3.bold()).padding(.top, 8)
                            OriginalPrompts(api: api)
                        }
                        DecisionCard(
                            decision: decision, voice: voices[decision.id]!, history: replies.filter(decision.contains),
                            unavailable: unavailable, signedIn: api != nil, sending: sending, save: send)
                    }
                    if api != nil {
                        Text("Each decision is sent separately. Your original prompts stay out of feedback.")
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 5)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Prototype Lab").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if voices.values.contains(where: { $0.phase != .idle }) { confirmExit = true }
                        else { dismiss() }
                    }
                }
            }
            .confirmationDialog("Discard unsent voice notes?", isPresented: $confirmExit, titleVisibility: .visible) {
                Button("Discard and leave", role: .destructive) {
                    voices.values.forEach { $0.discard() }
                    dismiss()
                }
                Button("Keep reviewing", role: .cancel) {}
            }
            .onAppear {
                _ = LabVoiceClip.cleanAtFirstEntry
                PilotAudio.prune()
                do {
                    replies = try journal.read()
                    unavailable = false
                } catch {
                    unavailable = true
                    failed = true
                }
            }
            .alert("Feedback unavailable", isPresented: $failed) {
                Button("OK") {}
            } message: {
                Text("Couldn’t access this device’s history. No feedback was changed.")
            }
        }.tint(.coastAccent)
    }

    private func send(_ submission: PilotReply, recording: URL?) -> Bool {
        guard let api else { return record(submission) }
        guard api.active, journal.owner == api.owner, !sending.contains(submission.id) else { return false }
        // Persist the exact request before the network call. A retry uses this snapshot, never the current draft.
        var draft = submission
        let cache = PilotAudio(owner: api.owner, request: submission.id)
        if let recording {
            guard submission.delivery == nil, submission.audioSHA256 == nil,
                  let digest = try? cache.prepare(recording) else { return false }
            draft.audioSHA256 = digest
        }
        let pending = draft.updating(draft.delivery == .pendingExpired ? .pendingExpired : .pending)
        guard record(pending) else {
            if recording != nil { cache.remove() }
            return false
        }
        sending.insert(pending.id)
        Task { @MainActor in
            defer { sending.remove(pending.id) }
            var result: PilotReply.Delivery = pending.delivery == .pendingExpired ? .pendingExpired : .failed
            do {
                result = try await pending.submit(using: api)
                if result == .pending {
                    try await Task.sleep(for: .seconds(2))
                    result = try await pending.submit(using: api)
                }
            } catch {
                // A lost response may already have committed. Keep its id for a safe retry.
            }
            guard api.active else { return }
            _ = record(pending.updating(result))
        }
        return true
    }

    private func record(_ reply: PilotReply) -> Bool {
        do {
            replies = try journal.record(reply)
            unavailable = false
            return true
        } catch {
            failed = true
            return false
        }
    }
}

private struct DecisionCard: View {
    let decision: CameraDecision
    let voice: LabVoice
    let history: [PilotReply]
    let unavailable: Bool
    let signedIn: Bool
    let sending: Set<UUID>
    let save: (PilotReply, URL?) -> Bool
    @State private var pick: GalleryVariant?
    @State private var neither = false
    @State private var noteTarget: GalleryVariant?
    @State private var optionalOpen = false
    @State private var running: GalleryVariant?
    @State private var playing = false
    @State private var detail: GalleryVariant?
    @State private var target: GalleryVariant?
    private var commentTarget: GalleryVariant { noteTarget ?? target ?? decision.variants[0] }
    @State private var note = ""
    @State private var live = false
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var size

    private var choice: PilotReply? { PilotReply.current(in: history, decision: decision) }
    private var suffix: String {
        switch decision {
        case .experiment(let trial): "-" + trial.id
        case .inspection: "-inspection"
        case .pair: "-pair"
        case .rounds: ""
        case .marks: "-marks"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !decision.expanded {
                Button {
                    optionalOpen.toggle()
                } label: {
                    HStack {
                        heading
                        Image(systemName: optionalOpen ? "chevron.up" : "chevron.down")
                    }.contentShape(Rectangle()).frame(minHeight: 44)
                }.accessibilityIdentifier(decision == .pair ? "earlier-pair" : decision == .marks ? "optional-marks" : "earlier-galleries")
            } else {
                heading
            }
            if !playing && voice.phase != .idle { voiceBar(nil) }
            if decision.expanded || optionalOpen {
                VStack(alignment: .leading, spacing: 6) {
                    Text(decision.question).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text(decision.task).foregroundStyle(.secondary)
                }
                if case .experiment = decision {
                    VStack(spacing: 6) {
                        ForEach(decision.variants) { variant in
                            optionRow(variant)
                            if detail == variant { description(for: variant) }
                        }
                    }
                } else {
                    let layout = size.isAccessibilitySize
                        ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                    layout {
                        ForEach(decision.variants) { variant in trial(variant) }
                    }
                    if let detail { description(for: detail) }
                }
                if case .experiment = decision {
                    Text("Sample data · Changes are simulated").font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text(decision.namedChoices ? "Offline sample · Edits and saves are simulated" : "Same 24 sample photos · Saves are simulated")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Divider()
                feedback
                if let last = history.last {
                    Divider()
                    entry(last)
                    if history.count > 1 {
                        DisclosureGroup("Earlier feedback") {
                            ForEach(history.dropLast().reversed()) { reply in
                                Divider()
                                entry(reply)
                            }
                        }.font(.subheadline)
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, !decision.expanded && !optionalOpen ? 8 : 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .onChange(of: choice?.id, initial: true) {
            if note.isEmpty, let picked = choice?.variant { target = picked }
        }
        .fullScreenCover(isPresented: $playing) {
            if let running {
                VStack(spacing: 0) {
                    voiceBar(running)
                    LabStage(decision: decision, selected: running, voice: voice)
                }
                .onDisappear {
                    voice.interrupt()
                    if voice.phase == .idle { voice.message = nil; voice.receipt = nil }
                }
            }
        }
    }

    private func voiceBar(_ variant: GalleryVariant?) -> some View {
        LabVoiceBar(voice: voice, decision: decision, running: variant, select: open, signedIn: signedIn,
                    history: history, sending: sending, save: save)
    }

    private var heading: some View {
        HStack {
            Text(decision.heading.uppercased()).tracking(0.9).foregroundStyle(Color.coastAccent)
            Spacer()
            if pick != nil || neither || !note.isEmpty {
                Text("Draft").foregroundStyle(.secondary)
            } else if let choice {
                Label(choice.variant.map { "Picked " + decision.badge($0) } ?? noneLabel, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.secondary)
            } else {
                Text(unavailable ? "History unavailable" : decision == .marks ? "Optional" : "Open")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption.bold())
    }

    private var noneLabel: String { decision.variants.count == 2 ? "Neither" : "None" }

    private func open(_ variant: GalleryVariant) {
        typing = false
        if note.isEmpty { target = variant }
        running = variant
        playing = true
    }

    private func description(for variant: GalleryVariant) -> some View {
        Text(decision.detail(variant)).font(.subheadline)
            .padding(.leading, 12).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { Rectangle().fill(Color.coastAccent).frame(width: 2) }
    }

    private func optionRow(_ variant: GalleryVariant) -> some View {
        HStack {
            Button { open(variant) } label: {
                HStack(spacing: 10) {
                    Text(decision.badge(variant)).font(.subheadline.bold()).frame(width: 30, height: 30)
                        .background(Color.coastAmber, in: Circle()).foregroundStyle(.black)
                    Text(decision.title(variant)).font(.headline)
                    Spacer(minLength: 2)
                    Image(systemName: "play.fill").font(.footnote).foregroundStyle(.secondary)
                }.frame(minHeight: 48).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("try-\(variant.id)\(suffix)")
            if !decision.detail(variant).isEmpty {
                Button { detail = detail == variant ? nil : variant } label: {
                    Image(systemName: detail == variant ? "chevron.up" : "chevron.down")
                        .font(.subheadline.bold()).frame(width: 44, height: 44)
                }.accessibilityLabel("Details for " + decision.title(variant))
                    .accessibilityIdentifier("detail-\(variant.id)\(suffix)")
            }
        }.padding(.leading, 10).background(.primary.opacity(0.06), in: .rect(cornerRadius: 14))
    }

    private func trial(_ variant: GalleryVariant) -> some View {
        VStack(spacing: 0) {
            Button { open(variant) } label: {
                TrialPreview(variant: variant, marks: decision == .marks)
            }.buttonStyle(.plain)
                .accessibilityLabel("Try \(decision.badge(variant)), \(decision.title(variant))")
                .accessibilityIdentifier("try-\(variant.id)\(suffix)")
            Button {
                detail = detail == variant ? nil : variant
            } label: {
                HStack(spacing: 4) {
                    Text(decision.title(variant)).font(.subheadline.weight(.semibold)).minimumScaleFactor(0.86)
                    Spacer(minLength: 0)
                    Image(systemName: detail == variant ? "chevron.up" : "chevron.down")
                        .font(.caption2.bold()).foregroundStyle(.secondary)
                }.padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("Details for \(decision.title(variant))")
                .accessibilityValue(detail == variant ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("detail-\(variant.id)\(suffix)")
        }.frame(maxWidth: .infinity)
            .background(.primary.opacity(0.065)).clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var feedback: some View {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSave = pick != nil || neither || !trimmed.isEmpty
        return VStack(spacing: 10) {
            HStack {
                Text("Your pick").font(.headline)
                Spacer()
                Toggle("Decided live", isOn: $live).font(.subheadline).fixedSize().tint(.green)
                    .accessibilityLabel("Decided live at the Mini")
            }
            if case .experiment = decision {
                Menu {
                    ForEach(decision.variants) { variant in
                        Button(decision.badge(variant) + " · " + decision.title(variant)) {
                            pick = variant
                            neither = false
                            if note.isEmpty { target = variant }
                        }
                    }
                    Button(noneLabel) { pick = nil; neither = true }
                    if pick != nil || neither { Button("Clear pick") { pick = nil; neither = false } }
                } label: {
                    HStack {
                        Text(pick.map { decision.badge($0) + " · " + decision.title($0) } ?? (neither ? noneLabel : "Choose a variant"))
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }.frame(minHeight: 36)
                }.buttonStyle(.bordered).accessibilityIdentifier("pick" + suffix)
            } else {
                HStack(spacing: 8) {
                    ForEach(decision.variants) { variant in
                        vote(decision.namedChoices ? variant.rawValue : "Pick " + decision.badge(variant), variant: variant)
                    }
                    vote(noneLabel, variant: nil)
                }
            }
            HStack(spacing: 8) {
                if !neither || !trimmed.isEmpty && noteTarget != nil {
                    Menu {
                        ForEach(decision.variants) { variant in
                            Button(decision.badge(variant) + " · " + decision.title(variant)) {
                                target = variant
                                noteTarget = note.isEmpty ? nil : variant
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(decision.badge(commentTarget)).bold()
                            Image(systemName: "chevron.down").font(.caption2)
                        }.frame(width: 44, height: 44)
                    }.accessibilityLabel("Comment on " + decision.badge(commentTarget))
                }
                TextField("Add a comment", text: $note, axis: .vertical)
                    .lineLimit(1...5).focused($typing).accessibilityIdentifier("note" + suffix)
                    .frame(minHeight: 44)
                    .onChange(of: note) {
                        if note.isEmpty { noteTarget = nil }
                        else if noteTarget == nil && !neither { noteTarget = commentTarget }
                    }
                if typing {
                    Button { typing = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44)
                    }.accessibilityLabel("Hide keyboard")
                }
            }.padding(.horizontal, 8)
                .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 13))
            if trimmed.count > 2000 {
                Text("Use 2,000 characters or fewer.").font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                let action: PilotReply.Action = neither ? .neither : pick == nil ? .comment : .pick
                let reply = PilotReply(action, variant: pick ?? commentTarget, note: note, live: live,
                                       decision: decision, commentOn: noteTarget)
                if save(reply, nil) {
                    pick = nil
                    neither = false
                    note = ""
                    noteTarget = nil
                    live = false
                    typing = false
                }
            } label: {
                Label(signedIn ? "Send to Dot" : "Save on iPhone",
                      systemImage: signedIn ? "paperplane.fill" : "square.and.arrow.down")
                    .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent).tint(.coastAmber).foregroundStyle(.black)
            .disabled(!canSave || unavailable || trimmed.count > 2000 || history.contains { sending.contains($0.id) })
            .accessibilityIdentifier("send" + suffix)
            if !signedIn {
                Text("Sign in to send feedback to Dot. Local saves stay on this iPhone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func vote(_ label: String, variant: GalleryVariant?) -> some View {
        let chosen = variant == nil ? neither : pick == variant
        return Button {
            neither = !chosen && variant == nil
            pick = chosen ? nil : variant
            if let pick, note.isEmpty { target = pick }
        } label: {
            Text(label).font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(chosen ? Color.black : Color.primary)
                .background(chosen ? Color.coastAmber : .primary.opacity(0.09), in: Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
            .accessibilityIdentifier(label + suffix)
    }

    private func entry(_ reply: PilotReply) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(reply.title).font(.subheadline.bold())
                Spacer()
                Group {
                    if sending.contains(reply.id) {
                        ProgressView("Sending…")
                    } else {
                        switch reply.delivery {
                        case .sentExpired: Text("Sent · Audio expired")
                        case .pendingExpired: Text("Pending · Audio expired")
                        case .missing: Text("Not sent · Record again")
                        case .sent: Label(reply.audioSHA256 == nil ? "Sent to Dot" : "Sent with audio", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case .pending: Label("Pending", systemImage: "clock")
                        case .failed: Text("Delivery unconfirmed")
                        case nil: Text("On this iPhone")
                        }
                    }
                }.font(.caption.weight(.medium))
            }
            if !reply.note.isEmpty {
                if let on = reply.commentOn, on != reply.variant {
                    Text("Comment on " + decision.title(on)).font(.caption.bold())
                }
                Text(verbatim: reply.note).privacySensitive()
            }
            Text("\(reply.revisionID) · Build \(reply.build) · \(reply.date.formatted())")
                .font(.caption).foregroundStyle(.secondary)
            if signedIn && !sending.contains(reply.id) {
                if reply.delivery == .pending || reply.delivery == .pendingExpired || reply.delivery == .failed {
                    Button(reply.delivery == .failed ? "Retry send" : "Check delivery") {
                        _ = save(reply, nil)
                    }.frame(minHeight: 36).accessibilityIdentifier("retry" + suffix)
                } else if reply.delivery == nil && reply.revisionID == decision.revision {
                    Button("Use as draft") {
                        pick = reply.action == .pick ? reply.variant : nil
                        neither = reply.action == .neither
                        target = reply.variant
                        noteTarget = reply.commentOn ?? reply.variant
                        note = reply.note
                        live = reply.live
                    }.disabled(pick != nil || neither || !note.isEmpty)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Preview the same frames used by the native gallery, with no Photos access.
private struct TrialPreview: View {
    let variant: GalleryVariant
    let marks: Bool
    var body: some View {
        ZStack {
            if variant == .lightTable {
                VStack(spacing: 2) {
                    GeometryReader { proxy in
                        if let portrait = CoastAtlas.images.first {
                            Image(uiImage: portrait).resizable().scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                                .clipped()
                        }
                    }
                    HStack(spacing: 2) {
                        ForEach(0..<6) { PrintImage(id: $0) }
                    }.frame(height: 27)
                }
            } else if variant == .closeLook {
                PrintImage(id: 0).overlay(alignment: .bottomLeading) {
                    Label("9.8", systemImage: "plus.magnifyingglass").font(.caption.bold())
                        .padding(6).background(.black.opacity(0.7), in: Capsule()).foregroundStyle(.white).padding(7)
                }
            } else if variant == .cut || variant == .originalCut {
                VStack(spacing: 2) {
                    HStack(spacing: 2) {
                        frame(0, selected: true)
                        frame(1, selected: true)
                    }
                    HStack(spacing: 2) {
                        ForEach(12..<16) { PrintImage(id: $0) }
                    }.frame(height: 36)
                }
            } else if marks {
                HStack(spacing: 2) {
                    frame(4, selected: true)
                    frame(1, selected: false)
                }
            } else if variant == .compare {
                VStack(spacing: 3) {
                    HStack(spacing: 2) {
                        ForEach(0..<3) { PrintImage(id: $0) }
                    }
                    HStack(spacing: 2) {
                        ForEach(3..<8) { id in
                            PrintImage(id: id).overlay {
                                if id == 4 { Rectangle().strokeBorder(Color.coastAmber, lineWidth: 2) }
                            }
                        }
                    }.frame(height: 32)
                }
            } else {
                VStack(spacing: 2) {
                    ForEach(0..<2) { row in
                        HStack(spacing: 2) {
                            ForEach(0..<3) { column in
                                frame(row * 3 + column, selected: row == 0)
                            }
                        }
                    }
                }
            }
        }
        .frame(height: 110)
        .overlay(alignment: .topLeading) {
            Text(variant.wireID).font(.caption.bold()).frame(width: 25, height: 25)
                .foregroundStyle(.white).background(.black.opacity(0.8), in: Circle()).padding(7)
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "play.fill").font(.footnote.bold()).foregroundStyle(.black)
                .frame(width: 34, height: 34).background(Color.coastAmber, in: Circle())
                .shadow(radius: 3).padding(7)
        }
        .contentShape(Rectangle())
    }

    private func frame(_ id: Int, selected: Bool) -> some View {
        PrintImage(id: id)
            .overlay {
                if selected && variant == .grid { Rectangle().strokeBorder(Color.coastAmber, lineWidth: 2) }
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 16, height: 16).background(Color.coastAmber, in: Circle()).padding(5)
                }
            }
    }
}
