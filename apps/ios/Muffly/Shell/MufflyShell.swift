import SwiftUI

private extension Module {
    var icon: String {
        switch self {
        case .tasks: "checklist"
        case .habits: "rectangle.on.rectangle"
        case .photos: "camera"
        case .books: "headphones"
        case .alarm: "alarm.fill"
        case .nounly: "text.book.closed"
        case .sites: "globe"
        case .account: "person.crop.circle"
        }
    }

    var color: Color {
        switch self {
        case .tasks: .blue
        case .habits: .green
        case .photos: .orange
        case .books: .purple
        case .alarm: .orange
        case .nounly: .indigo
        case .sites: .teal
        case .account: .secondary
        }
    }
}

struct MufflyShell: View {
    private enum Screen: Equatable {
        case home, commands(Module), work(Module), practice
    }

    @Binding var incoming: MufflyLink?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmReplay = false
    @State private var replayingIntro = false
    private var account: PhotoAccount { camera.account }
    @State private var practice: PracticeStore?
    @State private var offlineShelf: BookShelf?
    @State private var listener: ListeningPlayer?
    @State private var camera = ImportModel.shared
    @State private var cameraOpened = false
    @State private var photoCommand: CameraImportView.Command?
    @State private var screen = Screen.home
    @State private var current = Module.tasks
    @State private var showApps = false
    @State private var showAccount = false
    @State private var pending: MufflyLink?
    @State private var openingDot = false
    @State private var dotFailed = false
    private struct Page: Identifiable {
        let id = UUID()
        let path: String
    }
    @State private var pages: [Module: Page] = [:]
    @State private var data = CommandData()
    @State private var unavailable = false

