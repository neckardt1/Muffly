import SwiftUI

struct ListeningView: View {
    let player: ListeningPlayer
    let presented: Bool
    @State private var saving = false
    @State private var saved = 0
    @State private var downloadNote = ""
    @State private var scrub: Double?
    private var shelf: BookShelf { player.shelf }

    var body: some View {
        NavigationStack {
            List {
                if let message = shelf.message {
                    Text(message).foregroundStyle(.secondary)
                    Button("Retry") { Task { await shelf.refresh() } }
                }
                if !player.browsing, let book = player.book {
                    controls(book)
                } else {
                    NowListening(player: player)
                    ContinueBooks(shelf: shelf, resume: player.resume)
                    Section { OfflineAudio(shelf: shelf) }
                    Section("Library") {
                        ForEach(shelf.books) { book in
                            Button { player.browse(book) } label: {
                                VStack(alignment: .leading) {
                                    Text(book.title).foregroundStyle(.primary)
                                    Text(shelf.progress(book, speed: shelf.speed(book))).font(.subheadline)
                                    Text((book.household == true ? "Shared library" : book.owner_id == shelf.api.owner ? "Mine" : "Shared with me") + " · " + shelf.storage(book.slug))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if shelf.books.isEmpty { Text("No books on this device. Pull to refresh.") }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if presented, !player.browsing, let book = player.book {
                    playbackBar(book)
                }
            }
            .navigationTitle(player.browsing ? "Audiobooks" : (player.book?.title ?? "Audiobooks"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !player.browsing && player.book != nil { ToolbarItem(placement: .topBarLeading) { Button("Library") { player.browsing = true } } }
            }
            // The player remains mounted across modules. A deep link that
            // resolves while hidden must not present a sheet over another app.
            .sheet(item: Binding(get: { presented ? player.proposed : nil },
                                 set: { if presented { player.proposed = $0 } })) { book in
                NavigationStack {
                    List {
                        Section {
                            Text(shelf.progress(book, speed: shelf.speed(book)))
                            Text(shelf.storage(book.slug) + " on this iPhone").foregroundStyle(.secondary)
                            if let edition = book.edition {
                                Text("\(clock(book.duration)) generated · \(edition.status.capitalized)")
                                    .foregroundStyle(.secondary)
                            }
                            Button("Play " + book.title) {
                                player.proposed = nil
                                player.resume(book)
                            }.fontWeight(.semibold)
                        }
                    }
                    .navigationTitle(book.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        Button("Keep listening") { player.proposed = nil }
                    } }
                }
                .presentationDetents([.medium, .large])
            }
            .refreshable { await shelf.refresh() }
        }
        .onChange(of: player.slug, initial: true) { recount(); scrub = nil; downloadNote = "" }
        .onChange(of: player.preparing) { recount() }
    }

    @ViewBuilder private func controls(_ book: Book) -> some View {
        let chapters = player.chapters
        let current = chapters.lastIndex { $0.start <= player.position } ?? 0
        Section {
            Text(shelf.progress(book, speed: player.speed, current: player.position)).font(.subheadline)
            Text(shelf.storage(book.slug) + " on this iPhone").font(.caption).foregroundStyle(.secondary)
            if let edition = book.edition {
                let ready = max(0, book.duration - player.position) * 100 / Double(player.speed)
                let local = shelf.offlineAhead(book, position: player.position) * 100 / Double(player.speed)
                Text("\(clock(local)) offline ahead · \(clock(ready)) generated ahead")
                    .foregroundStyle(.secondary)
                if edition.status == "credits" { Text("Narration paused · Add OpenRouter credits").font(.caption) }
                else if edition.status == "paused" { Text("Narration paused · More audio not available yet").font(.caption) }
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
                NavigationLink {
                    ListeningContents(player: player)
                } label: {
                    Label("Contents", systemImage: "list.bullet")
                    Spacer()
                    Text("\(current + 1) of \(chapters.count)").foregroundStyle(.secondary)
                }
                if chapters.count > 1 {
                    HStack {
                        neighbor(chapters, current - 1, previous: true)
                        Divider()
                        neighbor(chapters, current + 1, previous: false)
                    }.buttonStyle(.borderless)
                }
            }
            if player.waitingForNarration {
                Label("Waiting for more narration · Will continue when ready", systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            } else if book.atNarrationFrontier(player.position) {
                Text("Caught up · Continue when more is ready").font(.caption)
            } else if book.edition?.status == "complete" && player.position >= player.duration {
                Text("Finished · Play again to replay").font(.caption)
            }
            if let log = shelf.logs[book.slug] {
                ForEach(log.ahead(of: shelf.api.owner, at: player.position), id: \.listener) { other in
                    Button("Catch up to \(other.label) · \(clock(other.seconds))") {
                        player.catchUp(other.seconds)
                    }
                    .disabled(book.edition != nil && other.seconds > book.duration)
                }
            }
            if player.undoPosition != nil { Button("Undo catch-up") { player.undoCatchUp() } }
            Stepper(String(format: "%.2f×", Double(player.speed) / 100),
                    value: Binding(get: { player.speed }, set: { player.changeSpeed($0 - player.speed) }), in: 50...300, step: 5)
        }
        if let trial = book.edition?.trial {
            BlindTrial(shelf: shelf, book: book, trial: trial, index: player.index).id(book.slug)
        }
        Section("Downloads") {
            if book.edition != nil {
                if chapters.indices.contains(current) {
                    let c = chapters[current]
                    Menu {
                        Button("Current section") { save(book, book.files(from: c.start, to: c.end)) }
                        Button("Next 2 hours available") { save(book, book.files(from: player.position, to: player.position + 7200)) }
                        Button(book.edition?.status == "complete" ? "Full book" : "All available audio") { save(book, 0..<book.count) }
                    } label: {
                        Label(saving ? "Downloading…" : "Download now", systemImage: "arrow.down.circle")
                    }.disabled(saving)
                    Text("Uses your current connection. Only saves existing audio.").font(.caption)
                    if !downloadNote.isEmpty { Text(downloadNote).font(.caption) }
                }
                Toggle("Auto-save this book", isOn: Binding(
                    get: { !shelf.excluded.contains(book.slug) },
                    set: { shelf.includeInAutoSave(book, $0) }
                ))
                Text("\(shelf.savedCounts[book.slug] ?? saved) of \(book.count) files saved for this book")
            } else {
                Button(saving ? "Saving…" : "Save offline") {
                    saving = true
                    Task {
                        defer { saving = false; recount() }
                        do { _ = try await shelf.download(book, 0) }
                        catch { shelf.message = "Download interrupted. Tap Save again to resume." }
                    }
                }.disabled(saving || saved > 0)
            }
            if (shelf.savedCounts[book.slug] ?? saved) > 0 && !saving {
                Button(book.edition == nil ? "Remove download" : "Remove downloads for this book", role: .destructive) {
                    player.close()
                    shelf.removeDownloads(book)
                }.disabled(player.wantsPlayback)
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

    private func playbackBar(_ book: Book) -> some View {
        VStack(spacing: 0) {
            Divider()
            if player.preparing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Preparing audio…")
                }
                .font(.subheadline)
                .padding(.top, 8)
            } else if let message = player.error {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                    .padding(.horizontal).padding(.top, 8)
            }
            HStack {
                Button { player.seek(player.position - 15) } label: {
                    Image(systemName: "gobackward.15")
                        .frame(width: 60, height: 60).contentShape(Rectangle())
                }
                .accessibilityLabel("Back 15 seconds")
                .disabled(book.count == 0)
                Spacer()
                Button {
                    if player.wantsPlayback { player.pause() } else { player.play() }
                } label: {
                    Image(systemName: player.wantsPlayback ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 54))
                }
                .accessibilityLabel(player.wantsPlayback ? "Pause" : "Play")
                Spacer()
                Button { player.seek(player.position + 30) } label: {
                    Image(systemName: "goforward.30")
                        .frame(width: 60, height: 60).contentShape(Rectangle())
                }
                .accessibilityLabel("Forward 30 seconds")
                .disabled(book.count == 0)
            }
            .font(.title)
            .buttonStyle(.borderless)
            .padding(.horizontal, 32)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }

    private func save(_ book: Book, _ files: Range<Int>) {
        saving = true
        downloadNote = ""
        Task {
            defer { saving = false; recount() }
            do {
                try await shelf.save(book, files: files)
                if player.slug == book.slug { downloadNote = "Saved offline" }
            } catch {
                if player.slug == book.slug { downloadNote = "Interrupted. Check storage or connection and retry." }
            }
        }
    }

    private func neighbor(_ list: [ListeningChapter], _ index: Int, previous: Bool) -> some View {
        let exists = list.indices.contains(index)
        return Button {
            if exists { player.seek(list[index].start) }
        } label: {
            VStack(alignment: previous ? .leading : .trailing, spacing: 3) {
                Text(previous ? "‹ Previous" : "Next ›").font(.caption.bold())
                Text(exists ? list[index].label : (previous ? "Start" : "End")).font(.subheadline).lineLimit(2)
            }
            .multilineTextAlignment(previous ? .leading : .trailing)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: previous ? .leading : .trailing)
        }.disabled(!exists)
    }

    private func recount() {
        guard let book = player.book else { return }
        saved = shelf.savedCounts[book.slug] ?? 0
    }

    private func clock(_ value: Double) -> String {
        let s = Int(value)
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

struct OfflineAudio: View {
    let shelf: BookShelf

    var body: some View {
        Text(shelf.storage() + " on this iPhone").font(.headline)
        Toggle("Auto-save generated audio", isOn: Binding(get: { shelf.automatic }, set: { shelf.autoSave($0) }))
        Toggle("Allow cellular library downloads", isOn: Binding(get: { shelf.cellular }, set: { shelf.allowCellular($0) }))
        if shelf.automatic && !shelf.canSave {
            Text("Waiting for Wi-Fi · Playback buffers about 2 hours on cellular").font(.caption)
        }
        Text(shelf.offlineStatus + " · While Muffly is open").font(.caption).foregroundStyle(.secondary)
    }
}

private struct ListeningContents: View {
    let player: ListeningPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var jump = 0

    var body: some View {
        let chapters = player.chapters
        let current = chapters.lastIndex { $0.start <= player.position } ?? 0
        let visible = chapters.indices.filter { i in
            search.isEmpty || (chapters[i].part + " " + chapters[i].heading).localizedStandardContains(search)
        }
        ScrollViewReader { proxy in
            List {
                ForEach(visible.indices, id: \.self) { offset in
                    let i = visible[offset]
                    let chapter = chapters[i]
                    let previous = offset == 0 ? nil : chapters[visible[offset - 1]]
                    VStack(alignment: .leading, spacing: 8) {
                        if !chapter.part.isEmpty && chapter.part != chapter.title && previous?.part != chapter.part {
                            Text(chapter.part).font(.headline)
                        }
                        if let parent = chapter.parent, previous?.parent != parent {
                            Text(parent).font(.subheadline.bold())
                        }
                        let available = player.book.map { book in
                            player.shelf.online || player.shelf.cached(book, book.locate(chapter.start))
                        } ?? false
                        let local = player.book.map { book in
                            player.shelf.offlineAhead(book, position: chapter.start) >= chapter.length - 0.05
                        } ?? false
                        Button {
                            player.seek(chapter.start)
                            dismiss()
                        } label: {
                            HStack {
                                if i == current { Image(systemName: "speaker.wave.2.fill") }
                                Text(chapter.label).fontWeight(i == current ? .bold : .regular)
                                Spacer()
                                if local { Image(systemName: "arrow.down.circle.fill").accessibilityLabel("Available offline") }
                                Text(String(format: "%d:%02d", Int(chapter.length)/60, Int(chapter.length)%60))
                                    .font(.caption).monospacedDigit()
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.borderless).disabled(!available).accessibilityAddTraits(i == current ? .isSelected : [])
                    }.id(chapter.start)
                }
            }
            .overlay { if visible.isEmpty { ContentUnavailableView.search(text: search) } }
            .searchable(text: $search, prompt: "Part, chapter or section")
            .navigationTitle("Contents")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Current") { search = ""; jump += 1 }
                }
            }
            .task(id: jump) {
                await Task.yield()
                if chapters.indices.contains(current) { proxy.scrollTo(chapters[current].start, anchor: .center) }
            }
        }
    }
}

struct ContinueBooks: View {
    let shelf: BookShelf
    let resume: (Book) -> Void

    var body: some View {
        let recent = shelf.recent
        if !recent.isEmpty {
            Section("Continue Listening") {
                ForEach(recent) { book in
                    Button { resume(book) } label: {
                        HStack {
                            Image(systemName: "play.circle.fill").font(.title2)
                            VStack(alignment: .leading) {
                                Text(book.title).lineLimit(1).foregroundStyle(.primary)
                                Text(shelf.progress(book, speed: shelf.speed(book))).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct NowListening: View {
    let player: ListeningPlayer
    var body: some View {
        if let book = player.book {
            HStack {
                Button { player.browsing = false } label: {
                    VStack(alignment: .leading) {
                        Text(player.waitingForNarration ? "Waiting for narration" : "Now Playing").font(.caption)
                        Text(book.title).lineLimit(1)
                    }
                }
                Spacer()
                Button {
                    if player.wantsPlayback { player.pause() } else { player.play() }
                } label: {
                    Image(systemName: player.wantsPlayback ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title).accessibilityLabel(player.wantsPlayback ? "Pause" : "Resume")
                }
            }.buttonStyle(.borderless)
        }
    }
}

private struct BlindTrial: View {
    let shelf: BookShelf
    let book: Book
    let trial: Book.Trial
    let index: Int
    @State private var revealed: Int?
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        Section("Blind voice trial · " + trial.status.capitalized) {
            if trial.status == "available" {
                Text("Next six sections in random order. Three Full, three Turbo. Up to 4,000 characters each.")
                Text(String(format: "Up to $%.2f total · $%.2f extra vs Turbo", Double(trial.total_cents)/100, Double(trial.extra_cents)/100))
            } else {
                Text("Starts at section \(trial.first + 1) · \(trial.count) sections")
            }
            if trial.can_manage {
                let start = trial.status == "available"
                if !start { Text("Stopping keeps audio already committed.").font(.caption) }
                Button(start ? "Start paid trial" : "Stop future trial sections") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            _ = try await shelf.api.rpc("audiobook_trial", ["p_user": shelf.api.id, "p_slug": book.slug,
                                "p_first": trial.first, "p_action": start ? "start" : "stop"])
                            failed = false
                        } catch { failed = true }
                        await shelf.refresh()
                    }
                }.disabled(busy)
            }
            if failed { Text("Couldn’t confirm the change. Refresh before retrying.") }
            if let parts = book.edition?.segments, parts.indices.contains(index), let model = parts[index].model {
                if revealed == index { Text(model) }
                else { Button("Reveal current section’s model") { revealed = index } }
            }
        }.onChange(of: index) { revealed = nil }
    }
}
