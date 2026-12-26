import CarPlay
import Observation
import UIKit

struct CarPlayLibrary: Equatable {
    struct Row: Equatable {
        let slug, title: String
        let detail: String?
        let enabled, playing: Bool
    }

    var recent: [Row] = []
    var library: [Row] = []

    @MainActor
    init(shelf: BookShelf, player: ListeningPlayer?, limit: Int) {
        guard shelf.api.active else { return }
        let current = player?.book
        var resume = shelf.recent
        if let current, player?.wantsPlayback == true { resume.insert(current, at: 0) }
        var seen = Set<String>()
        // Observe cache changes, but check the actual file at this listener's bookmark.
        if !shelf.online { _ = shelf.savedCounts }
        for book in resume + shelf.books where seen.insert(book.slug).inserted {
            let selected = current?.slug == book.slug
            let playing = selected && player?.playing == true
            let log = shelf.logs[book.slug]
            let bookmark = log?.moments.first { $0.listener == shelf.api.owner }?.seconds ?? 0
            let index = selected ? player?.index ?? 0 : book.locate(bookmark)
            let finished = book.duration > 0 && bookmark >= book.duration
            let caughtUp = book.count == 0 || book.atNarrationFrontier(bookmark)
            let missing = !shelf.online && !shelf.cached(book, finished ? 0 : index)
            let detail: String?
            if playing { detail = "Playing" }
            else if caughtUp { detail = book.count == 0 ? "Narration pending" : "Caught up" }
            else if missing { detail = "Unavailable offline" }
            else if selected && player?.error != nil { detail = "Couldn’t play · Try again" }
            else if !shelf.online { detail = "Saved offline" }
            else if finished { detail = "Play again" }
            else if bookmark > 0 { detail = "Resume" }
            else { detail = book.owner_id == shelf.api.owner ? nil : "Shared" }
            let row = Row(slug: book.slug, title: book.title, detail: detail,
                          enabled: playing || (!caughtUp && !missing), playing: playing)
            if recent.count < 3 && resume.contains(where: { $0.slug == book.slug }) { recent.append(row) }
            else { library.append(row) }
        }
        // On a short vehicle list, keep playable titles ahead of unavailable ones.
        let ordered = recent + library
        let visible = Set((ordered.filter(\.enabled) + ordered.filter { !$0.enabled }).prefix(limit).map(\.slug))
        recent.removeAll { !visible.contains($0.slug) }
        library.removeAll { !visible.contains($0.slug) }
    }
}

@MainActor
final class CarPlayScene: NSObject, CPTemplateApplicationSceneDelegate {
    private let session = ListeningSession.shared
    private var account: PhotoAccount { ImportModel.shared.account }
    private var controller: CPInterfaceController?
    private var list: CPListTemplate?
    private var shelf: BookShelf?
    private var displayed: CarPlayLibrary?
    private var pending: (slug: String, finish: () -> Void)?
    private var refresh: Task<Void, Never>?
    private var unlock: NSObjectProtocol?

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect controller: CPInterfaceController) {
        self.controller = controller
        let list = CPListTemplate(title: "Audiobooks", sections: [])
        self.list = list
        controller.setRootTemplate(list, animated: false, completion: nil)
        unlock = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let list = self.list else { return }
                self.account.restoreIfUnlocked()
                if self.account.userID == nil { list.emptyViewTitleVariants = ["Sign in required"] }
            }
        }
        account.restoreIfUnlocked()
        update()
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController controller: CPInterfaceController) {
        guard controller === self.controller else { return }
        if let unlock { NotificationCenter.default.removeObserver(unlock) }
        refresh?.cancel()
        // Before audio starts there is no route-change observer to catch an unplug.
        if let pending, let player = session.player, player.slug == pending.slug, player.preparing {
            player.pause()
        }
        session.player?.flush()
        self.controller = nil
        list = nil
        shelf = nil
        displayed = nil
        finishSelection()
    }

    func sceneDidEnterBackground(_ scene: UIScene) { session.player?.flush() }

    private func update() {
        guard let list else { return }
        let active = session.library(account)
        if shelf !== active {
            finishSelection()
            refresh?.cancel()
            shelf = active
            displayed = nil
            if let active {
                refresh = Task {
                    while !Task.isCancelled && active.api.active {
                        await active.refresh(periodic: true)
                        try? await Task.sleep(for: .seconds(30))
                    }
                }
            }
        }
        withObservationTracking {
            guard account.userID != nil, let active else {
                list.emptyViewTitleVariants = [UIApplication.shared.isProtectedDataAvailable ? "Sign in required" : "Account locked"]
                list.updateSections([])
                return
            }
            let player = session.player
            if active.books.isEmpty {
                let empty = active.message == nil ? "No audiobooks" : "Library unavailable"
                list.emptyViewTitleVariants = [active.refreshing ? "Loading audiobooks" : empty]
            }
            if player?.preparing != true || player?.slug != pending?.slug { finishSelection() }
            guard pending == nil else { return } // Leave the system selection spinner in place.
            let rows = CarPlayLibrary(shelf: active, player: player, limit: CPListTemplate.maximumItemCount)
            guard rows != displayed else { return }
            displayed = rows
            var groups = [("Continue", rows.recent), ("Library", rows.library)]
            if CPListTemplate.maximumSectionCount < 2 { groups = [("Library", rows.recent + rows.library)] }
            list.updateSections(groups.compactMap { title, rows in
                guard !rows.isEmpty else { return nil }
                let items = rows.map { row -> CPListItem in
                    let item = CPListItem(text: row.title, detailText: row.detail)
                    item.isPlaying = row.playing
                    item.isEnabled = row.enabled
                    item.handler = { [weak self, weak active] _, completion in
                        guard let self, let active, active === self.shelf, active.api.active, row.enabled,
                              let book = active.books.first(where: { $0.slug == row.slug }),
                              let player = self.session.listen(self.account) else { completion(); return }
                        self.finishSelection()
                        self.pending = (row.slug, completion)
                        player.resume(book)
                        if !player.preparing { self.finishSelection() }
                    }
                    return item
                }
                return CPListSection(items: items, header: title, sectionIndexTitle: nil)
            })
        } onChange: { [weak self, weak list] in
            Task { @MainActor in
                if let self, let list, self.list === list { self.update() }
            }
        }
        if session.player?.book == nil, controller?.topTemplate is CPNowPlayingTemplate {
            controller?.popToRootTemplate(animated: false, completion: nil)
        }
    }

    private func finishSelection() {
        guard let pending else { return }
        self.pending = nil
        pending.finish()
        guard let player = session.player, player.shelf.api.active,
              player.book?.slug == pending.slug, player.playing,
              let controller, controller.topTemplate === list else { return }
        controller.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }
}
