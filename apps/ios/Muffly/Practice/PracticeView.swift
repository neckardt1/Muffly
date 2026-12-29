import SwiftUI

struct PracticeView: View {
    let store: PracticeStore
    let home: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var intervals: [String: Double]?
    @State private var comment = ""
    @State private var editing = false
    @State private var details = false
    @State private var ending = false
    @State private var feedbackSaved = false
    private var item: PracticeItem? { store.state.current }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let message = store.message {
                    HStack {
                        Text(message).font(.footnote)
                        Button("Retry") { Task { await store.open() } }
                    }
                }
                if let round = store.state.round, !store.empty {
                    ProgressView(value: Double(round.completed), total: Double(max(1, round.total)))
                        .tint(.green)
                    let attempts = round.attempts
                    Text("\(round.completed) of \(round.total) studied · \(attempts) \(attempts == 1 ? "recall attempt" : "recall attempts")")
                        .font(.caption).foregroundStyle(.secondary)
                    if let item {
                        card(item)
                            .id(item.id)
                            .disabled(store.busy)
                    } else if round.finished {
                        result("Set complete")
                    } else {
                        Spacer()
                        Text(round.waiting == nil ? "Ready to finish" : "One more review?").font(.title2.bold())
                        Spacer()
                        if let waiting = round.waiting {
                            Button("Review now") { choose("ahead", waiting) }.disabled(!store.ready)
                        }
                        Button("Finish") { choose("finish") }.buttonStyle(.borderedProminent)
                            .disabled(!store.ready)
                        if let undo = round.undo {
                            Button("Undo last grade", systemImage: "arrow.uturn.backward") { choose("undo", undo) }
                                .disabled(!store.ready)
                        }
                    }
                } else if store.empty {
                    result("No prompts in this set")
                } else {
                    Spacer()
                    if store.busy { ProgressView("Opening practice…") }
                    Spacer()
                }
            }
            .padding()
            .navigationTitle("Habit practice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Habits", action: home) }
                ToolbarItem(placement: .topBarTrailing) {
                    if store.state.round?.finished == false {
                        Menu {
                            Button("Skip practice today") { Task { if await store.skipToday() { home() } } }
                            Button("End this set", role: .destructive) { ending = true }.disabled(!store.ready)
                        } label: { Label("Set options", systemImage: "ellipsis.circle") }
                    }
                }
            }
            .confirmationDialog("Release unanswered cards?", isPresented: $ending) {
                Button("End this set", role: .destructive) { choose("release") }
            }
        }
        .task(id: item?.id) {
            comment = ""
            editing = false
            feedbackSaved = false
            details = false
            intervals = nil
            guard let item else { return }
            let preview = await store.preview(item)
            if !Task.isCancelled { intervals = preview }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled && (store.message != nil || !store.state.pending.isEmpty || !store.state.feedback.isEmpty) {
                    await store.sync()
                }
            }
        }
    }

    @ViewBuilder private func result(_ title: String) -> some View {
        Spacer()
        Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(.green)
        Text(title).font(.title2.bold())
        Spacer()
        Button("Check for more") { Task { await store.open(new: true) } }
            .buttonStyle(.borderedProminent).disabled(store.busy)
        Button("Habits home", action: home)
    }

    @ViewBuilder private func card(_ item: PracticeItem) -> some View {
        let visible = store.state.revealed == item.id
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if item.action { Text(item.back ?? "Habit check-in").foregroundStyle(.secondary) }
                Text(item.front).font(.title2.bold()).textSelection(.enabled)
                if !item.action {
                    Group {
                        if visible {
                            Text((try? AttributedString(markdown: item.back ?? "", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(item.back ?? ""))
                                .environment(\.openURL, OpenURLAction { $0.scheme == "https" ? .systemAction : .discarded })
                        } else { Text("Tap or swipe to reveal").foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 135, alignment: visible ? .leading : .center)
                    .padding().background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
                    .contentShape(Rectangle())
                    .onTapGesture { flip(item) }
                    .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
                        if abs(drag.translation.width) > max(45, abs(drag.translation.height) * 1.5) { flip(item) }
                    })
                }
                DisclosureGroup("Details", isExpanded: $details) {
                    if let due = PracticeAnswer.date(item.due_at) { Text("Due \(due.formatted())") }
                    Text("Revision \(item.revision)")
                    if item.returning_card == true { Text("Learning repeat") }
                }.font(.footnote)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        if editing {
            TextField("Comment on this card", text: $comment, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...4)
            HStack {
                Button("Cancel") { editing = false }
                Spacer()
                Button("Save") {
                    feedbackSaved = store.feedback(item.card_id, comment: comment.trimmingCharacters(in: .whitespacesAndNewlines))
                    if feedbackSaved { editing = false; comment = "" }
                }.disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || comment.count > 1000)
            }
        } else if item.action {
            choices(item, PracticeItem.outcomes, ["Yes", "No", "No opportunity", "Skip"])
        } else {
            HStack {
                Menu {
                    Button("Comment", systemImage: "text.bubble") { editing = true }
                    Menu("More") {
                        Button("Humanify") { feedbackSaved = store.feedback(item.card_id, comment: nil) }
                    }
                } label: {
                    Image(systemName: feedbackSaved ? "checkmark.bubble" : "bubble.left")
                        .frame(width: 44, height: 44).accessibilityLabel("Card feedback")
                }
                // Undo can arrive after the next prompt. Keep it off the grading row.
                if let undo = store.state.round?.undo {
                    Button { choose("undo", undo) } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward").frame(minHeight: 44)
                    }
                    .accessibilityLabel("Undo last grade")
                    .disabled(!store.ready)
                }
                Spacer()
                Button { choose("aside", item.id) } label: {
                    Text("Set aside until tomorrow").frame(minHeight: 44).contentShape(Rectangle())
                }.disabled(!store.ready)
            }.font(.subheadline)
            if visible {
                choices(item, PracticeItem.grades, ["Again", "Hard", "Good", "Easy"])
                // A second tap on Reveal should hide the answer, never grade it.
                Button { flip(item) } label: {
                    Label("Hide answer", systemImage: "eye.slash")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
            } else {
                Button { flip(item) } label: {
                    Text("Reveal answer").frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func choices(_ item: PracticeItem, _ values: [String], _ names: [String]) -> some View {
        let columns = item.action || typeSize >= .xxLarge ? 2 : 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns)) {
            ForEach(values.indices, id: \.self) { i in
                Button {
                    store.grade(item.id, values[i])
                } label: {
                    VStack(spacing: 3) {
                        Text(names[i]).font(.subheadline.bold())
                        if let minutes = intervals?[values[i]], !item.action {
                            Text(interval(minutes)).font(.caption)
                        }
                    }.frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 16))
            }
        }
    }

    private func interval(_ minutes: Double) -> String {
        if minutes < 60 { return "\(Int(minutes.rounded())) min" }
        if minutes < 1440 { return String(format: "%.1f hr", minutes / 60) }
        let days = Int((minutes / 1440).rounded())
        return days == 1 ? "1 day" : "\(days) days"
    }

    private func choose(_ action: String, _ event: String? = nil) {
        Task { await store.choose(action, event: event) }
    }

    private func flip(_ item: PracticeItem) {
        store.update { if $0.current?.id == item.id { $0.revealed = $0.revealed == item.id ? nil : item.id } }
    }
}
