import SwiftUI

private typealias Sample = ObservationSample

struct ObservationTrial: View {
    let owner: UUID?
    let email: String?
    let current: () -> UUID?
    @State private var scope = JournalScope()
    @State private var prompt: Prompt?
    @State private var critique = false
    @State private var exporting = false
    @State private var warning: String?
    @State private var opened = false

    private enum Prompt: String, Identifiable {
        case signedOut = "Sign in first"
        case create = "Start my private journal?"
        case remove = "Delete my local journal?"
        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let warning {
                Text(warning).font(.subheadline.bold()).foregroundStyle(.red)
                    .frame(maxWidth: .infinity).padding()
            }
            if scope.owner == nil || scope.owner == owner {
                JournalBoard(sample: scope.sample, commit: commit, personal: scope.owner != nil) { open(ask: true) }
                    .id(scope.id)
            }
        }
        .onAppear {
            guard !opened else { return }
            opened = true
            open(ask: false)
        }
        .onChange(of: owner) { _, _ in scope.reset(); prompt = nil; exporting = false; critique = false }
        .toolbar {
            Menu {
                if scope.owner != nil {
                    Button("Export journal", systemImage: "square.and.arrow.up") { exporting = true }
                    Button("Switch to fictional demo") { scope.reset(); warning = nil }
                } else {
                    Button("My journal", systemImage: "lock") { open(ask: true) }
                    Button("Demo feedback", systemImage: "bubble.left") { critique = true }
                }
                if scope.owner != nil || (warning != nil && owner != nil) {
                    Button("Delete local journal", role: .destructive) { prompt = .remove }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }.accessibilityLabel("Journal options")
        }
        .alert(item: $prompt) { item in
            let title = Text(item.rawValue)
            let account = email ?? "your signed-in account"
            switch item {
            case .signedOut:
                return Alert(title: title, message: Text("Use your own Muffly account to open a private journal."),
                             dismissButton: .cancel(Text("Cancel")))
            case .create:
                return Alert(title: title, message: Text("For \(account) only. Saved on this iPhone without sync or backup. Signing out hides it until you sign back in. Removing the app erases it. Demo entries stay out."),
                             primaryButton: .default(Text("Create journal")) { create() }, secondaryButton: .cancel())
            case .remove:
                return Alert(title: title, message: Text("Permanently erase all favorites and entries for \(account) on this iPhone. Exported copies are separate."),
                             primaryButton: .destructive(Text("Delete permanently")) { remove() }, secondaryButton: .cancel())
            }
        }
        .sheet(isPresented: $critique) {
            if scope.owner == nil { JournalDraft(purpose: .critique) { _ in false } }
        }
        .sheet(isPresented: $exporting) {
            if let owner, scope.owner == owner, current() == owner {
                VisitSummary(sample: scope.sample, personal: true).journalPrivacy()
            }
        }
        .journalPrivacy()
    }

    // Persist before publishing a change. A late sheet callback cannot write after reset or sign-out.
    private var commit: JournalCommit {
        let token = scope.id
        return { change in
            scope.commit(token, change) { owner, value in
                try DeviceJournal(owner: owner).write(value, signedIn: current())
            }
        }
    }

    private func open(ask: Bool) {
        guard let owner, current() == owner else { if ask { prompt = .signedOut }; return }
        do {
            if let saved = try DeviceJournal(owner: owner).read(signedIn: current()) {
                scope.start(for: owner, signedIn: current(), journal: saved)
                warning = nil
            } else if ask { prompt = .create }
        } catch { warning = "Can’t read your journal. Unlock this iPhone and retry. No data was replaced." }
    }

    private func create() {
        guard let owner else { return }
        do {
            try DeviceJournal(owner: owner).write(.init(), signedIn: current(), create: true)
            scope.start(for: owner, signedIn: current())
            warning = nil
        } catch { warning = "Couldn’t create a private journal. No changes saved." }
    }

    private func remove() {
        guard let owner else { return }
        do {
            try DeviceJournal(owner: owner).delete(signedIn: current())
            scope.reset()
            warning = nil
        } catch { warning = "Couldn’t finish deletion. Unlock this iPhone and retry." }
    }
}

