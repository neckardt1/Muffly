import SwiftUI

struct ListeningView: View {
    let player: ListeningPlayer
    @State private var saving = false
    @State private var saved = 0
    @State private var scrub: Double?
    @State private var showingChapters = false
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
        .sheet(isPresented: $showingChapters) { chapterMenu }
        .onChange(of: player.slug, initial: true) { recount(); scrub = nil; showingChapters = false }
        .onChange(of: player.preparing) { recount() }
    }

    @ViewBuilder private func controls(_ book: Book) -> some View {
        let chapters = player.chapters
        let current = chapters.lastIndex { $0.start <= player.position } ?? 0
        Section {
            if let edition = book.edition {
                Text("\(clock(book.duration)) ready · \(edition.status.capitalized)").foregroundStyle(.secondary)
            }
            if chapters.indices.contains(current) {
                let chapter = chapters[current]
                if !chapter.part.isEmpty && chapter.part != chapter.title {
                    Text(chapter.part).font(.caption).foregroundStyle(.secondary)
                }
                Text(chapter.heading).bold()
                Slider(value: Binding(get: { min(max(scrub ?? player.position, chapter.start), chapter.end) },
                                      set: { scrub = $0 }),
                       in: chapter.start...chapter.end, onEditingChanged: { editing in
                    if !editing, let scrub {
                        player.seek(max(chapter.start, min(scrub, chapter.end - 0.05)))
                        self.scrub = nil
                    }
                }).accessibilityLabel("Chapter position")
                HStack {
                    Text(clock(max(0, (scrub ?? player.position) - chapter.start)))
                    Spacer()
                    Text(clock(chapter.length))
                }.monospacedDigit()
                if chapters.count > 1 {
                    HStack {
                        Button("‹ Previous") { player.seek(chapters[current - 1].start) }.disabled(current == 0)
                        Spacer()
                        Button("Chapters") { showingChapters = true }
                        Spacer()
                        Button("Next ›") { player.seek(chapters[current + 1].start) }.disabled(current + 1 == chapters.count)
                    }.buttonStyle(.borderless)
                }
            }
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

    private var chapterMenu: some View {
        let chapters = player.chapters
        let current = chapters.lastIndex { $0.start <= player.position } ?? 0
        return NavigationStack {
            List {
                ForEach(chapters.indices, id: \.self) { i in
                    let c = chapters[i]
                    if !c.part.isEmpty && c.part != c.title && (i == 0 || chapters[i-1].part != c.part) {
                        Text(c.part).font(.headline)
                    }
                    if c.section == 1 { Text(c.title).bold() }
                    Button { showingChapters = false; player.seek(c.start) } label: {
                        HStack {
                            if i == current { Image(systemName: "speaker.wave.2") }
                            Text(c.label)
                            Spacer()
                            Text(clock(c.length)).font(.caption).monospacedDigit()
                        }
                    }
                }
            }
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { showingChapters = false } }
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
