import Combine
import SwiftUI
import SafariServices

extension Module {
    var icon: String {
        switch self {
        case .tasks: "checklist"
        case .habits: "rectangle.on.rectangle"
        case .photos: "camera"
        case .books: "headphones"
        case .alarm: "alarm.fill"
        case .nounly: "text.book.closed"
        case .sites: "globe"
        case .lighting: "lightbulb.fill"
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
        case .lighting: .yellow
        case .account: .secondary
        }
    }
}

struct MufflyShell: View {
    enum Screen: Equatable {
        case home, standardHome, experience(String), commands(Module), work(Module), practice, bookManagement

        var isHome: Bool { self == .home || self == .standardHome }

        var commandModule: Module? {
            switch self {
            case .work(let app): app
            case .practice: .habits
            case .bookManagement: .books
            case .home, .standardHome, .experience, .commands: nil
            }
        }

        func resumeTitle(practiceFinished: Bool) -> String? {
            switch self {
            case .work(let app): "Resume \(app.rawValue)"
            case .practice where !practiceFinished: "Resume habit practice"
            default: nil
            }
        }

        func homeTap(in catalog: ShellCatalog) -> Self {
            self == .home && catalog.screen(catalog.home) != nil ? .standardHome : .home
        }

        func pairedHome(in catalog: ShellCatalog, revision: String?) -> ShellCatalog.Entry? {
            guard isHome, let home = catalog.screen(catalog.home), home.revision == revision else { return nil }
            return home
        }
    }

    @Binding var incoming: MufflyLink?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmReplay = false
    @State private var replayingIntro = false
    private var account: PhotoAccount { camera.account }
    @State private var practice: PracticeStore?
    @State private var wake = WakeSession()
    private let listening = ListeningSession.shared
    private var offlineShelf: BookShelf? { listening.shelf?.api.active == true ? listening.shelf : nil }
    private var listener: ListeningPlayer? { offlineShelf == nil ? nil : listening.player }
    @State private var camera = ImportModel.shared
    @State private var cameraOpened = false
    @State private var photoCommand: CameraImportView.Command?
    @State private var screen = Screen.home
    @State private var pairedRevision: String?
    @State private var navigationVersion = 0
    @State private var current = Module.tasks
    @State private var dockHeight: CGFloat = 54
    @State private var showApps = false
    @State private var pickerSelection: MufflyLink?
    @State private var currentExperience: String?
    @State private var store = ShellStore()
    private var catalog: ShellCatalog { store.catalog(for: account.userID) }
    @State private var showAccount = false
    @State private var pending: MufflyLink?
    @State private var deferred: MufflyLink?
    @State private var lastWork: [Module: Screen] = [:]
    @State private var bookManagementOpened = false
    private struct BrowserPage: Identifiable { let id = UUID(); let url: URL }
    @State private var browser: BrowserPage?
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

