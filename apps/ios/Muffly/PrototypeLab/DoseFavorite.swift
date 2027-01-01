import SwiftUI

struct DoseFavorite: Identifiable, Equatable, Codable {
    private(set) var id = UUID()
    var name = ""
    var amount = ""
    var unit = ""
    var form = ""
    var route = ""
    var details: String { route.isEmpty ? form : "\(form) · \(route)" }
    var label: String { "\(name) · \(amount) \(unit) · \(details)" }

    var validated: Self? {
        var result = self
        for field in [\Self.name, \.amount, \.unit, \.form, \.route] {
            let value = self[keyPath: field].trimmingCharacters(in: .whitespacesAndNewlines)
            guard (field == \.route || !value.isEmpty), value.count <= 100, !value.contains(where: \.isNewline) else { return nil }
            result[keyPath: field] = value
        }
        let number = result.amount.replacingOccurrences(of: ",", with: ".")
        guard result.unit.first?.isLetter == true, number.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let quantity = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")), quantity > 0
        else { return nil }
        return result
    }
}

typealias JournalCommit = ((inout ObservationSample) -> Void) -> Bool

extension View {
    func journalSaveError(_ failed: Binding<Bool>) -> some View {
        alert("Change not saved", isPresented: failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your account and iPhone storage, then try again.")
        }
    }
}

/// Session identity prevents dismissed sheets from committing into a new session.
struct JournalScope {
    let id = UUID()
    private(set) var owner: UUID?
    var sample = ObservationSample.example()

    mutating func start(for requested: UUID, signedIn: UUID?, journal: ObservationSample = .init()) {
        guard requested == signedIn else { return }
        self = JournalScope()
        owner = requested
        sample = journal
    }

    mutating func commit(_ token: UUID, _ change: (inout ObservationSample) -> Void,
                         persist: (UUID, ObservationSample) throws -> Void) -> Bool {
        guard token == id else { return false }
        var proposed = sample
        change(&proposed)
        if let owner {
            do { try persist(owner, proposed) } catch { return false }
        }
        sample = proposed
        return true
    }

    mutating func reset() { self = JournalScope() }

    mutating func reconcile(signedIn: UUID?) {
        if let owner, signedIn != owner { reset() }
    }
}

struct FavoriteStrip: View {
    let sample: ObservationSample
    let commit: JournalCommit
    @State private var failed = false
    @Binding var edit: DoseEdit?
    let personal: Bool
    @State private var importing = false
    @State private var recent: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Log now").font(.headline)
                Spacer()
                Button("Add favorite", systemImage: "plus") { edit = .init() }.font(.subheadline.bold())
            }
            if sample.favorites.isEmpty {
                Text(personal ? "Use one favorite for each strength. Tap a row to log it now." : "Add a fictional favorite to try one-tap logging. Use a separate favorite for each strength.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(sample.favorites) { favorite in
                HStack(spacing: 0) {
                    Button {
                        var logged: UUID?
                        if commit({ logged = $0.log(favorite) }) { recent = logged }
                        else { failed = true }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(favorite.name) · \(favorite.amount) \(favorite.unit)").font(.headline)
                                Text(favorite.details).font(.subheadline).foregroundStyle(.secondary)
                            }.multilineTextAlignment(.leading).foregroundStyle(.primary)
                            Spacer()
                        }.padding(.leading, 14).padding(.vertical, 10).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Log \(favorite.label) now")
                    Button { edit = .init(value: favorite) } label: {
                        Image(systemName: "pencil").frame(width: 48, height: 48)
                    }.accessibilityLabel("Edit favorite \(favorite.label)")
                }.background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            }
            if personal { Button("Paste favorites", systemImage: "doc.on.clipboard") { importing = true } }
            if let recent, let event = sample.events.first(where: { $0.id == recent }),
               case .favorite(let favorite) = event.kind {
                HStack {
                    Text("Logged \(favorite.name) · \(favorite.amount) \(favorite.unit)")
                        .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Edit") { edit = DoseEdit(value: favorite, event: event) }
                    Button("Undo") { failed = !commit { $0.events.removeAll { $0.id == recent } } }
                }.buttonStyle(.bordered).font(.subheadline)
            }
        }
        .journalSaveError($failed)
        .sheet(isPresented: $importing) { FavoriteImport(sample: sample, commit: commit) }
    }
}

struct DoseEdit: Identifiable {
    let id = UUID()
    var value = DoseFavorite()
    var event: ObservationSample.Event?
}

struct FavoriteEditor: View {
    let sample: ObservationSample
    let commit: JournalCommit
    @State private var failed = false
    let personal: Bool
    let event: ObservationSample.Event?
    @State private var draft: DoseFavorite
    @State private var time: Date
    @Environment(\.dismiss) private var dismiss

    init(sample: ObservationSample, commit: @escaping JournalCommit, edit: DoseEdit, personal: Bool) {
        self.personal = personal
        self.sample = sample
        self.commit = commit
        event = edit.event
        _draft = State(initialValue: edit.value)
        _time = State(initialValue: edit.event?.time ?? .now)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let event {
                    Section {
                        DatePicker("Taken", selection: $time, in: ...Date.now)
                        HStack {
                            Button("1h ago") { time = Date.now.addingTimeInterval(-3600) }
                            Button("2h ago") { time = Date.now.addingTimeInterval(-7200) }
                        }.buttonStyle(.bordered)
                    } footer: {
                        if let recorded = event.recordedAt {
                            Text("Recorded \(recorded.formatted(date: .abbreviated, time: .shortened)). Only this entry changes.")
                        }
                    }
                }
                Section {
                    TextField("Name", text: $draft.name)
                    HStack {
                        TextField("Amount", text: $draft.amount).keyboardType(.decimalPad)
                        Divider()
                        TextField("Unit", text: $draft.unit)
                    }
                    TextField("Formulation", text: $draft.form)
                    TextField("Route (optional)", text: $draft.route)
                } header: {
                    Text(personal ? "Dose details" : "Fictional examples only")
                } footer: {
                    Text(personal ? "Check the amount and unit against your own records before saving." : "Example · Sample B, 3 units, liquid, oral. Changes disappear when you leave the demo.")
                }
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                if let event {
                    Button("Remove this entry", role: .destructive) {
                        apply { $0.events.removeAll { $0.id == event.id } }
                    }
                } else if sample.favorites.contains(where: { $0.id == draft.id }) {
                    Button("Remove favorite", role: .destructive) {
                        apply { $0.favorites.removeAll { $0.id == draft.id } }
                    }
                }
            }
            .navigationTitle(event == nil ? "Favorite" : "Edit dose").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let favorite = draft.validated else { return }
                        apply { value in
                            if let event {
                                value.correct(event.id, to: favorite, time: time)
                            } else if let i = value.favorites.firstIndex(where: { $0.id == favorite.id }) {
                                value.favorites[i] = favorite
                            } else {
                                value.favorites.append(favorite)
                            }
                        }
                    }.disabled(draft.validated == nil)
                }
            }
        }.journalSaveError($failed)
    }

    private func apply(_ change: (inout ObservationSample) -> Void) {
        if commit(change) { dismiss() } else { failed = true }
    }
}
