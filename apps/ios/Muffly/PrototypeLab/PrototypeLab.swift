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

    init(_ action: Action, variant: GalleryVariant?, note: String, live: Bool, decision: CameraDecision = .rounds) {
        id = UUID()
        date = .now
        decisionID = decision.id
        revisionID = Self.revision
        build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        self.action = action
        self.variant = action == .neither ? nil : variant
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.live = live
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
    init(owner: UUID?, root: URL = .applicationSupportDirectory) {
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
        history.append(reply)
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
    @State private var failed = false
    @State private var unavailable = false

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
                    ForEach(CameraDecision.allCases) { decision in
                        DecisionCard(
                            decision: decision, history: replies.filter { $0.decisionID == decision.id },
                            unavailable: unavailable, save: record)
                    }
                    Text(
                        "Feedback stays on this iPhone. Share a receipt with Dot when you’re ready. A new pick replaces only that decision."
                    )
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 5)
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
    let history: [PilotReply]
    let unavailable: Bool
    let save: (PilotReply) -> Bool
    @State private var optionalOpen = false
    @State private var running: GalleryVariant?
    @State private var detail: GalleryVariant?
    @State private var target: GalleryVariant = .compare
    @State private var note = ""
    @State private var live = false
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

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
            if let choice {
                Label(choice.variant.map { "Picked " + $0.letter } ?? "Neither", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(scheme == .dark ? Color.green : Color(red: 0.03, green: 0.43, blue: 0.18))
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
        VStack(spacing: 10) {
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
                Menu {
                    ForEach(GalleryVariant.allCases) { variant in
                        Button(variant.letter + " · " + decision.title(variant)) { target = variant }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(target.letter).bold()
                        Image(systemName: "chevron.down").font(.caption2)
                    }.frame(width: 44, height: 44)
                }.accessibilityLabel("Comment on \(target.letter)")
                TextField("Add a comment", text: $note, axis: .vertical)
                    .lineLimit(1...5).focused($typing).accessibilityIdentifier("note" + suffix)
                Button {
                    record(.comment, variant: target)
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2).frame(width: 44, height: 44)
                }.accessibilityLabel("Comment")
                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 13))
            if typing {
                Button("Hide keyboard") { typing = false }.font(.subheadline)
            }
        }
    }

    private func vote(_ label: String, variant: GalleryVariant?) -> some View {
        let chosen = choice != nil && choice?.variant == variant
        return Button {
            record(variant == nil ? .neither : .pick, variant: variant)
        } label: {
            Text(label).font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(chosen ? Color.black : Color.primary)
                .background(chosen ? Color.coastAmber : .primary.opacity(0.09), in: Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
            .accessibilityIdentifier(label + suffix)
    }

    private func entry(_ reply: PilotReply) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(reply.title).font(.headline)
            if !reply.note.isEmpty { Text(verbatim: reply.note).privacySensitive() }
            Text("\(reply.revisionID) · Build \(reply.build) · \(reply.date.formatted())")
                .font(.caption).foregroundStyle(.secondary)
            ShareLink(item: reply.receipt) { Label("Share receipt", systemImage: "square.and.arrow.up") }
                .font(.subheadline).frame(minHeight: 36)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func record(_ action: PilotReply.Action, variant: GalleryVariant?) {
        // Never silently attach an A comment to a B vote.
        let includeNote = variant == target || variant == nil
        let reply = PilotReply(action, variant: variant, note: includeNote ? note : "", live: live, decision: decision)
        if save(reply) {
            if includeNote { note = "" }
            if note.isEmpty, let variant { target = variant }
            typing = false
            live = false
        }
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
