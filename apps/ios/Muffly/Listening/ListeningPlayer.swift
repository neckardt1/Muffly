import AVFoundation
import MediaPlayer
import Observation

@MainActor @Observable
final class ListeningPlayer {
    let shelf: BookShelf
    private let player = AVPlayer()
    private var targets: [(MPRemoteCommand, Any)] = []
    private var loading: Task<Void, Never>?
    private var lastCheckpoint = 0.0
    private var generation = 0
    private var ahead: Task<Void, Never>?
    private var bufferedUntil = 0.0
    private(set) var slug: String?
    private(set) var position: Double = 0
    private(set) var index = 0 {
        didSet { shelf.priority = slug.map { ($0, index) } }
    }
    private(set) var playing = false
    private(set) var preparing = false
    var browsing = true
    var proposed: Book?
    private(set) var speed = 100
    private(set) var singleDuration = 0.0
    var error: String?
    var book: Book? { shelf.books.first { $0.slug == slug } }
    var duration: Double { book?.edition == nil ? singleDuration : book?.duration ?? 0 }
    var chapters: [ListeningChapter] {
        guard let book, duration > 0 else { return [] }
        return ListeningChapter.timeline(book.edition?.segments ?? [.init(title: book.title, seconds: duration, paths: [])])
    }
    var currentChapter: ListeningChapter? { chapters.last { $0.start <= position } }
    var moments: [ListeningLog.Moment] { shelf.logs[slug ?? ""]?.moments ?? [] }

    init(shelf: BookShelf) {
        self.shelf = shelf

    }

    private var selection: String?

    func select(_ id: String) {
        if let item = shelf.books.first(where: { $0.slug == id }) { browse(item); return }
        selection = id
        Task {
            await shelf.refresh()
            openSelection()
        }
    }

    func openSelection() {
        if let selection, let item = shelf.books.first(where: { $0.slug == selection }) { self.selection = nil; browse(item) }
    }

    func browse(_ book: Book) {
        if (playing || preparing) && book.slug != slug { proposed = book }
        else { open(book) }
    }

    func resume(_ book: Book) {
        open(book)
        if !playing && !preparing { play() }
    }

    func open(_ book: Book) {
        browsing = false
        selection = nil
        guard book.slug != slug else { return }
        close()
        slug = book.slug
        speed = shelf.speed(book)
        position = moments.first { $0.listener == shelf.api.owner }?.seconds ?? 0
        index = book.locate(position)
        lastCheckpoint = position
        Task {
            await shelf.sync(book)
            guard slug == book.slug, player.currentItem == nil, !preparing else { return }
            position = moments.first { $0.listener == shelf.api.owner }?.seconds ?? 0
            index = book.locate(position)
            lastCheckpoint = position
        }
    }

    func close() {
        selection = nil
        pause()
        generation += 1
        loading?.cancel()
        preparing = false
        player.replaceCurrentItem(with: nil)
        for (command, target) in targets { command.removeTarget(target) }
        if !targets.isEmpty {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        targets = []
        shelf.priority = nil
        slug = nil
        singleDuration = 0
        error = nil
    }

    func changeSpeed(_ delta: Int) {
        speed = min(300, max(50, speed + delta))
        if let book { shelf.choose(speed, for: book) }
        if playing { player.rate = Float(speed) / 100 }
        publish()
    }

    func play() {
        guard let book, book.count > 0 else { return }
        if duration > 0 && position >= duration { seek(0, autoplay: true); return }
        if player.currentItem == nil { prepare(book, autoplay: true); return }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
            if targets.isEmpty { installControls() }
            playing = true
            error = nil
            player.playImmediately(atRate: Float(speed) / 100)
            publish()
            buffer(book)
        } catch { self.error = "Audio output unavailable. Try Play again." }
    }

    private func buffer(_ book: Book) {
        guard book.edition != nil else { return }
        ahead?.cancel()
        bufferedUntil = position + 7200
        let files = book.files(from: position, to: bufferedUntil).dropFirst()
        ahead = Task { [shelf] in
            try? await shelf.save(book, files: files)
        }
    }

    func flush() {
        guard let book else { return }
        if playing { checkpoint() }
        if shelf.logs[book.slug]?.pending.isEmpty == false { Task { await shelf.sync(book) } }
    }

    func pause() {
        ahead?.cancel()
        if preparing { generation += 1; loading?.cancel(); preparing = false }
        guard playing else { return }
        player.pause()
        flush()
        playing = false
        publish()
    }

