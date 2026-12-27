import SwiftUI
import UniformTypeIdentifiers

extension PhotoSavePolicy {
    var score: String { "\(threshold / 10).\(threshold % 10)" }
    var summary: String { enabled ? "Auto-save from \(score)/10" : "Auto-save off · Review first" }
}

struct BatchNoteField: View {
    @Binding var text: String
    var rerun = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Anything to focus on?", text: Binding(get: { text }, set: { value in
                text = String(value.replacingOccurrences(of: "\0", with: "").unicodeScalars.prefix(BatchNote.limit))
            }), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
            Text(rerun ? "Optional · for this rerun only" : "Optional · for the next new photo batch only")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SavePolicyControls: View {
    @Binding var policy: PhotoSavePolicy
    var rerun = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(rerun ? "Auto-save this rerun" : "Auto-save new photo batches", isOn: $policy.enabled)
            if policy.enabled {
                Stepper("Minimum \(policy.score)/10", value: $policy.threshold, in: 10...100)
            }
            Text(policy.enabled ? "Only Dot’s top keeper per burst at or above the minimum. Other picks go to review."
                                : "Review all picks before saving to Photos.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ReprocessPhotos: View {
    let model: ImportModel
    let owner: UUID
    @Binding var presented: Bool
    @State private var archive: ImportArchive?
    @State private var error: String?
    @State private var phone = false
    @State private var policy = PhotoSavePolicy.reviewFirst
    @State private var note = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    BatchNoteField(text: $note, rerun: true)
                    SavePolicyControls(policy: $policy, rerun: true)
                } footer: {
                    Text("Starts a separate batch. Keep your old copies until you’ve checked the originals and new saves.")
                }
                if let archive {
                    Section("Previously processed RAWs") {
                        ForEach([false, true], id: \.self) { files in
                            let shots = archive.raws.filter { $0.usesFiles == files }
                            if !shots.isEmpty {
                                NavigationLink(files ? "Choose Files RAWs (\(shots.count))" : "Choose USB RAWs (\(shots.count))") {
                                    selection(shots)
                                }
                            }
                        }
                        if archive.raws.isEmpty { Text("No completed RAWs recorded on this iPhone.").foregroundStyle(.secondary) }
                    }
                } else if let error { Text(error) }
                else { ProgressView() }
                Section {
                    Button("Choose iPhone originals", systemImage: "photo.on.rectangle") { phone = true }
                } footer: {
                    Text("Select the source stills again. The picker supplies their current versions. Muffly can’t distinguish edited copies or inspect the original album.")
                }
                if let archive, !archive.batches.isEmpty {
                    Section("Imports on this iPhone") {
                        ForEach(archive.batches) { batch in
                            NavigationLink {
                                details(batch, in: archive)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(batch.started.formatted(date: .abbreviated, time: .shortened))
                                    Text("\(batch.source) · \(batch.count) shots · \(batch.saved) saves")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Reprocess photos").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { presented = false } }
            .task {
                do { archive = try await model.importArchive(owner: owner) }
                catch { self.error = error.localizedDescription }
            }
            .sheet(isPresented: $phone) {
                PhonePicker(model: model, owner: owner, presented: $phone, policy: policy,
                            focusNote: BatchNote.clean(note)) { presented = false }
            }
        }
    }

    private func selection(_ shots: [PreviousRAW], all: Bool = false) -> some View {
        RAWSelection(model: model, owner: owner, shots: shots, policy: policy, note: $note, presented: $presented,
                     selected: all ? Set(shots.map(\.id)) : [])
    }

    private func details(_ batch: PastImport, in archive: ImportArchive) -> some View {
        List {
            Section {
                if let prior = batch.focusNote {
                    Text(prior).textSelection(.enabled)
                    Button("Use this note for the rerun") { note = prior }
                        .disabled(note == prior)
                }
                if batch.phone {
                    Text("Return to Reprocess photos and choose the original iPhone stills again.")
                } else if batch.rawIDs.isEmpty {
                    Text("No completed file list for this import. Older versions only recorded counts. Choose previously processed RAWs by name and file date.")
                } else {
                    NavigationLink("Reprocess \(batch.rawIDs.count) completed RAWs or select fewer") {
                        selection(archive.raws.filter { batch.rawIDs.contains($0.id) }, all: true)
                    }
                }
            } header: { Text(batch.started.formatted()) }
            Section {
                Text("Check Photos → Library → Sort by Recently Added. Match by time and image. Muffly can’t identify or delete items in Photos.")
                if batch.saved > batch.outputs.count {
                    Text("\(batch.saved - batch.outputs.count) saves have no file details.")
                }
                ForEach(batch.outputs) { output in
                    VStack(alignment: .leading) {
                        Text(batch.phone ? "iPhone still" : output.name)
                        if let date = output.captured { Text("Captured \(date.formatted())") }
                        Text("Saved \(output.saved.formatted())").foregroundStyle(.secondary)
                    }.font(.subheadline)
                }
            } header: { Text("\(batch.saved) confirmed saves") }
        }.navigationTitle(batch.source)
    }
}

private struct RAWSelection: View {
    let model: ImportModel
    let owner: UUID
    let shots: [PreviousRAW]
    let policy: PhotoSavePolicy
    @Binding var note: String
    @Binding var presented: Bool
    @State var selected: Set<String>
    @State private var search = ""
    @State private var folder = false
    @State private var error: String?
    private var files: Bool { shots.first?.usesFiles == true }
    private var filtered: [PreviousRAW] {
        search.isEmpty ? shots : shots.filter {
            $0.name.localizedCaseInsensitiveContains(search) ||
            $0.date?.formatted().localizedCaseInsensitiveContains(search) == true
        }
    }

    var body: some View {
        List {
            Section {
                BatchNoteField(text: $note, rerun: true)
                Button("Select all shown (\(filtered.count))") { selected.formUnion(filtered.map(\.id)) }
                Button("Clear selection") { selected.removeAll() }
            } footer: {
                Text("Dates come from source files. Reconnect the original card using \(files ? "Files" : "USB"). Every selected RAW must match.")
            }
            ForEach(filtered) { shot in
                Button {
                    if !selected.insert(shot.id).inserted { selected.remove(shot.id) }
                } label: {
                    HStack {
                        Image(systemName: selected.contains(shot.id) ? "checkmark.circle.fill" : "circle")
                        Text(shot.name).foregroundStyle(.primary)
                        Spacer()
                        if let date = shot.date { Text(date.formatted()).font(.caption).foregroundStyle(.secondary) }
                    }
                }.accessibilityAddTraits(selected.contains(shot.id) ? .isSelected : [])
            }
        }
        .searchable(text: $search, prompt: "Name or file date")
        .navigationTitle("Choose RAWs")
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                Text(policy.summary).font(.caption)
                if let error { Text(error).font(.caption) }
                if model.stopped { Text("Resume imports first.") }
                else if model.copying { Text("Wait for the current copy to finish.") }
                Button(files ? "Choose folder for \(selected.count) RAWs" : "Read \(selected.count) RAWs via USB") {
                    if files { folder = true } else { start(.camera) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty || model.copying || model.stopped || model.isStopping)
            }.padding().frame(maxWidth: .infinity).background(.bar)
        }
        .fileImporter(isPresented: $folder, allowedContentTypes: [.folder]) { result in
            do { start(.folder(try result.get())) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func start(_ input: ImportModel.Input) {
        guard presented, owner == model.account.userID else { return }
        model.read(input, rerun: .init(owner: owner, ids: selected, policy: policy, focusNote: BatchNote.clean(note)))
        presented = false
    }
}
