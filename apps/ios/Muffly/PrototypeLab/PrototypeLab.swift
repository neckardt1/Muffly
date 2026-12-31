import SwiftUI

enum GalleryVariant: String, CaseIterable, Identifiable, Codable {
    case compare = "Compare changes"
    case grid = "Switch rounds"
    var id: String { rawValue }
}

struct PilotReply: Codable, Identifiable, Equatable {
    enum Action: String, Codable {
        case comment = "Comment"
        case pick = "Pick"
        case neither = "Neither"
    }
    static let decision = CameraDecision.rounds.id
    // SHA-256 prefix of GalleryTrial.swift, CoastRoll.swift, CoastLoupe.swift and PilotCoast.png, in order.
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

    init(_ action: Action, variant: GalleryVariant?, note: String, live: Bool, decision: CameraDecision = .rounds,
         commentOn: GalleryVariant? = nil) {
        id = UUID()
        date = .now
        decisionID = decision.id
        revisionID = Self.revision
        build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        self.action = action
        self.variant = action == .neither ? nil : variant
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.live = live
        self.commentOn = self.note.isEmpty ? nil : commentOn ?? self.variant
    }

    var title: String {
        let name = variant.map { " · " + (CameraDecision(rawValue: decisionID)?.title($0) ?? $0.rawValue) } ?? ""
        return action.rawValue + name + (live ? " · Live" : "")
    }

    var receipt: String {
        "\(decisionID) / \(revisionID) / build \(build)\n\(title)\n\(note)\n\(date.ISO8601Format()) · \(id.uuidString)"
    }

    static func current(in replies: [Self], decision: CameraDecision = .rounds) -> Self? {
        replies.last { $0.decisionID == decision.id && $0.revisionID == revision && $0.action != .comment }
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
            if saved.delivery == .sent { return history }
            history[index] = reply
        } else {
            history.append(reply)
        }
        try JSONEncoder().encode(history).write(to: file, options: [.atomic, .completeFileProtection])
        return history
    }
}

enum CameraDecision: String, CaseIterable, Identifiable {
    case rounds = "camera.review.second-round"
    case marks = "camera.review.selection-marks"

    var id: String { rawValue }
    var heading: String { self == .rounds ? "01   Reviewing picks" : "02   Selection marks" }
    var question: String {
        self == .rounds ? "Which view makes changes easier to spot?" : "Which style makes your picks easier to spot?"
    }
    var task: String {
        self == .rounds ? "Tap “Pick top 3” in both galleries." : "Deselect a few photos, then scan the grid."
    }
    func title(_ variant: GalleryVariant) -> String {
        if self == .rounds { return variant.rawValue }
        return variant == .compare ? "Checks only" : "Checks + border"
    }
    func detail(_ variant: GalleryVariant) -> String {
        switch (self, variant) {
        case (.rounds, .compare):
            "See which photos joined or left the selection. Tap a changed photo, then keep the first round or use the new one."
        case (.rounds, .grid):
            "Stay in the grid. Switch between Round 1 and Round 2 to check or edit either set of picks."
        case (.marks, .compare):
            "A check in the corner marks each pick. The rest of the photo stays clear."
        case (.marks, .grid):
            "A gold edge surrounds every checked photo, so you can follow the selection across the grid."
        }
    }
}

extension GalleryVariant {
    var letter: String { self == .compare ? "A" : "B" }
    var key: String { self == .compare ? "compare" : "grid" }
}

