import SwiftUI

struct SuggestionReview: View {
    let model: ImportModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    Text(model.input == .sample
                         ? "These are sample previews. Try keeping one to simulate the edit."
                         : "Rank is within each burst. Keep a frame to edit its RAW and save it to Photos. You may need the card again.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let error = model.reviewError {
                        Text(error).foregroundStyle(.orange)
                    }
                    ForEach(model.suggestions) { item in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(item.frame.rating).font(.headline.monospacedDigit())
                                Spacer()
                                if let date = item.shot.date {
                                    Text(date, format: .dateTime.month().day().hour().minute())
                                        .foregroundStyle(.secondary).font(.caption)
                                }
                            }
                            if let image = UIImage(contentsOfFile: item.preview.path) {
                                Image(uiImage: image).resizable().scaledToFit()
                                    .frame(maxWidth: .infinity, maxHeight: 400)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .accessibilityLabel(item.shot.original.name)
                            } else {
                                Label("Preview unavailable", systemImage: "photo.badge.exclamationmark")
                            }
                            Text(item.shot.original.name).font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Dismiss") { decide(item, keep: false) }
                                    .buttonStyle(.bordered).tint(.primary)
                                Spacer()
                                Button("Keep & edit") { decide(item, keep: true) }
                                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
                            }
                            .controlSize(.large)
                            .disabled(!model.canDecide)
                        }
                        Divider()
                    }
                }
                .padding(20)
            }
            .navigationTitle("Suggestions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func decide(_ item: PhotoSuggestion, keep: Bool) {
        Task {
            await model.decide(item, keep: keep)
            if model.reviewError == nil && (keep || model.suggestions.isEmpty) { dismiss() }
        }
    }
}
