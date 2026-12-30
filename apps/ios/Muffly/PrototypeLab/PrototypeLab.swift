import SwiftUI

enum GalleryVariant: String, CaseIterable, Identifiable, Codable {
    case compare = "Compare changes"
    case grid = "Switch rounds"
    var id: String { rawValue }
    var symbol: String { self == .compare ? "rectangle.split.2x1" : "square.grid.3x3" }
}

struct PilotReply: Codable, Identifiable, Equatable {
    enum Action: String, Codable {
        case comment = "Comment"
        case pick = "Pick"
        case neither = "Neither"
    }
    static let decision = "camera.review.second-round"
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

    init(_ action: Action, variant: GalleryVariant?, note: String, live: Bool) {
        id = UUID()
        date = .now
        decisionID = Self.decision
        revisionID = Self.revision
        build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        self.action = action
        self.variant = action == .neither ? nil : variant
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.live = live
    }

    var title: String {
        let name = variant.map { " · " + $0.rawValue } ?? ""
        return action.rawValue + name + (live ? " · Live" : "")
    }

    var receipt: String {
        "\(decisionID) / \(revisionID) / build \(build)\n\(title)\n\(note)\n\(date.ISO8601Format()) · \(id.uuidString)"
    }

    static func current(in replies: [Self]) -> Self? {
        replies.last { $0.decisionID == decision && $0.revisionID == revision && $0.action != .comment }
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

struct PrototypeLab: View {
    let journal: PilotJournal
    @Environment(\.dismiss) private var dismiss
    @State private var running: GalleryVariant?
    @State private var target: GalleryVariant = .compare
    @State private var replies = [PilotReply]()
    @State private var note = ""
    @State private var live = false
    @State private var failed = false
    @State private var unavailable = false
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        if let choice = PilotReply.current(in: replies) {
                            Label(choice.title, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Text(unavailable ? "HISTORY UNAVAILABLE" : "1 OPEN DECISION").font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                        Text("How should a second set of picks look?").font(.title2.bold())
                        Text("Tap “Pick top 3” in both galleries. Which makes it easier to spot what changed?")
                    }.padding(.vertical, 6)
                    ForEach(GalleryVariant.allCases) { variant in
                        Button {
                            target = variant
                            running = variant
                        } label: {
                            HStack {
                                Label(variant.rawValue, systemImage: variant.symbol)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.footnote)
                            }.contentShape(Rectangle())
                        }.accessibilityIdentifier("try-\(variant == .compare ? "compare" : "grid")")
                    }
                } footer: {
                    Text("Same 24 samples each time. All changes and saves are simulated. Your photos stay untouched.")
                }
                Section {
                    Picker("Design", selection: $target) {
                        ForEach(GalleryVariant.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    TextField("What worked or got in the way?", text: $note, axis: .vertical)
                        .lineLimit(2...5).focused($typing).accessibilityIdentifier("note")
                    Toggle("Decided live at the Mini", isOn: $live)
                    HStack {
                        Button("Comment") { record(.comment) }
                            .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Spacer()
                        Button("Neither") { record(.neither) }
                        Spacer()
                        Button("Pick") { record(.pick) }.buttonStyle(.borderedProminent)
                    }.buttonStyle(.borderless)
                } header: {
                    Text("Your feedback")
                } footer: {
                    Text(
                        "Saved only on this iPhone. Share a receipt with Dot when ready. A new choice replaces the previous one."
                    )
                }
                if let last = replies.last {
                    Section("Latest feedback") {
                        entry(last)
                        if replies.count > 1 {
                            DisclosureGroup("Earlier feedback") {
                                ForEach(replies.dropLast().reversed()) { entry($0) }
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Prototype Lab").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Hide keyboard") { typing = false }
                }
            }
            .fullScreenCover(item: $running) { variant in GalleryTrial(variant: variant) }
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
        }
    }

    private func entry(_ reply: PilotReply) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(reply.title).font(.headline)
            if !reply.note.isEmpty { Text(reply.note) }
            Text("\(reply.revisionID) · Build \(reply.build) · \(reply.date.formatted())")
                .font(.caption).foregroundStyle(.secondary)
            ShareLink(item: reply.receipt) { Label("Share receipt", systemImage: "square.and.arrow.up") }
                .buttonStyle(.borderless)
        }
    }

    private func record(_ action: PilotReply.Action) {
        do {
            replies = try journal.record(PilotReply(action, variant: target, note: note, live: live))
            note = ""
            unavailable = false
            typing = false
            live = false
        } catch { failed = true }
    }
}
