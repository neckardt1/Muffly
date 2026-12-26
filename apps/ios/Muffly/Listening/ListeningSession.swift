import Foundation
import Observation

/// Both scenes use one account's downloads, transport and remote command targets.
/// CarPlay can start before SwiftUI has ever mounted the phone's player.
@MainActor @Observable
final class ListeningSession {
    static let shared = ListeningSession()
    private(set) var shelf: BookShelf?
    private(set) var player: ListeningPlayer?
    private var clock: Task<Void, Never>?
    private var sync: Task<Void, Never>?

    func discardInactive() {
        guard let shelf, !shelf.api.active else { return }
        clock?.cancel()
        sync?.cancel()
        player?.close()
        shelf.stopBulk()
        player = nil
        self.shelf = nil
    }

    func library(_ account: PhotoAccount) -> BookShelf? {
        discardInactive()
        guard let owner = account.userID else { return nil }
        if let shelf { return shelf.api.account === account ? shelf : nil }
        let shelf = BookShelf(api: AccountAPI(account: account, owner: owner))
        self.shelf = shelf
        return shelf
    }

    func listen(_ account: PhotoAccount) -> ListeningPlayer? {
        guard let shelf = library(account) else { return nil }
        if let player { return player }
        let player = ListeningPlayer(shelf: shelf)
        self.player = player
        clock = Task { [weak self] in
            while !Task.isCancelled && shelf.api.active {
                player.tick()
                try? await Task.sleep(for: .seconds(1))
            }
            // A token can expire after the last display disconnects.
            if !Task.isCancelled { self?.discardInactive() }
        }
        sync = Task {
            while !Task.isCancelled && shelf.api.active {
                player.openSelection()
                if let book = player.book { await shelf.sync(book) }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        return player
    }
}