struct PrototypeLab: View {
    let journal: PilotJournal
    let api: AccountAPI?
    @Environment(\.dismiss) private var dismiss
    @State private var replies = [PilotReply]()
    @State private var sending = Set<UUID>()
    @State private var failed = false
    @State private var unavailable = false
    @State private var cutting = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Camera import").font(.largeTitle.bold())
                        Text(
                            "Simplify photo import. Make it clear what’s running, when to unplug and what needs attention. Combine the best ideas in a working trial."
                        )
                        .foregroundStyle(.primary.opacity(0.76)).fixedSize(horizontal: false, vertical: true)
                        OriginalPrompts(api: api)
                    }.padding(.horizontal, 4)
                    CutEntry { cutting = true }
                    ForEach(CameraDecision.allCases) { decision in
                        DecisionCard(
                            decision: decision, history: replies.filter { $0.decisionID == decision.id },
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
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear {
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
            .fullScreenCover(isPresented: $cutting) { CutView() }
    }

    private func send(_ submission: PilotReply) -> Bool {
        guard let api else { return record(submission) }
        guard api.active, journal.owner == api.owner, !sending.contains(submission.id) else { return false }
        // Persist the exact request before the network call. A retry uses this snapshot, never the current draft.
        let pending = submission.updating(.pending)
        guard record(pending) else { return false }
        sending.insert(pending.id)
        Task { @MainActor in
            defer { sending.remove(pending.id) }
            var result = PilotReply.Delivery.failed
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

// A separate end-to-end concept to compare against. It takes no vote and writes no history.
private struct CutEntry: View {
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Color.clear.frame(width: 64, height: 64)
                    .overlay { PrintImage(id: 0) }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("The Cut").font(.headline)
                    Text("Separate concept: review, re-cut and save")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("cut-open")
    }
}

private struct DecisionCard: View {
    let decision: CameraDecision
    let history: [PilotReply]
    let unavailable: Bool
    let signedIn: Bool
    let sending: Set<UUID>
    let save: (PilotReply) -> Bool
    @State private var pick: GalleryVariant?
    @State private var neither = false
    @State private var noteTarget: GalleryVariant?
    @State private var optionalOpen = false
    @State private var running: GalleryVariant?
    @State private var detail: GalleryVariant?
    @State private var target: GalleryVariant = .compare
    @State private var note = ""
    @State private var live = false
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var size

    private var choice: PilotReply? { PilotReply.current(in: history, decision: decision) }
    private var suffix: String { decision == .rounds ? "" : "-marks" }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if decision == .marks {
                Button {
                    optionalOpen.toggle()
                } label: {
                    HStack {
                        heading
                        Image(systemName: optionalOpen ? "chevron.up" : "chevron.down")
                    }.contentShape(Rectangle()).frame(minHeight: 44)
                }.accessibilityIdentifier("optional-marks")
            } else {
                heading
            }
            if decision == .rounds || optionalOpen {
                VStack(alignment: .leading, spacing: 6) {
                    Text(decision.question).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text(decision.task).foregroundStyle(.secondary)
                }
                let layout =
                    size.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                layout {
                    ForEach(GalleryVariant.allCases) { variant in trial(variant) }
                }
                if let detail {
                    Text(decision.detail(detail)).font(.subheadline)
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) { Rectangle().fill(Color.coastAccent).frame(width: 2) }
                }
                Text("Same 24 sample photos · Saves are simulated")
                    .font(.footnote).foregroundStyle(.secondary)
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
        .padding(.horizontal, 16).padding(.vertical, decision == .marks && !optionalOpen ? 8 : 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .onChange(of: choice?.id, initial: true) {
            if note.isEmpty, let picked = choice?.variant { target = picked }
        }
        .fullScreenCover(item: $running) { variant in GalleryTrial(variant: variant) }
    }

    private var heading: some View {
        HStack {
            Text(decision.heading.uppercased()).tracking(0.9).foregroundStyle(Color.coastAccent)
            Spacer()
            if pick != nil || neither || !note.isEmpty {
                Text("Draft").foregroundStyle(.secondary)
            } else if let choice {
                Label(choice.variant.map { "Picked " + $0.letter } ?? "Neither", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.secondary)
            } else {
                Text(unavailable ? "History unavailable" : decision == .marks ? "Optional" : "Open")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption.bold())
    }

    private func trial(_ variant: GalleryVariant) -> some View {
        VStack(spacing: 0) {
            Button {
                typing = false
                if note.isEmpty { target = variant }
                running = variant
            } label: {
                TrialPreview(variant: variant, marks: decision == .marks)
            }.buttonStyle(.plain)
                .accessibilityLabel("Try \(variant.letter), \(decision.title(variant))")
                .accessibilityIdentifier("try-\(variant.key)\(suffix)")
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
                .accessibilityIdentifier("detail-\(variant.key)\(suffix)")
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
            HStack(spacing: 8) {
                ForEach(GalleryVariant.allCases) { variant in
                    vote("Pick " + variant.letter, variant: variant)
                }
                vote("Neither", variant: nil)
            }
            HStack(spacing: 8) {
                if !neither || !trimmed.isEmpty && noteTarget != nil {
                    Menu {
                        ForEach(GalleryVariant.allCases) { variant in
                            Button(variant.letter + " · " + decision.title(variant)) {
                                target = variant
                                noteTarget = variant
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text((noteTarget ?? target).letter).bold()
                            Image(systemName: "chevron.down").font(.caption2)
                        }.frame(width: 44, height: 44)
                    }.accessibilityLabel("Comment on " + (noteTarget ?? target).letter)
                }
                TextField("Add a comment", text: $note, axis: .vertical)
                    .lineLimit(1...5).focused($typing).accessibilityIdentifier("note" + suffix)
                    .frame(minHeight: 44)
                    .onChange(of: note) {
                        if note.isEmpty { noteTarget = nil }
                        else if noteTarget == nil && !neither { noteTarget = target }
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
                let reply = PilotReply(action, variant: pick ?? noteTarget ?? target, note: note, live: live,
                                       decision: decision, commentOn: noteTarget)
                if save(reply) {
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
                        case .sent: Label("Sent to Dot", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case .pending: Label("Pending", systemImage: "clock")
                        case .failed: Text("Delivery unconfirmed")
                        case nil: Text("On this iPhone")
                        }
                    }
                }.font(.caption.weight(.medium))
            }
            if !reply.note.isEmpty {
                if let on = reply.commentOn, on != reply.variant {
                    Text("Comment on " + on.letter).font(.caption.bold())
                }
                Text(verbatim: reply.note).privacySensitive()
            }
            Text("\(reply.revisionID) · Build \(reply.build) · \(reply.date.formatted())")
                .font(.caption).foregroundStyle(.secondary)
            if signedIn && !sending.contains(reply.id) {
                if reply.delivery == .pending || reply.delivery == .failed {
                    Button(reply.delivery == .pending ? "Check delivery" : "Retry send") {
                        _ = save(reply)
                    }.frame(minHeight: 36).accessibilityIdentifier("retry" + suffix)
                } else if reply.delivery == nil && reply.revisionID == PilotReply.revision {
                    Button("Use as draft") {
                        pick = reply.action == .pick ? reply.variant : nil
                        neither = reply.action == .neither
                        target = reply.variant ?? .compare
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
            if marks {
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
            Text(variant.letter).font(.caption.bold()).frame(width: 25, height: 25)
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