private struct JournalBoard: View {
    let sample: Sample
    let commit: JournalCommit
    let personal: Bool
    let open: () -> Void
    @State private var edit: DoseEdit?
    @State private var note = false
    @State private var editor: Entry?
    @State private var showReport = false

    private struct Entry: Identifiable {
        let id = UUID()
        let dose: Bool
        var prompt: Sample.Prompt?
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Label(personal ? "My journal · This iPhone only" : "Fictional demo · Resets on exit",
                          systemImage: personal ? "lock" : "flask")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    if !personal { Button("My journal", action: open).font(.subheadline.bold()) }
                }
                HStack(spacing: 12) {
                    action("Check in", icon: "waveform.path.ecg", color: Color(red: 0.42, green: 0.9, blue: 0.79), dose: false)
                    if !personal { action("Log dose", icon: "pills", color: .indigo, dose: true) }
                    Button { note = true } label: {
                        Label("Voice note", systemImage: "mic.fill")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 54)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 18))
                    }
                }
                FavoriteStrip(sample: sample, commit: commit, edit: $edit, personal: personal)
                TimelineView(.everyMinute) { _ in
                    timeline(now: .now)
                }
                Text("Time since each last logged dose is context only. It doesn’t tell you what caused a feeling or how long a medicine lasts.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18).padding(.bottom, 32)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Dose journal").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showReport) { if !personal { VisitSummary(sample: sample) } }
        .sheet(item: $edit) { selection in FavoriteEditor(sample: sample, commit: commit, edit: selection, personal: personal).journalPrivacy() }
        .sheet(isPresented: $note) { JournalDraft(purpose: .note, personal: personal) { event in commit { $0.events.append(event) } } }
        .sheet(item: $editor) { entry in
            SampleEditor(personal: personal, dose: entry.dose, prompt: entry.prompt) { event in
                commit { $0.events.append(event) }
            }.journalPrivacy()
        }
    }

    private func action(_ label: String, icon: String, color: Color, dose: Bool) -> some View {
        Button { editor = Entry(dose: dose) } label: {
            Label(label, systemImage: icon).font(.headline)
                .frame(maxWidth: .infinity, minHeight: 54)
                .foregroundStyle(dose ? Color.white : Color.black)
                .background(color, in: .rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func timeline(now: Date) -> some View {
        let calendar = Calendar.current
        let days = Dictionary(grouping: sample.events) { calendar.startOfDay(for: $0.time) }
        let open = sample.outstanding
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Timeline").font(.title2.bold())
                Spacer()
                if !personal { Button("Visit summary") { showReport = true }.font(.subheadline.bold()) }
            }
            if days.isEmpty {
                Text(personal ? "Entries appear here as you log them." : "Your demo is empty.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            let active = open.filter { now.timeIntervalSince($0.prompt.time) < 3600 }
            if let first = active.first {
                promptRow(first.source, first.prompt, now: now)
            }
            if active.count > 1 {
                DisclosureGroup("More follow-ups (\(active.count - 1))") {
                    ForEach(active.dropFirst(), id: \.prompt.id) { pair in
                        promptRow(pair.source, pair.prompt, now: now)
                    }
                }.font(.subheadline)
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Text(day.formatted(.dateTime.weekday(.wide).month().day())).font(.subheadline.bold())
                    .foregroundStyle(.secondary).padding(.top, 5)
                let entries = days[day, default: []].sorted { $0.time > $1.time }
                VStack(spacing: 0) {
                    ForEach(entries) { event in
                        if entries.first?.id != event.id { Divider().padding(.leading, 90) }
                        eventRow(event)
                    }
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
            }
            ForEach(open.filter { now.timeIntervalSince($0.prompt.time) >= 3600 }, id: \.prompt.id) { pair in
                promptRow(pair.source, pair.prompt, now: now)
            }
        }
    }

    private func promptRow(_ source: Sample.Event, _ prompt: Sample.Prompt, now: Date) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(Sample.promptStatus(prompt, now: now)) · \(source.title) · \(prompt.title)").bold()
                Text(prompt.time.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }
            Spacer()
            if now >= prompt.time {
                Button("Log now") { editor = Entry(dose: false, prompt: prompt) }.buttonStyle(.bordered)
            }
        }.font(.subheadline).padding(12).background(.quaternary, in: .rect(cornerRadius: 16))
    }

    private func eventRow(_ event: Sample.Event) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(event.time.formatted(date: .omitted, time: .shortened))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 65, alignment: .trailing).padding(.top, 3)
            VStack(alignment: .leading, spacing: 5) {
                switch event.kind {
                case .entryNote:
                    Label("Journal note", systemImage: "text.bubble").font(.headline)
                case .favorite(let favorite):
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(favorite.name) · \(favorite.amount) \(favorite.unit)").font(.headline)
                                Text(favorite.details).font(.subheadline).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "pills.fill") }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Edit") { edit = DoseEdit(value: favorite, event: event) }
                            .frame(minWidth: 44, minHeight: 44)
                    }
                case .dose:
                    Label(event.title, systemImage: "pills.fill").font(.headline).foregroundStyle(Color(uiColor: .systemPurple))
                case .feeling(_, let value, _):
                    HStack {
                        Text(event.title).font(.headline)
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach(0..<4) { index in
                                Capsule().fill(index < value ? Color(uiColor: .systemTeal) : Color.secondary.opacity(0.25))
                                    .frame(width: 7, height: 12)
                            }
                        }.accessibilityHidden(true)
                    }
                }
                if let recorded = event.recordedAt, !Calendar.current.isDate(recorded, equalTo: event.time, toGranularity: .minute) {
                    Text("Recorded \(recorded.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !event.note.isEmpty { Text(event.note).font(.subheadline) }
                if !event.context.isEmpty {
                    Text(event.context.joined(separator: " · ")).font(.caption.bold()).foregroundStyle(.secondary)
                }
                let relative = sample.context(at: event)
                if !relative.isEmpty {
                    Text("Latest per dose at this time\n\(relative)").font(.caption)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let status = Sample.response(event) { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 14).padding(.leading, 8).padding(.trailing, 14)
    }
}

private struct SampleEditor: View {
    let personal: Bool
    let dose: Bool
    let prompt: Sample.Prompt?
    let add: (Sample.Event) -> Bool
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    @State private var time = Date.now
    @State private var medicine = Sample.Medicine.a
    @State private var units = 1
    @State private var routineChange = false
    @State private var symptom = Sample.Symptom.drowsy
    @State private var rating: Int?
    @State private var context = Set<String>()
    @State private var note = ""
    @State private var hours = Set<Int>()
    @State private var morning = false
    @State private var clock = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: .now)!

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("When", selection: $time, in: (prompt?.time ?? .distantPast)...Date.now)
                    if prompt == nil {
                        HStack {
                            ForEach([0, 1, 2], id: \.self) { hoursAgo in
                                Button(hoursAgo == 0 ? "Now" : "\(hoursAgo)h ago") {
                                    time = Date.now.addingTimeInterval(-Double(hoursAgo) * 3600)
                                }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                            }
                        }
                    }
                    if dose {
                        Picker("Sample", selection: $medicine) {
                            ForEach(Sample.Medicine.allCases, id: \.self) { Text($0.rawValue) }
                        }.pickerStyle(.segmented)
                        Stepper("Quantity · \(units) \(units == 1 ? "unit" : "units")", value: $units, in: 1...9)
                    } else {
                        Picker("Feeling", selection: $symptom) {
                            ForEach(Sample.Symptom.allCases, id: \.self) { Text($0.rawValue) }
                        }
                        VStack(spacing: 8) {
                            HStack {
                                ForEach(0...4, id: \.self) { score in
                                    Button("\(score)") { rating = score }.font(.headline)
                                        .frame(maxWidth: .infinity, minHeight: 46)
                                        .foregroundStyle(rating == score ? Color.black : Color.primary)
                                        .background(rating == score ? Color.mint : Color.secondary.opacity(0.12),
                                                    in: .rect(cornerRadius: 12))
                                        .buttonStyle(.plain)
                                }
                            }
                            HStack { Text("None"); Spacer(); Text("Very strong") }
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(personal ? "Private · This iPhone only" : "Fictional examples only")
                } footer: {
                    if let prompt { Text("Planned for \(prompt.time.formatted(date: .abbreviated, time: .shortened)). Log the actual observation time.") }
                }

                Section("Optional context") {
                    HStack {
                        ForEach(["Short sleep", "Coffee", "With food"], id: \.self) { tag in
                            toggle(tag, selected: context.contains(tag)) {
                                if !context.insert(tag).inserted { context.remove(tag) }
                            }
                        }
                    }
                    if dose { Toggle("Start of a new routine", isOn: $routineChange) }
                    TextField(personal ? "Add a note" : "Add a fictional note", text: $note, axis: .vertical)
                        .lineLimit(1...4).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                if dose {
                    Section {
                        HStack {
                            ForEach([1, 2, 3], id: \.self) { hour in
                                toggle("+\(hour)h", selected: hours.contains(hour)) {
                                    if !hours.insert(hour).inserted { hours.remove(hour) }
                                }
                            }
                        }
                        Toggle("Next morning", isOn: $morning)
                        if morning { DatePicker("At", selection: $clock, displayedComponents: .hourAndMinute) }
                    } header: {
                        Text("Optional follow-ups")
                    } footer: {
                        Text("In this demo only. No notifications. Check in anytime, even without a dose.")
                    }
                }
            }
            .navigationTitle(dose ? "Log dose" : "Check in").navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .journalSaveError($failed)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { save() }.disabled(!dose && rating == nil)
                }
            }
        }
    }

    private func toggle(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? Color.black : Color.primary)
                .background(selected ? Color.mint : Color.secondary.opacity(0.12), in: .rect(cornerRadius: 12))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func save() {
        let kind: Sample.Kind
        if dose {
            kind = .dose(medicine, units, Sample.prompts(at: time, hours: hours, morning: morning ? clock : nil))
        } else if let rating {
            kind = .feeling(symptom, rating, prompt)
        } else { return }
        let event = Sample.Event(time: time, kind: kind, recordedAt: .now,
                                 context: context.sorted() + (routineChange ? ["New routine"] : []),
                                 note: note.trimmingCharacters(in: .whitespacesAndNewlines))
        if add(event) { dismiss() } else { failed = true }
    }
}