    func seek(_ seconds: Double, autoplay: Bool? = nil) {
        guard let book, book.count > 0, seconds.isFinite else { return }
        let resume = autoplay ?? playing
        pause()
        position = max(0, min(seconds, duration > 0 ? duration : seconds))
        lastCheckpoint = position
        shelf.record(book, seconds: position, played: false)
        let next = book.locate(position)
        if index != next { player.replaceCurrentItem(with: nil) }
        index = next
        if player.currentItem != nil {
            player.seek(to: CMTime(seconds: position - book.start(index), preferredTimescale: 600))
            if resume { play() }
        } else if resume { prepare(book, autoplay: true) }
        publish()
    }

    private func prepare(_ book: Book, autoplay: Bool) {
        generation += 1
        let key = generation
        preparing = true
        error = nil
        loading = Task {
            defer { if key == generation { preparing = false } }
            do {
                let url = try await shelf.download(book, index, urgent: true)
                let asset = AVURLAsset(url: url)
                let length = try await asset.load(.duration).seconds
                guard generation == key, shelf.api.active, self.book != nil else { return }
                guard length.isFinite && length > 0 else { throw URLError(.cannotDecodeContentData) }
                if book.edition == nil { singleDuration = length; shelf.duration(length, for: book) }
                let item = AVPlayerItem(asset: asset)
                item.audioTimePitchAlgorithm = .timeDomain
                player.replaceCurrentItem(with: item)
                let local = min(length, max(0, position - book.start(index)))
                await player.seek(to: CMTime(seconds: local, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                guard generation == key, shelf.api.active else { return }
                if autoplay { play() }
            } catch {
                if generation == key { self.error = "Audio unavailable. Check storage or connection and retry." }
            }
        }
    }

    // Called once a second while the native player is mounted. It stays mounted
    // across app switches. Seeking alone must never advance the generation target.
    func tick() {
        guard let book else { if slug != nil { close() }; return }
        guard index < book.count || book.count == 0 else { close(); return }
        guard book.count > 0, playing, !preparing, let item = player.currentItem else { return }
        let time = player.currentTime().seconds
        if time.isFinite {
            if book.edition != nil && position + 7140 >= bufferedUntil { buffer(book) }
            let old = position
            position = min(duration, book.start(index) + time)
            if chapters.contains(where: { old < $0.start && $0.start <= position }) { publish() }
        }
        if item.status == .failed {
            pause()
            player.replaceCurrentItem(with: nil)
            error = "Playback failed. Try again."
        } else if player.timeControlStatus == .paused && item.status == .readyToPlay {
            let finished = time >= item.duration.seconds - 0.15
            if finished { position = book.start(index) + (book.edition?.segments[index].seconds ?? singleDuration) }
            pause()
            if finished && index + 1 < book.count {
                index += 1
                player.replaceCurrentItem(with: nil)
                prepare(book, autoplay: true)
            }
        } else if position - lastCheckpoint >= 10 { checkpoint(); publish() }
    }

    private func checkpoint() {
        guard let book, position > lastCheckpoint else { return }
        shelf.record(book, seconds: position, played: position - lastCheckpoint >= 0.5)
        lastCheckpoint = position
    }

    private func publish() {
        guard let book, !targets.isEmpty else { return }
        let chapter = currentChapter
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: chapter?.heading ?? book.title,
            MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyPlaybackDuration: chapter?.length ?? duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position - (chapter?.start ?? 0),
            MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(speed) / 100 : 0
        ]
    }

    private func installControls() {
        let commands = MPRemoteCommandCenter.shared()
        commands.skipBackwardCommand.preferredIntervals = [15]
        commands.skipForwardCommand.preferredIntervals = [30]
        func bind(_ command: MPRemoteCommand, action: @escaping @MainActor (ListeningPlayer, Double?) -> Void) {
            let target = command.addTarget { [weak self] event in
                let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
                Task { @MainActor in
                    if let self, self.shelf.api.active { action(self, seconds) }
                }
                return .success
            }
            targets.append((command, target))
        }
        bind(commands.playCommand) { p, _ in p.play() }
        bind(commands.pauseCommand) { p, _ in p.pause() }
        bind(commands.togglePlayPauseCommand) { p, _ in p.playing ? p.pause() : p.play() }
        bind(commands.skipBackwardCommand) { p, _ in p.seek(p.position - 15) }
        bind(commands.skipForwardCommand) { p, _ in p.seek(p.position + 30) }
        bind(commands.changePlaybackPositionCommand) { p, seconds in if let seconds, let c = p.currentChapter { p.seek(min(c.end, c.start + seconds)) } }
    }
}
