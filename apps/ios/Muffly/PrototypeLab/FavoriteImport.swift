import SwiftUI

struct FavoriteBatch {
    var rows = [DoseFavorite]()
    var error: String?

    init(_ text: String, existing: [DoseFavorite]) {
        var seen = Set(existing.map(\.label))
        for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let columns = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard (3...4).contains(columns.count) else {
                error = "Line \(index + 1) needs a name, amount and unit, and formulation separated by |."
                return
            }
            let strength = columns[1].split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard strength.count == 2,
                  let item = DoseFavorite(name: columns[0], amount: String(strength[0]), unit: String(strength[1]),
                                          form: columns[2], route: columns.count == 4 ? columns[3] : "").validated
            else {
                error = "Check line \(index + 1). Use a positive amount, a space and the exact unit."
                return
            }
            guard seen.insert(item.label).inserted else {
                error = "Duplicate favorite on line \(index + 1). Remove it before continuing."
                return
            }
            rows.append(item)
        }
    }
}

struct FavoriteImport: View {
    let sample: ObservationSample
    let commit: JournalCommit
    @State private var failed = false
    @State private var text = ""
    @State private var preview: [DoseFavorite] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if preview.isEmpty {
                    let batch = FavoriteBatch(text, existing: sample.favorites)
                    Section {
                        Text("Name | amount unit | formulation | route").font(.subheadline.bold())
                        Text("Sample A | 2 units | Tablet | Oral").foregroundStyle(.secondary)
                        if text.isEmpty {
                            PasteButton(payloadType: String.self) { lines in
                                text = lines.joined(separator: "\n")
                            }
                        }
                        TextEditor(text: $text).frame(minHeight: 120).accessibilityLabel("Favorite rows")
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.35)).allowsHitTesting(false))
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                    } header: {
                        Text("One favorite per line · route optional")
                    } footer: {
                        Text("Paste only your own list. The system clipboard is separate from the journal.")
                    }
                    if let error = batch.error { Text(error).foregroundStyle(.red) }
                    Button("Review favorites") { preview = batch.rows }
                        .disabled(batch.rows.isEmpty || batch.error != nil)
                } else {
                    Section {
                        ForEach(preview) { item in
                            VStack(alignment: .leading) {
                                Text("\(item.name) · \(item.amount) \(item.unit)").bold()
                                Text(item.details).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Check every amount and unit")
                    } footer: {
                        Text("Units are kept as entered. This adds favorites only. Nothing is logged as taken.")
                    }
                    Button("Add \(preview.count) favorites") {
                        if commit({ $0.favorites.append(contentsOf: preview) }) { dismiss() }
                        else { failed = true }
                    }
                    Button("Edit list") { preview = [] }
                }
            }
            .navigationTitle("Paste favorites").navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.journalSaveError($failed).journalPrivacy()
    }
}

extension View {
    func journalPrivacy() -> some View { modifier(JournalPrivacy()) }
}

private struct JournalPrivacy: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.privacySensitive().overlay {
            if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
    }
}