    private var importing: Bool {
        return camera.deciding || (camera.isRunning && !camera.waiting)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                // Keep live pages mounted while switching, including forms, scroll and playback.
                if let owner = account.userID {
                    ForEach(Module.allCases, id: \.self) { app in
                        if let page = pages[app] {
                            WebModule(account: account, owner: owner, path: page.path)
                                .id(page.id)
                                .visible(screen == .work(app))
                        }
                    }
                    .id(owner)
                }
                if let practice {
                    PracticeView(store: practice) { center(.habits) }.visible(screen == .practice)
                }
                if let listener {
                    ListeningView(player: listener, presented: screen == .work(.books) &&
                                  !showApps && !showAccount && !replayingIntro)
                        .visible(screen == .work(.books))
                }
                if cameraOpened {
                    CameraImportView(model: camera, command: $photoCommand)
                        .visible(screen == .work(.photos))
                }
                switch screen {
                case .home: commands(nil)
                case .commands(let app): commands(app)
                case .work, .practice: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            dock
        }
        .allowsHitTesting(!replayingIntro)
        .accessibilityHidden(replayingIntro)
        .overlay {
            if replayingIntro {
                MufflyIntro(audioInUse: { listener?.playing == true }) { replayingIntro = false }
            }
        }
        .alert("Play Muffin Armageddon?", isPresented: $confirmReplay) {
            Button("Cancel", role: .cancel) {}
            Button("Play") { replayingIntro = true }
        } message: {
            Text("Reduce Motion is on. This plays 16 seconds of rapid motion, flashes and sound.")
        }
        .sheet(isPresented: $showApps) { picker }
        .sheet(isPresented: $showAccount, onDismiss: {
            let afterSignIn = pending
            pending = nil
            guard account.userID != nil else { incoming = nil; return }
            if incoming != nil { followLink() }
            else if let afterSignIn { navigate(afterSignIn) }
        }) { PhotoAccountView(account: account) }
        .alert("Couldn’t open Dot", isPresented: $dotFailed) {
            Button("Edit profile") { web(.account, "/profile") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check your connection and your private Dot link in Account → Edit profile.")
        }
        .onChange(of: incoming, initial: true) { followLink() }
        .onChange(of: importing) { followLink() }
        .onChange(of: screen) {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        .onChange(of: PushDevice.shared.destination, initial: true) {
            guard let kind = PushDevice.shared.destination else { return }
            PushDevice.shared.destination = nil
            if kind == "photo-review", account.userID != nil {
                photos(.review)
                return
            }
            guard !importing else { return }
            if kind == "habits" { study() } else { center(.photos) }
        }
        .task(id: phase) {
            if phase == .active {
                PhotoBackground.endGrace()
                account.restoreIfUnlocked()
                await PushDevice.shared.connect(account)
            } else if phase == .background && camera.isRunning && camera.progress.safeToUnplug {
                PhotoBackground.continueBriefly()
            }
        }
        .onChange(of: account.userID) {
            if account.userID == nil {
                incoming = nil
                dotFailed = false
                PushDevice.shared.stop()
            } else { Task { await PushDevice.shared.connect(account) } }
            practice = nil
            if screen == .practice { center(.habits) }
            listener?.close()
            listener = nil
            if offlineShelf?.api.owner != account.userID { offlineShelf = nil }
            pages.removeAll()
            data = CommandData()
            unavailable = false
            if screen != .work(.photos) {
                cameraOpened = false
                if case .work(let app) = screen { screen = .commands(app) }
            }
            camera.accountChanged(openCamera: cameraOpened)
        }
        .onChange(of: phase) {
            if phase != .active {
                listener?.flush()
                offlineShelf?.stopBulk()
            }
        }
        .task(id: phase == .active ? account.userID : nil) {
            guard phase == .active, let owner = account.userID else { return }
            let shelf = library(owner)
            while !Task.isCancelled && shelf.api.active {
                await shelf.refresh()
                if !Task.isCancelled { shelf.startBulk() }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: account.userID) {
            guard let owner = account.userID else { return }
            await camera.resumeSaved()
            guard account.userID == owner else { return }
            let saved = PracticeStore(api: AccountAPI(account: account, owner: owner))
            if !saved.state.pending.isEmpty || !saved.state.feedback.isEmpty {
                practice = saved
                await saved.sync()
            }
        }
        .onAppear {
            #if targetEnvironment(simulator)
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-SamplePreview") || args.contains("-SampleSave") { photos() }
            #endif
        }
    }

    private func commands(_ app: Module?) -> some View {
        NavigationStack {
            List {
                if account.userID == nil {
                    Section {
                        row("Sign in", "person.crop.circle", .blue) { showAccount = true }
                    }
                }
                if let app {
                    if pages[app] != nil {
                        Section { row("Resume", "arrow.uturn.forward", app.color) { screen = .work(app) } }
                    }
                    moduleCommands(app)
                } else {
                    home
                }
                if unavailable {
                    Section {
                        Button("Retry unavailable counts", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    } footer: {
                        Text("Some information couldn’t be refreshed. Check your connection.")
                    }
                }
            }
            .navigationTitle(app?.rawValue ?? "Home")
            .toolbar {
                if app == nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            if reduceMotion { confirmReplay = true }
                            else { replayingIntro = true }
                        } label: {
                            Image("Muffin")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Replay Muffin Armageddon")
                        .accessibilityHint("Plays the intro with sound.")
                    }
                }
            }
            .refreshable { await refresh() }
            .task(id: account.userID) { await refresh() }
            .onChange(of: phase) { if phase == .active { Task { await refresh() } } }
        }
        .id(app)
    }

    @MainActor private func refresh() async {
        guard let owner = account.userID else { return }
        let updated = try? await CommandData.load(account: account, owner: owner)
        guard !Task.isCancelled, owner == account.userID else { return }
        data = updated ?? CommandData()
        unavailable = data.tasks == nil || data.practice == nil || data.sites == nil || data.books == nil
    }

    @ViewBuilder private var home: some View {
        Section("Today") {
            row("Tasks", Module.tasks.icon, .blue, data.tasks.map { "\($0.tasks.count) open" }) { center(.tasks) }
            row("Habit practice", Module.habits.icon, .green, due) { center(.habits) }
            row("Alarm", Module.alarm.icon, .orange) { center(.alarm) }
            if !camera.suggestions.isEmpty {
                row("Review suggestions", "photo.stack", .orange, "\(camera.suggestions.count)") { photos(.review) }
            }
        }
        if let pinned = data.tasks?.pinned(at: .now), !pinned.isEmpty {
            Section("Pinned tasks") {
                ForEach(pinned.prefix(3)) { task in
                    row(task.title, "pin", .blue) { web(.tasks, "/tasks/?edit=" + task.id.uuidString.lowercased()) }
                }
            }
        }
        Section("Library") {
            row("Photos", Module.photos.icon, .orange, camera.activity.events.isEmpty ? nil : camera.title) { center(.photos) }
            row("Audiobooks", Module.books.icon, .purple, data.books.map { "\($0.count)" }) { center(.books) }
            row("Nounly", Module.nounly.icon, .indigo) { nounly() }
            row("Sites", Module.sites.icon, .teal, data.sites.map { "\($0.count)" }) { center(.sites) }
        }
    }

    private var due: String? { data.practice.map { "\($0.recalls + $0.actions) due" } }

    @ViewBuilder private func moduleCommands(_ app: Module) -> some View {
        switch app {
        case .tasks:
            Section("Plan") {
                row("Add task", "plus.circle", .blue) { web(app, "/tasks/?edit=new") }
                row("Today", "sun.max", .orange) { web(app, "/tasks/") }
                row("Inbox", "tray", .blue) { web(app, "/tasks/?view=inbox") }
                row("Upcoming", "calendar", .red) { web(app, "/tasks/?view=upcoming") }
            }
            Section("Organize") {
                row("Browse lists", "list.bullet", .blue, data.tasks.map { "\($0.tasks.count) open" }) { web(app, "/tasks/?view=browse") }
                row("Completed", "checkmark.circle", .green) { web(app, "/tasks/?view=completed") }
            }
        case .habits:
            Section("Practice") {
                row("Practice now", "play.fill", .green, due) { study() }
                row("Study library", "books.vertical", .green) { web(app, "/recall/") }
                row("Browse cards", "rectangle.stack", .green) { web(app, "/recall/?view=browse") }
            }
            if let rounds = data.practice?.rounds, !rounds.isEmpty {
                Section("In progress") {
                    ForEach(rounds, id: \.id) { round in
                        row(round.independent ? "Resume set" : "Daily practice", "play", .green, "\(round.answered) / \(round.total)") {
                            study(round.id)
                        }
                    }
                }
            }
        case .photos:
            Section("Import") {
                row("Camera import", "camera", .orange, camera.activity.events.isEmpty ? nil : camera.title) { photos() }
                if account.userID != nil && !camera.copying && !camera.deciding && camera.input != .sample {
                    row("Import a folder", "folder", .orange) { photos(.folder) }
                }
                if !camera.suggestions.isEmpty {
                    row("Review suggestions", "photo.stack", .orange, "\(camera.suggestions.count)") { photos(.review) }
                }
                row("Import activity", "clock.arrow.circlepath", .orange) { photos(.activity) }
            }
            Section("Setup") {
                row("Camera setup", "questionmark.circle", .secondary) { photos(.setup) }
                if !importing { row("Try sample import", "play.circle", .secondary) { photos(sample: true) } }
            }
        case .books:
            if let shelf = offlineShelf {
                ContinueBooks(shelf: shelf) { book in
                    let player = listener ?? ListeningPlayer(shelf: shelf)
                    listener = player
                    player.resume(book)
                    screen = .work(.books)
                }
            }
            Section {
                if let listener, let book = listener.book {
                    HStack {
                        Button("Now Playing · " + book.title) { listener.browsing = false; screen = .work(.books) }
                        Spacer()
                        Button(listener.playing || listener.preparing ? "Pause" : "Resume") {
                            if listener.playing || listener.preparing { listener.pause() } else { listener.play() }
                        }
                    }.buttonStyle(.borderless)
                }
                if let shelf = offlineShelf { OfflineAudio(shelf: shelf) }
                row("Book library", app.icon, app.color, data.books.map { "\($0.count)" }) { listen() }
                row("Add or share a book", "person.badge.plus", app.color) { web(.account, "/audiobooks/") }
            }
            if let entries = data.books, !entries.isEmpty {
                Section("Listen") {
                    ForEach(entries, id: \.slug) { entry in
                        Button { listen(entry.slug) } label: {
                            VStack(alignment: .leading) {
                                Text(entry.title)
                                if let shelf = offlineShelf, let book = shelf.books.first(where: { $0.slug == entry.slug }) {
                                    Text(shelf.progress(book, speed: shelf.speed(book)) + " · " + shelf.storage(book.slug))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        case .alarm:
            if let owner = account.userID {
                WakePanel(owner: owner).id(owner)
            }
        case .nounly:
            Section { row("Practice nouns", app.icon, app.color) { nounly() } }
        case .sites:
            Section {
                row("All private sites", app.icon, app.color, data.sites.map { "\($0.count)" }) { web(app, "/sites/") }
                row("Manage sharing", "person.2", app.color) { web(app, "/settings/sharing") }
            }
            if let entries = data.sites, !entries.isEmpty {
                Section("Open") {
                    ForEach(entries, id: \.slug) { entry in
                        row(entry.title, "doc.text", app.color) { web(app, "/sites/" + entry.slug) }
                    }
                }
            }
        case .account:
            if let email = account.email {
                Section(email) {
                    row("Edit profile", "person.crop.circle", .blue) { web(app, "/profile") }
                    row("Sharing", "person.2", .blue) { web(app, "/settings/sharing") }
                    row("Account settings & sign out", "gear", .secondary) { showAccount = true }
                        .disabled(importing)
                }
            }
        }
    }

    private func row(_ title: String, _ icon: String, _ color: Color, _ detail: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(color).frame(width: 24).accessibilityHidden(true)
                Text(title).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer()
                if let detail { Text(detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func center(_ app: Module) {
        if app != .account { current = app }
        screen = .commands(app)
    }

    private func followLink() {
        guard let link = incoming, !importing, !showAccount else { return }
        incoming = nil
        showApps = false
        navigate(link)
    }

    private func navigate(_ link: MufflyLink) {
        if account.userID == nil && link != .home && link != .apps {
            pending = link
            showAccount = true
            return
        }
        switch link {
        case .home: screen = .home
        case .apps: showApps = true
        case .commands(let app): center(app)
        case .web(let app, let path): web(app, path)
        case .nounly: nounly()
        case .book(let slug):
            current = .books
            listen(slug)
        case .dot: openDot()
        }
    }

    private func openDot() {
        guard let owner = account.userID, !openingDot else { return }
        openingDot = true
        Task {
            defer { openingDot = false }
            do {
                let destination = try await CommandData.dotLink(account: account, owner: owner)
                guard account.userID == owner else { return }
                guard let destination else {
                    if pages[.account]?.path == "/profile" { screen = .work(.account) }
                    else { web(.account, "/profile") }
                    return
                }
                openURL(destination) { opened in
                    if !opened && owner == account.userID { dotFailed = true }
                }
            } catch {
                if owner == account.userID { dotFailed = true }
            }
        }
    }

    private func web(_ app: Module, _ path: String) {
        guard account.userID != nil else {
            pending = .web(app, path)
            showAccount = true
            return
        }
        if app != .account { current = app }
        pages[app] = Page(path: path)
        screen = .work(app)
    }

    private func nounly() {
        current = .nounly
        if pages[.nounly] != nil { screen = .work(.nounly) }
        else { web(.nounly, "/nounly/") }
    }

    private func study(_ id: UUID? = nil) {
        guard let owner = account.userID else { showAccount = true; return }
        let session = practice ?? PracticeStore(api: AccountAPI(account: account, owner: owner))
        practice = session
        current = .habits
        screen = .practice
        Task { await session.open(id?.uuidString.lowercased()) }
    }

    private func library(_ owner: UUID) -> BookShelf {
        if let shelf = offlineShelf, shelf.api.owner == owner { return shelf }
        let shelf = BookShelf(api: AccountAPI(account: account, owner: owner))
        offlineShelf = shelf
        return shelf
    }

    private func listen(_ slug: String? = nil) {
        guard let owner = account.userID else { showAccount = true; return }
        let player = listener ?? ListeningPlayer(shelf: library(owner))
        listener = player
        screen = .work(.books)
        if let slug { player.select(slug) } else { player.browsing = true }
    }

    private func photos(_ action: CameraImportView.Command? = nil, sample: Bool = false) {
        cameraOpened = true
        if sample { camera.start(.sample) }
        photoCommand = action
        current = .photos
        screen = .work(.photos)
    }

    private var dock: some View {
        HStack(spacing: 0) {
            tab("Account", Module.account.icon, screen == .commands(.account) || screen == .work(.account)) { center(.account) }
            tab(current.rawValue, current.icon, screen == .commands(current) || screen == .work(current) || screen == .practice) { center(current) }
            tab("Dot", openingDot ? "hourglass" : "bubble.left", false) { navigate(.dot) }
                .disabled(openingDot)
            tab("Apps", "square.grid.2x2", showApps) { showApps = true }
            tab("Home", "house", screen == .home) { screen = .home }
        }
        .background(.bar)
    }

    private func tab(_ title: String, _ icon: String, _ selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var picker: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 22) {
                ForEach(Module.allCases.filter { $0 != .account }, id: \.self) { app in
                    Button {
                        showApps = false
                        current = app
                        if app == .nounly && account.userID != nil { nounly(); return }
                        if app == .habits && practice != nil { screen = .practice; return }
                        screen = pages[app] != nil || (app == .books && listener != nil) || (app == .photos && cameraOpened) ? .work(app) : .commands(app)
                    } label: {
                        VStack {
                            Image(systemName: app.icon).font(.title).foregroundStyle(.white)
                                .frame(width: 56, height: 56).background(app.color, in: RoundedRectangle(cornerRadius: 14))
                            Text(app.rawValue).font(.subheadline).foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal).padding(.vertical, 32)
        }
        .presentationDetents([.height(280), .medium])
        .presentationDragIndicator(.visible)
    }
}

private extension View {
    func visible(_ shown: Bool) -> some View {
        opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
    }
}

#Preview { MufflyShell(incoming: .constant(nil)) }
