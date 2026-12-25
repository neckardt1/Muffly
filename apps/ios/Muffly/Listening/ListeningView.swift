import SwiftUI

struct ListeningView: View {
    let player: ListeningPlayer
    @State private var saving = false
    @State private var saved = 0
    @State private var scrub: Double?
    private var shelf: BookShelf { player.shelf }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let message = shelf.message {
                        Text(message).foregroundStyle(.secondary)
                        Button("Retry") { Task { await shelf.refresh() } }
                    }
                    if let book = player.book {
                        controls(book, proxy)
                    } else {
                        Section { OfflineAudio(shelf: shelf) }
                        Section("Library") {
                            ForEach(shelf.books) { book in
                                Button { player.open(book) } label: {
                                    VStack(alignment: .leading) {
                                        Text(book.title).foregroundStyle(.primary)
                                        Text((book.owner_id == shelf.api.owner ? "Mine" : "Shared with me") + " · " + shelf.storage(book.slug))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            if shelf.books.isEmpty { Text("No books on this device. Pull to refresh.") }
                        }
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

    @ViewBuilder private func controls(_ book: Book, _ proxy: ScrollViewProxy) -> some View {
        let chapters = player.chapters
        let current = chapters.lastIndex { $0.start <= player.position } ?? 0
        Section {
            Text(shelf.storage(book.slug) + " on this iPhone").font(.caption).foregroundStyle(.secondary)
            if let edition = book.edition {
                Text("\(clock(book.duration)) ready · \(edition.status.capitalized)").foregroundStyle(.secondary)
            }
            if chapters.indices.contains(current) {
                let chapter = chapters[current]
                if !chapter.part.isEmpty && chapter.part != chapter.title {
                    Text(chapter.part).font(.caption).foregroundStyle(.secondary)
                }
                Text(chapter.heading).bold().id("playing")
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
                        Button("\(current + 1) of \(chapters.count)") { proxy.scrollTo(current, anchor: .center) }.accessibilityLabel("Show current chapter")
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
        }
        if !chapters.isEmpty {
            Section("Chapters") {
                ForEach(chapters.indices, id: \.self) { i in
                    let c = chapters[i]
                    let previous = i > 0 ? chapters[i-1] : nil
                    if !c.part.isEmpty && c.part != c.title && previous?.part != c.part {
                        Text(c.part).font(.headline)
                    }
                    if let parent = c.parent, previous?.parent != parent {
                        Text(parent).font(.subheadline.bold())
                    }
                    Button {
                        scrub = nil
                        player.seek(c.start)
                        proxy.scrollTo("playing", anchor: .top)
                    } label: {
                        HStack {
                            if i == current { Image(systemName: "speaker.wave.2.fill") }
                            Text(c.label).fontWeight(i == current ? .bold : .regular)
                            Spacer()
                            Text(clock(c.length)).font(.caption).monospacedDigit()
                        }
                    }.id(i).accessibilityAddTraits(i == current ? .isSelected : [])
                }
            }
        }
        Section("Downloads") {
            if book.edition != nil {
                OfflineAudio(shelf: shelf)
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
            if (shelf.savedCounts[book.slug] ?? saved) > 0 && !saving && !player.playing && !player.preparing {
                Button(book.edition == nil ? "Remove download" : "Remove this download and pause auto-save", role: .destructive) {
                    player.close()
                    shelf.removeDownloads(book)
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

struct OfflineAudio: View {
    let shelf: BookShelf

    var body: some View {
        Text(shelf.storage() + " on this iPhone").font(.headline)
        Toggle("Auto-save generated audio", isOn: Binding(get: { shelf.automatic }, set: { shelf.autoSave($0) }))
        Text((shelf.offlineStatus.isEmpty ? "" : shelf.offlineStatus + " · ") + "While Muffly is active, including cellular").font(.caption).foregroundStyle(.secondary)
    }
}
