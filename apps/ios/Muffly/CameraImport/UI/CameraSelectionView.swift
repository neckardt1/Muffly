import SwiftUI

struct CameraSelectionView: View {
    let model: ImportModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.selectionBatches.count == 1, let batch = model.selectionBatches.first {
                    SelectionPage(model: model, batch: batch).id(batch.id)
                } else {
                    List(model.selectionBatches) { batch in
                        NavigationLink {
                            SelectionPage(model: model, batch: batch)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(batch.name).font(.headline)
                                Text(batch.date, format: .dateTime.month().day().hour().minute())
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Text(batch.locked ? "Locked" : batch.protected ? "Waiting for selection" : "View import")
                                    .font(.caption)
                            }
                        }
                    }.navigationTitle("Camera selections")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct SelectionPage: View {
    let model: ImportModel
    let batch: CameraReview.Batch
    @State private var review: CameraReview?
    @State private var choices = [String: CameraSelection.Choice]()
    @State private var problem: String?
    @State private var confirming = false
    @State private var committing = false
    @State private var inspected: CameraReview.Item?
    @State private var processor = PhotoProcessor()

    var body: some View {
        Group {
            if let review {
                content(review)
            } else if let problem {
                ContentUnavailableView("Can’t open import", systemImage: "exclamationmark.triangle",
                                       description: Text(problem))
            } else { ProgressView("Verifying originals…") }
        }
        .navigationTitle(review?.locked == true ? "Selection locked" : "Final selection")
        .disabled(committing)
        .interactiveDismissDisabled(committing)
        .task(id: batch.id) { await load() }
        .onChange(of: model.selectionRevision) {
            if review?.locked == true || committing { Task { await load() } }
        }
        .onChange(of: model.reviewsPending) {
            if review?.locked == true && !model.reviewsPending { Task { await load() } }
        }
        .fullScreenCover(item: $inspected) { item in
            SelectionInspector(item: item, processor: processor)
        }
    }

    private func content(_ review: CameraReview) -> some View {
        let saved = review.items.count { $0.state == .saved }
        let selected = choices.values.count { $0 == .save }
        let rejected = choices.values.count { $0 == .reject }
        let originals = review.items.filter { $0.state == .originalOnly }
        let remaining = max(0, review.expected - choices.count)
        let ready = remaining == 0 && review.expected > 0 && review.items.allSatisfy(\.canChoose)
        let newSaves = selected - review.items.count { $0.state == .alreadySaved }
        return List {
            Section {
                VStack(alignment: .leading, spacing: 7) {
                    Text(batch.name).font(.headline)
                    Text(review.locked ?
                         "\(saved) of \(selected) saved · \(rejected) rejected" :
                         "\(selected) to save · \(rejected) to reject · \(remaining) undecided")
                        .font(.subheadline.bold()).monospacedDigit()
                    Text("Muffly keeps the originals on this iPhone and leaves your card untouched.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if let problem = problem ?? model.reviewError {
                    Text(problem).font(.subheadline).foregroundStyle(.orange)
                }
                if problem != nil {
                    Button("Reload selection") { Task { await load() } }
                } else if !review.locked && (review.items.count != review.expected || review.items.contains { !$0.canChoose }) {
                    Text("Finish processing, reconnect missing originals or check any interrupted saves before locking.")
                        .foregroundStyle(.secondary)
                    Button("Check again") { Task { await load() } }
                }
                if review.locked && review.items.contains(where: { $0.state == .waiting || $0.state == .checkPhotos }) {
                    Text("Use Suggestions to check or retry unfinished saves. An interrupted save needs a Photos check first.")
                        .font(.subheadline)
                }
            }
            Section(review.locked ? "Decisions" : "Review each edit") {
                ForEach(review.items.filter { $0.state != .originalOnly }) { item in row(item) }
            }
            if !originals.isEmpty {
                Section("Originals without edits") {
                    Text("Leave these undecided to reprocess them, or mark them for rejection in this import.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    let all = originals.allSatisfy { choices[$0.id] == .reject }
                    Button(all ? "Undo group rejection" : "Mark \(originals.count) unedited for rejection") {
                        for item in originals { choices[item.id] = all ? nil : .reject }
                    }
                    ForEach(originals) { item in row(item) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !review.locked {
                Button { confirming = true } label: {
                    Text(committing ? "Locking…" : "Lock selection").frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("camera.lock")
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
                .controlSize(.large).disabled(!ready || problem != nil || !model.canDecide)
                .padding().background(.bar)
            }
        }
        .alert("Lock \(selected) to save and \(rejected) to reject?", isPresented: $confirming) {
            Button(newSaves > 0 ? "Lock and save \(newSaves)" : "Confirm lock") {
                committing = true
                Task {
                    defer { committing = false }
                    do {
                        try await model.lockCameraSelection(review.proposal(choices))
                        await load()
                    } catch { problem = error.localizedDescription }
                }
            }
            Button("Back to review", role: .cancel) {}
        } message: {
            Text("These choices are final for this import. \(newSaves) new edits will go to Photos. Rejected originals stay in Muffly.")
        }
    }

    private func row(_ item: CameraReview.Item) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { inspected = item } label: {
                HStack(spacing: 12) {
                    SelectionThumbnail(url: item.editURL ?? item.previewURL, processor: processor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name).font(.subheadline.bold())
                        Text(item.status).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if item.canChoose {
                HStack {
                    if item.state != .alreadySaved { choice(.reject, item: item) }
                    if item.state != .originalOnly { choice(.save, item: item) }
                }.controlSize(.large)
            }
        }
        .padding(.vertical, 4)
    }

    private func choice(_ value: CameraSelection.Choice, item: CameraReview.Item) -> some View {
        let selected = choices[item.id] == value
        let title = value == .save ? (item.state == .alreadySaved ? "Keep saved" : "Save edit") : "Reject"
        return Button { choices[item.id] = selected ? nil : value } label: {
            Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(selected ? Color.accentColor : Color.primary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func load() async {
        do {
            let fresh = try await model.reviewCameraBatch(batch)
            choices = [:]
            for item in fresh.items { choices[item.id] = item.choice }
            review = fresh
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

private struct SelectionThumbnail: View {
    let url: URL?
    let processor: PhotoProcessor
    @State private var preview: UIImage?

    var body: some View {
        Group {
            if let preview { Image(uiImage: preview).resizable().scaledToFill() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }
        .frame(width: 75, height: 57).clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
        .task(id: url) {
            preview = nil
            if let url, let bytes = try? await processor.preview(url), !Task.isCancelled { preview = UIImage(data: bytes) }
        }
    }
}

private struct SelectionInspector: View {
    let item: CameraReview.Item
    let processor: PhotoProcessor
    @State private var image: ZoomPhoto.Source?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            HStack {
                Text(item.name)
                Spacer()
                Button("Done") { dismiss() }
            }.padding()
            if let image { ZoomPhoto(source: image) { if $0 == .down { dismiss() } } }
            else if failed { ContentUnavailableView("No local preview", systemImage: "photo") }
            else { ProgressView().frame(maxHeight: .infinity) }
        }
        .preferredColorScheme(.dark)
        .task {
            if let edit = item.editURL { image = .file(edit) }
            else if let url = item.previewURL, let bytes = try? await processor.preview(url) { image = .preview(bytes) }
            else { failed = true }
        }
    }
}