    private var workspace: some View {
        VStack(spacing: 0) {
            ZStack {
                // Keep live pages mounted while switching, including forms, scroll and playback.
                if let owner = account.userID {
                    ForEach(Module.allCases, id: \.self) { app in
                        if let page = pages[app] {
                            WebModule(account: account, owner: owner, path: page.path,
                                      visible: screen == .work(app), openExternal: openBrowser)
                                .id(page.id)
                                .visible(screen == .work(app))
                        }
                    }
                    .id(owner)
                    if bookManagementOpened {
                        WebModule(account: account, owner: owner, path: "/audiobooks/?manage=1",
                                  visible: screen == .bookManagement, openExternal: openBrowser)
                            .id(owner)
                            .visible(screen == .bookManagement)
                    }
                }
                if let practice {
                    PracticeView(store: practice) { center(.habits) }.visible(screen == .practice)
                }
                if let listener {
                    ListeningView(player: listener, presented: screen == .work(.books) &&
                                  !showApps && !showAccount && browser == nil && !replayingIntro)
                        .visible(screen == .work(.books))
                }
                if cameraOpened {
                    CameraImportView(model: camera, command: $photoCommand, presented: screen == .work(.photos) &&
                                     !showApps && !showAccount && browser == nil && !replayingIntro)
                        .visible(screen == .work(.photos))
                }
                foreground
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            deferredBanner
            nowPlayingBar
        }
    }

    var body: some View {
        GeometryReader { viewport in
            // A floating keyboard doesn't consume the bottom safe area. Keep
            // the dock above short hardware-keyboard accessory bars as well.
            let covered = viewport.safeAreaInsets.bottom > 100
            workspace
                .padding(.bottom, covered ? 0 : dockHeight)
                .overlay {
                    VStack(spacing: 0) {
                        Divider()
                        dock
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.keyboard, edges: covered ? .bottom : [])
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)
                }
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
        .sheet(isPresented: $showApps, onDismiss: {
            let selection = pickerSelection
            pickerSelection = nil
            if let selection { navigate(selection) }
        }) { picker }
        .sheet(isPresented: $showAccount, onDismiss: {
            let afterSignIn = pending
            pending = nil
            if let afterSignIn, account.userID != nil || !afterSignIn.needsAccount {
                navigate(afterSignIn)
            }
        }) { PhotoAccountView(account: account) }
        .sheet(item: $browser, onDismiss: { followLink() }) { page in
            ExternalBrowser(url: page.url).ignoresSafeArea()
        }
        .alert("Couldn’t open Dot", isPresented: $dotFailed) {
            Button("Edit profile") { web(.account, "/profile") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check your connection and your private Dot link in Account → Edit profile.")
        }
        .environment(store)
        .onChange(of: incoming, initial: true) { followLink() }
        .onChange(of: replayingIntro) { if !replayingIntro { followLink() } }
        .onChange(of: screen) {
            PushDevice.shared.cancelPendingTap()
            navigationVersion += 1
            if !screen.isHome { pairedRevision = nil }
            switch screen {
            case .experience(let id): currentExperience = id
            case .home, .standardHome, .commands(.account), .work(.account): break
            default: currentExperience = nil
            }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        .onChange(of: phase == .active ? PushDevice.shared.pendingTap?.id : nil, initial: true) {
            resumeNotification()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            resumeNotification()
        }
        .onChange(of: phase == .active ? PushDevice.shared.destination : nil, initial: true) {
            guard phase == .active, let destination = PushDevice.shared.destination else { return }
            PushDevice.shared.destination = nil
            guard destination.owner == account.userID else { return }
            if let notice = destination.notice {
                Task { await store.read(notice, account: account, owner: destination.owner) }
            }
            accept(destination.link)
        }
        .task(id: phase) {
            if phase == .active {
                PhotoBackground.endGrace()
                account.restoreIfUnlocked()
                await PushDevice.shared.connect(account)
                await camera.resumeSaved()
            } else if phase == .background && camera.isRunning && camera.progress.safeToUnplug {
                PhotoBackground.continueBriefly()
            }
        }
        .onChange(of: account.userID) {
            wake.discardIfOwnerChanged(to: account.userID)
            pairedRevision = nil
            if screen == .standardHome { screen = .home }
            currentExperience = nil
            pickerSelection = nil
            deferred = nil
            if case .experience = screen { screen = .home }
            if account.userID == nil {
                store.reset()
                dotFailed = false
                PushDevice.shared.stop()
            } else { Task { await PushDevice.shared.connect(account) } }
            practice = nil
            lastWork.removeAll()
            bookManagementOpened = false
            if screen == .practice { center(.habits) }
            if screen == .bookManagement { center(.books) }
            listening.discardInactive()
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
            guard phase == .active, let shelf = listening.library(account) else { return }
            while !Task.isCancelled && shelf.api.active {
                await shelf.refresh(periodic: true)
                if !Task.isCancelled { shelf.startBulk() }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: account.userID) {
            guard let owner = account.userID else { return }
            await camera.resumeSaved()
            guard account.userID == owner else { return }
            let saved = practice ?? PracticeStore(api: AccountAPI(account: account, owner: owner))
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

    private var visibleApp: ShellCatalog.Entry? {
        switch screen {
        case .home: catalog.screen(catalog.home)
        case .experience(let id): catalog.screen(id)
        default: nil
        }
    }

    private var showingExperience: Bool {
        visibleApp != nil && phase == .active && !showAccount && browser == nil && !replayingIntro
    }

    private var interactive: Bool { showingExperience && !showApps }

    // Retain both sides of a Home switch only after visiting them. Replacing
    // the publication, leaving Home or changing accounts drops the hidden page.
    private var foreground: some View {
        let paired = screen.pairedHome(in: catalog, revision: pairedRevision)
        return ZStack {
            if let owner = account.userID, let app = visibleApp ?? paired {
                WebModule(account: account, owner: owner, path: app.path, visible: interactive,
                          openExternal: openBrowser, experience: .init(app: app, behindApps: showingExperience && showApps, current: {
                    interactive && account.userID == owner && visibleApp?.id == app.id && visibleApp?.revision == app.revision
                }, open: accept, refresh: { Task { await store.refresh(account) } }))
                .id(owner.uuidString + ":" + app.id + ":" + app.revision)
                .visible(visibleApp != nil)
            }
            if visibleApp == nil || paired != nil {
                switch screen {
                case .home where !store.ready(for: account.userID):
                    VStack(spacing: 16) {
                        ProgressView("Checking apps…")
                        Button("Standard Home") { screen = .standardHome }
                    }
                case .home, .standardHome: commands(nil).visible(visibleApp == nil)
                case .experience:
                    if store.loading { ProgressView("Opening app…") }
                    else {
                        ContentUnavailableView {
                            Label(store.failed ? "Couldn’t refresh apps" : "App unavailable", systemImage: "square.grid.2x2")
                        } description: {
                            Text("Your other tools are available in Apps.")
                        } actions: {
                            Button("Retry") { Task { await store.refresh(account) } }
                            Button("Open apps") { navigate(.apps) }
                        }
                    }
                case .commands(.lighting): LightingView(owner: account.userID).id(account.userID)
                case .commands(let app): commands(app)
                case .work, .practice, .bookManagement: EmptyView()
                }
            }
        }
        .task(id: phase == .active ? account.userID : nil) {
            guard phase == .active, let owner = account.userID else { return }
            await ShellUpdates(owner: owner).watch(account) {
                async let directory: Void = store.refresh(account)
                if camera.videos?.store.owner == owner { camera.videos?.refresh() }
                if camera.reviewsPending || camera.suggestions.contains(where: { $0.directed && $0.pending == nil }) {
                    await camera.syncReviews(pull: true)
                }
                await directory
            }
        }
        .onChange(of: screen) {
            switch screen {
            case .home, .experience: Task { await store.refresh(account) }
            default: break
            }
        }
        .task(id: nextNotice) {
            guard let nextNotice else { return }
            try? await Task.sleep(for: .seconds(max(0, nextNotice.timeIntervalSinceNow)))
            if !Task.isCancelled { store.now = .now }
        }
    }

    private var nextNotice: Date? {
        catalog.notifications.first { $0.at > store.now }?.at
    }

    @ViewBuilder private var deferredBanner: some View {
        if let deferred {
            Divider()
            HStack {
                Button("Open requested " + deferred.label, systemImage: "arrow.forward.circle") {
                    self.deferred = nil
                    navigate(deferred)
                }
                Spacer()
                Button("Dismiss", systemImage: "xmark") { self.deferred = nil }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
            }.font(.subheadline).padding(.horizontal).padding(.vertical, 8)
        }
    }

    @ViewBuilder private var nowPlayingBar: some View {
        if let listener, let book = listener.book, screen != .work(.books), screen != .commands(.books) {
            Divider()
            HStack {
                Button {
                    listener.browsing = false
                    enterWork(.books)
                } label: {
                    Label(book.title, systemImage: "headphones").lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(listener.wantsPlayback ? "Pause" : "Resume",
                       systemImage: listener.wantsPlayback ? "pause.fill" : "play.fill") {
                    if listener.wantsPlayback { listener.pause() } else { listener.play() }
                }.labelStyle(.iconOnly)
            }.font(.subheadline).padding(.horizontal).padding(.vertical, 8)
        }
    }

    private func commands(_ app: Module?) -> some View {
        NavigationStack {
            List {
                if account.userID == nil && app != .alarm {
                    Section {
                        row("Sign in", "person.crop.circle", .blue) { showAccount = true }
                    }
                }
                if let app {
                    if let title = lastWork[app]?.resumeTitle(practiceFinished: practice?.state.round?.finished == true) {
                        Section { row(title, "arrow.uturn.forward", app.color) { openModule(app) } }
                    }
                    moduleCommands(app)
                } else {
                    home
                }
                if unavailable, app != nil, app != .alarm, app != .account {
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
            .refreshable {
                if app == nil { await store.refresh(account) }
                await refresh()
            }
            .task(id: account.userID) { await refresh() }
            .onChange(of: phase) { if phase == .active { Task { await refresh() } } }
        }
        .id(app)
    }

    @MainActor private func refresh() async {
        guard let owner = account.userID else { return }
        let updated = try? await CommandData.load(account: account, owner: owner)
        guard !Task.isCancelled, owner == account.userID else { return }
        unavailable = updated?.complete != true
        if let updated { data = updated.fillingMissing(from: data) }
    }

    @ViewBuilder private var home: some View {
        if let owner = account.userID {
            DailyHomePanel(account: account, owner: owner, visible: visibleApp == nil,
                           open: openDailyAction, openPractice: study,
                           openTask: { web(.tasks, "/tasks/?edit=" + $0.uuidString.lowercased()) },
                           openTasks: { openModule(.tasks) })
                .id(owner)
        }
        let primary = catalog.primary
        let showAlarm = primary.contains { $0.module == .alarm }
        let showReview = !camera.suggestions.isEmpty && catalog.showsShortcut(.photos)
        if showAlarm || showReview {
            Section {
                if showAlarm { WakeHomeRow { center(.alarm) } }
                if showReview {
                    row("Review suggestions", "photo.stack", .orange, "\(camera.suggestions.count)") { photos(.review) }
                }
            }
        }
        let apps = primary.filter { $0.module != .alarm }
        if !apps.isEmpty {
            Section("Apps") {
                ForEach(apps) { item in
                    let detail = item.module == .photos && !camera.activity.events.isEmpty ? camera.title : nil
                    row(item.title, item.icon, item.color, item.badge > 0 ? String(item.badge) : detail) {
                        navigate(item.link)
                    }
                }
            }
        }
    }

    private func openDailyAction(_ action: DailyHomeData.Action) {
        let path: String
        switch action.kind {
        case "task": path = "/tasks/?edit=" + action.target
        case "practice": path = "/recall/?set=" + action.target
        case "site": path = "/sites/" + action.target
        case "book": path = "/audiobooks/?book=" + action.target
        default: return
        }
        if let url = URL(string: "https://" + ModuleSite.host + path), let link = MufflyLink(url) {
            navigate(link)
        }
    }

    private var guidedRound: CommandData.Practice.Round? { data.practice?.rounds.first { !$0.independent } }
    private var practiceDetail: String? {
        if let round = guidedRound { return "\(round.answered) / \(round.total)" }
        if data.practice?.completedToday == true { return "Done today" }
        return nil
    }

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
                row(guidedRound == nil ? "Practice now" : "Resume daily practice", "play.fill", .green, practiceDetail) {
                    study(guidedRound?.id)
                }
                row("Study library", "books.vertical", .green) { web(app, "/recall/") }
                row("Browse cards", "rectangle.stack", .green) { web(app, "/recall/?view=browse") }
            }
            if let rounds = data.practice?.rounds.filter({ $0.independent }), !rounds.isEmpty {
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
                if account.userID != nil && camera.input != .sample {
                    BatchNoteField(text: Binding(get: { camera.nextFocus }, set: camera.setNextFocus))
                }
                row("Camera import", "camera", .orange, camera.activity.events.isEmpty ? nil : camera.title) { photos() }
                if account.userID != nil && camera.input != .sample {
                    row("Choose iPhone photos", "photo.on.rectangle", .orange) { photos(.phone) }
                    row("Reprocess photos", "arrow.clockwise", .orange) { photos(.reprocess) }
                    row("Video clips", "film", .orange) { photos(.videos) }
                }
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
                    guard shelf.api.active, let player = listening.listen(account) else { return }
                    player.resume(book)
                    enterWork(.books)
                }
            }
            Section {
                if let listener, let book = listener.book {
                    HStack {
                        Button("Now Playing · " + book.title) { listener.browsing = false; enterWork(.books) }
                        Spacer()
                        Button(listener.wantsPlayback ? "Pause" : "Resume") {
                            if listener.wantsPlayback { listener.pause() } else { listener.play() }
                        }
                    }.buttonStyle(.borderless)
                }
                if let shelf = offlineShelf { OfflineAudio(shelf: shelf) }
                row("Book library", app.icon, app.color, data.books.map { "\($0.count)" }) { listen() }
                row("Add or share a book", "person.badge.plus", app.color) { manageBooks() }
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
            WakePanel(owner: account.userID, session: wake).id(account.userID)
        case .nounly:
            Section { row("Practice nouns", app.icon, app.color) { nounly() } }
        case .lighting:
            EmptyView() // Lighting owns its navigation and connection lifecycle.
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
            Section {
                PermissionsLink(account: account)
            }
            if let email = account.email {
                Section(email) {
                    row("Edit profile", "person.crop.circle", .blue) { web(app, "/profile") }
                    row("Sharing", "person.2", .blue) { web(app, "/settings/sharing") }
                    row("Sign out", "rectangle.portrait.and.arrow.right", .secondary) { showAccount = true }
                        .disabled(importing)
                }
            }
        }
    }

    private func row(_ title: String, _ icon: String, _ color: Color, _ detail: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button {
            PushDevice.shared.cancelPendingTap()
            action()
        } label: {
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

    private func enterWork(_ app: Module) {
        if app != .account { current = app }
        screen = .work(app)
        lastWork[app] = screen
    }

    // The launcher has the same meaning for a new and an already-used module:
    // open its useful working surface, retaining an existing draft or native view.
    private func openModule(_ app: Module) {
        guard account.userID != nil || !MufflyLink.module(app).needsAccount else {
            navigate(.module(app))
            return
        }
        if let saved = lastWork[app] {
            if saved == .practice, practice?.state.round?.finished == true {
                lastWork.removeValue(forKey: app)
                center(app)
                return
            }
            if app != .account { current = app }
            screen = saved
            return
        }
        switch app {
        case .tasks: web(.tasks, "/tasks/")
        case .habits, .alarm, .lighting, .account: center(app)
        case .photos: photos()
        case .books: listen()
        case .nounly: nounly()
        case .sites: web(.sites, "/sites/")
        }
    }

    private func resumeNotification() {
        guard phase == .active, let id = PushDevice.shared.pendingTap?.id else { return }
        Task { await PushDevice.shared.resolvePendingTap(id) }
    }

    private func followLink() {
        guard let link = incoming else { return }
        incoming = nil
        accept(link)
    }

    private func accept(_ link: MufflyLink) {
        PushDevice.shared.cancelPendingTap()
        deferred = nil
        if showAccount {
            // The latest requested route may replace a sign-in intent. When an
            // already-signed-in user is editing settings, offer a deliberate jump.
            if account.userID == nil || pending != nil { pending = link }
            else { deferred = link }
            return
        }
        if replayingIntro || browser != nil || camera.presentingUI ||
            (screen == .work(.books) && listener?.proposed != nil) {
            deferred = link
            return
        }
        if showApps || pickerSelection != nil {
            // Don't try to present another sheet while the picker is dismissing.
            pickerSelection = nil
            showApps = false
            deferred = link
            return
        }
        navigate(link)
    }

    private func navigate(_ link: MufflyLink) {
        PushDevice.shared.cancelPendingTap()
        if account.userID == nil && link.needsAccount {
            pending = link
            showAccount = true
            return
        }
        switch link {
        case .home:
            if screen == .home { Task { await store.refresh(account) } }
            screen = .home
        case .experience(let id):
            if screen == .experience(id) { Task { await store.refresh(account) } }
            screen = .experience(id)
        case .apps: showApps = true
        case .module(let app): openModule(app)
        case .web(let app, let path): web(app, path)
        case .nounly: nounly()
        case .practice(let id): study(id)
        case .book(let slug): listen(slug)
        case .bookManagement: manageBooks()
        case .photos(let destination):
            switch destination {
            case .main: openModule(.photos)
            case .review: photos(.review)
            case .activity: photos(.activity)
            }
        case .dot: openDot()
        case .browser(let url): openBrowser(url)
        }
    }

    private func openBrowser(_ url: URL) {
        PushDevice.shared.cancelPendingTap()
        browser = BrowserPage(url: url)
    }

    private func openDot() {
        guard let owner = account.userID, !openingDot else { return }
        openingDot = true
        let requestedVersion = navigationVersion
        Task {
            defer { openingDot = false }
            do {
                let destination = try await CommandData.dotLink(account: account, owner: owner)
                guard account.userID == owner else { return }
                guard navigationVersion == requestedVersion, !showAccount, !showApps, !camera.presentingUI else {
                    deferred = .dot
                    return
                }
                guard let destination else {
                    web(.account, "/profile")
                    return
                }
                openURL(destination) { opened in
                    if !opened && owner == account.userID { dotFailed = true }
                }
            } catch {
                if owner == account.userID, navigationVersion == requestedVersion { dotFailed = true }
            }
        }
    }

    private func web(_ app: Module, _ path: String) {
        guard account.userID != nil else {
            pending = .web(app, path)
            showAccount = true
            return
        }
        // An explicit link may repeat the original path after navigation inside the page.
        // Ordinary app switches resume lastWork without replacing the page.
        pages[app] = Page(path: path)
        enterWork(app)
    }

    private func nounly() {
        current = .nounly
        if pages[.nounly] != nil { enterWork(.nounly) }
        else { web(.nounly, "/nounly/") }
    }

    private func study(_ id: UUID? = nil) {
        guard let owner = account.userID else { navigate(.practice(id)); return }
        let session = practice ?? PracticeStore(api: AccountAPI(account: account, owner: owner))
        let selected = id?.uuidString.lowercased()
        let resuming = selected != nil && selected == session.state.round?.id && session.state.round?.finished == false
        if (session.busy || session.sending) && !resuming {
            deferred = .practice(id)
            return
        }
        practice = session
        current = .habits
        screen = .practice
        lastWork[.habits] = screen
        // Resuming the current set should not fetch over a locally-revealed card.
        if resuming {
            if !session.state.pending.isEmpty || !session.state.feedback.isEmpty { Task { await session.sync() } }
            return
        }
        Task { await session.open(selected, new: id == nil) }
    }

    private func listen(_ slug: String? = nil) {
        guard let player = listening.listen(account) else {
            navigate(slug.map(MufflyLink.book) ?? .module(.books))
            return
        }
        enterWork(.books)
        if let slug { player.select(slug) } else { player.browsing = true }
    }

    private func manageBooks() {
        guard account.userID != nil else { navigate(.bookManagement); return }
        bookManagementOpened = true
        current = .books
        screen = .bookManagement
    }

    private func photos(_ action: CameraImportView.Command? = nil, sample: Bool = false) {
        if account.userID == nil, !sample, case .review? = action {
            navigate(.photos(.review))
            return
        }
        cameraOpened = true
        if sample { camera.start(.sample) }
        photoCommand = action
        enterWork(.photos)
    }

    private func moduleTab(_ app: Module) -> some View {
        let working = screen.commandModule == app
        // Name the existing second-tap action without moving the other dock buttons.
        return tab(working ? "Commands" : app.rawValue, app.icon, working || screen == .commands(app)) {
            if working || app == .account { center(app) }
            else { openModule(app) }
        }
        .accessibilityLabel(working ? "Commands for \(app.rawValue)" : app.rawValue)
    }

    private var dock: some View {
        HStack(spacing: 0) {
            moduleTab(.account)
            if let app = screen.commandModule, app != .account {
                moduleTab(app)
            } else if let app = catalog.screen(currentExperience), app.tier != .link {
                tab(app.title, app.icon, screen == .experience(app.id)) { navigate(app.link) }
            } else if catalog.showsShortcut(current) {
                moduleTab(current)
            }
            tab("Dot", openingDot ? "hourglass" : "bubble.left", false) { navigate(.dot) }
                .disabled(openingDot)
            tab("Apps", "square.grid.2x2", showApps, badge: catalog.badge(at: store.now)) { showApps = true }
            tab("Home", "house", screen.isHome) {
                if screen.isHome { pairedRevision = catalog.screen(catalog.home)?.revision }
                if screen.homeTap(in: catalog) == .standardHome { screen = .standardHome }
                else { navigate(.home) }
            }
            .accessibilityHint(screen.isHome && catalog.screen(catalog.home) != nil
                               ? (screen == .home ? "Show Standard Home" : "Show your published Home") : "")
        }
        .background(.bar)
    }

    private func tab(_ title: String, _ icon: String, _ selected: Bool, badge: Int = 0, action: @escaping () -> Void) -> some View {
        Button {
            PushDevice.shared.cancelPendingTap()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3).overlay(alignment: .topTrailing) {
                    if badge > 0 { AppBadge(count: badge) }
                }
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var picker: some View {
        ShellLauncher(account: account, catalog: catalog, now: store.now, failed: store.failed, refresh: {
            await store.refresh(account)
        }, select: { link in
            PushDevice.shared.cancelPendingTap()
            pickerSelection = link
            showApps = false
        }, standard: {
            if screen == .home { pairedRevision = visibleApp?.revision }
            screen = .standardHome
            showApps = false
        }, read: { id in
            PushDevice.shared.cancelPendingTap()
            guard let owner = account.userID else { return }
            Task { await store.read(id, account: account, owner: owner) }
        })
    }
}

private struct ExternalBrowser: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let finish: () -> Void
        init(finish: @escaping () -> Void) { self.finish = finish }
        nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            Task { @MainActor [weak self] in self?.finish() }
        }
    }
}

private extension View {
    func visible(_ shown: Bool) -> some View {
        opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
    }
}

#Preview { MufflyShell(incoming: .constant(nil)) }