private struct VisitSummary: View {
    let sample: Sample
    var personal = false
    @State private var presets = false
    @Environment(\.dismiss) private var dismiss
    @State private var notes = false
    @State private var now = Date.now

    var body: some View {
        let report = sample.report(includeNotes: notes, now: now, demo: !personal)
            + (personal && presets ? "\n\nFavorites (not recorded events)\n" + sample.favorites.map(\.label).joined(separator: "\n") : "")
        NavigationStack {
            List {
                Section {
                    Toggle("Include free notes", isOn: $notes)
                    if personal { Toggle("Include favorites", isOn: $presets) }
                    ShareLink(item: report) { Label(personal ? "Share previewed text" : "Share fictional summary", systemImage: "square.and.arrow.up") }
                } footer: {
                    Text(personal ? "Review the preview first. It includes logged doses and check-ins. Anyone you share with can keep a copy outside Muffly." : "Only you choose who sees this copy. No automatic sharing with family or Dot.")
                }
                if !personal {
                    DisclosureGroup("Variation in this sample") {
                        ForEach(Sample.Symptom.allCases, id: \.self) { symptom in
                            let values = sample.events.compactMap { event -> Int? in
                                if case .feeling(let key, let value, _) = event.kind, key == symptom { return value }
                                return nil
                            }
                            if let low = values.min(), let high = values.max() {
                                Text("\(symptom.rawValue) · \(values.count) ratings · range \(low)–\(high) of 4")
                            }
                        }
                        Text("Nearby observations can be related. Timing, sleep, missed entries and overlapping doses can all shape the pattern. Changes may appear later. A range doesn’t show statistical significance or cause.")
                            .font(.subheadline)
                    }
                }
                Section("Export preview") { Text(report).font(.subheadline) }
            }
            .navigationTitle("Visit summary").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
