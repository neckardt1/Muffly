import SwiftUI

private typealias Sample = ObservationSample

struct ObservationTrial: View {
    @State private var sample = Sample.example()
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
                Label("Fictional demo · Clears when you go back", systemImage: "flask")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    action("Check in", icon: "waveform.path.ecg", color: Color(red: 0.42, green: 0.9, blue: 0.79), dose: false)
                    action("Log dose", icon: "pills", color: .indigo, dose: true)
                }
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
        .sheet(isPresented: $showReport) { VisitSummary(sample: sample) }
        .sheet(item: $editor) { entry in
            SampleEditor(dose: entry.dose, prompt: entry.prompt) { event in
                sample.events.append(event)
            }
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
                Button("Visit summary") { showReport = true }.font(.subheadline.bold())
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
                if !event.note.isEmpty { Text(event.note).font(.subheadline) }
                if !event.context.isEmpty {
                    Text(event.context.joined(separator: " · ")).font(.caption.bold()).foregroundStyle(.secondary)
                }
                let relative = sample.context(at: event)
                if !relative.isEmpty { Text(relative).font(.caption).foregroundStyle(.secondary) }
                if let status = Sample.response(event) { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 14).padding(.leading, 8).padding(.trailing, 14)
    }
}

private struct SampleEditor: View {
    let dose: Bool
    let prompt: Sample.Prompt?
    let add: (Sample.Event) -> Void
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
                    Text("Fictional examples only")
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
                    TextField("Add a fictional note", text: $note, axis: .vertical)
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
        add(.init(time: time, kind: kind, context: context.sorted() + (routineChange ? ["New routine"] : []),
                  note: note.trimmingCharacters(in: .whitespacesAndNewlines)))
        dismiss()
    }
}

private struct VisitSummary: View {
    let sample: Sample
    @Environment(\.dismiss) private var dismiss
    @State private var notes = false
    @State private var now = Date.now

    var body: some View {
        let report = sample.report(includeNotes: notes, now: now)
        NavigationStack {
            List {
                Section {
                    Toggle("Include free notes", isOn: $notes)
                    ShareLink(item: report) { Label("Share fictional summary", systemImage: "square.and.arrow.up") }
                } footer: {
                    Text("Only you choose who sees this copy. No automatic sharing with family or Dot.")
                }
                Section {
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
