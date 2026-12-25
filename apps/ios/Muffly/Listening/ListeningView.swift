import SwiftUI

struct ListeningView: View {
    let player: ListeningPlayer
    @State private var saving = false
    @State private var saved = 0
    @State private var scrub: Double?
    private var shelf: BookShelf { player.shelf }

    var body: some View {
        NavigationStack {
            List {
                if let message = shelf.message {
                    Text(message).foregroundStyle(.secondary)
                    Button("Retry") { Task { await shelf.refresh() } }
                }
                if let book = player.book {
                    controls(book)
                } else {
                    Section("Library") {
                        ForEach(shelf.books) { book in
                            Button { player.open(book) } label: {
                                VStack(alignment: .leading) {
                                    Text(book.title).foregroundStyle(.primary)
                                    Text(book.owner_id == shelf.api.owner ? "Mine" : "Shared with me")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if shelf.books.isEmpty { Text("No books on this device. Pull to refresh.") }
                    }
                }
            }
            .navigationTitle(player.book?.title ?? "Audiobooks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if player.book != nil { ToolbarItem(placement: .topBarLeading) { Button("Library") { player.close() } } }
            }
            .refreshable { await shelf.refresh() }
        }
        .task {
            while !Task.isCancelled {
                await shelf.refresh()
                player.openSelection()
                if let book = player.book { await shelf.sync(book) }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task {
            while !Task.isCancelled {
                player.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onChange(of: player.slug, initial: true) { recount(); scrub = nil }
        .onChange(of: player.preparing) { recount() }
    }

    @ViewBuilder private func controls(_ book: Book) -> some View {
        Section {
            if let edition = book.edition {
                Text("\(clock(book.duration)) ready · \(edition.status.capitalized)").foregroundStyle(.secondary)
                if edition.segments.indices.contains(player.index) { Text(edition.segments[player.index].title).bold() }
            }
            if player.duration > 0 {
                Slider(value: Binding(get: { min(scrub ?? player.position, player.duration) }, set: { scrub = $0 }),
                       in: 0...player.duration, onEditingChanged: { editing in
                    if !editing, let scrub { player.seek(scrub); self.scrub = nil }
                }).accessibilityLabel("Position")
            }
            HStack {
                Text(clock(scrub ?? player.position))
                Spacer()
                if player.duration > 0 { Text(clock(player.duration)) }
            }.monospacedDigit()
            HStack {
                Button { player.seek(player.position - 15) } label: { Image(systemName: "gobackward.15") }
                Spacer()
                Button {
                    if player.playing || player.preparing { player.pause() } else { player.play() }
                } label: {
                    Image(systemName: player.playing || player.preparing ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 54))
                        .accessibilityLabel(player.playing || player.preparing ? "Pause" : "Play")
                }
                Spacer()
                Button { player.seek(player.position + 30) } label: { Image(systemName: "goforward.30") }
            }.font(.title).buttonStyle(.borderless).disabled(book.count == 0)
            Stepper(String(format: "%.2f×", Double(player.speed) / 100),
                    value: Binding(get: { player.speed }, set: { player.changeSpeed($0 - player.speed) }), in: 50...300, step: 5)
            if player.preparing { ProgressView("Preparing audio…") }
            if let message = player.error { Text(message).foregroundStyle(.secondary) }
            Button {
                saving = true
                Task {
                    defer { saving = false; recount() }
                    do {
                        for i in book.offlineRange(from: player.position) {
                            _ = try await shelf.download(book, i)
                            recount()
                        }
                    } catch { shelf.message = "Download interrupted. Tap Save again to resume." }
                }
            } label: {
                Label(saving ? "Saving…" : book.edition == nil ? "Save offline" : "Save up to 2h offline",
                      systemImage: "arrow.down.circle")
            }.disabled(saving || book.count == 0)
            Text("\(saved) of \(book.count) parts saved").font(.footnote)
        }
        if saved > 0 && !saving && !player.playing && !player.preparing {
            Button("Remove downloaded audio", role: .destructive) {
                player.close()
                shelf.removeDownloads(book)
            }
        }
        if let parts = book.edition?.segments {
            Section("Parts") {
                ForEach(parts.indices, id: \.self) { index in
                    Button(parts[index].title) { player.seek(book.start(index)) }
                }
            }
        }
        Section("Listening log") {
            if player.moments.isEmpty { Text("No listens yet") }
            ForEach(Array(player.moments.enumerated()), id: \.offset) { _, moment in
                Button { player.seek(moment.seconds) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(moment.listener == shelf.api.owner ? "You" : moment.label)
                            Text(Date(timeIntervalSince1970: Double(moment.at_ms) / 1000), style: .relative)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(clock(moment.seconds)).monospacedDigit()
                    }
                }
            }
        }
    }

    private func recount() {
        guard let book = player.book else { return }
        saved = (0..<book.count).filter { shelf.cached(book, $0) }.count
    }

    private func clock(_ value: Double) -> String {
        let s = Int(value)
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}
