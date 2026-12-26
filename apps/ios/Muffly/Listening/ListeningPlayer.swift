import AVFoundation
import MediaPlayer
import Observation

@MainActor @Observable
final class ListeningPlayer {
    let shelf: BookShelf
    private let player = AVPlayer()
    private var targets: [(MPRemoteCommand, Any)] = []
    private var loadedIndex: Int?
    private var endObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var loading: Task<Void, Never>?
    private var lastCheckpoint = 0.0
    private var generation = 0
    private var ahead: Task<Void, Never>?
    private var bufferedUntil = 0.0
    private var bookmarkReady: Int?
    private var refreshOnPlay = true
    private var resumeAfterInterruption = false
    private(set) var slug: String?
    private(set) var position: Double = 0
    private(set) var index = 0 {
        didSet { shelf.priority = slug.map { ($0, index) } }
    }
    private(set) var playing = false
    private(set) var preparing = false
    private(set) var waitingForNarration = false
    var wantsPlayback: Bool { playing || preparing || waitingForNarration }
    var browsing = true
    var proposed: Book?
    private(set) var speed = 100
    private(set) var singleDuration = 0.0
    private(set) var undoPosition: Double?
    var error: String?
    var book: Book? { shelf.books.first { $0.slug == slug } }
    var duration: Double { book?.edition == nil ? singleDuration : book?.duration ?? 0 }
    var chapters: [ListeningChapter] {
        guard let book, duration > 0 else { return [] }
        return ListeningChapter.timeline(book.edition?.segments ?? [.init(title: book.title, seconds: duration, paths: [])])
    }
    var currentChapter: ListeningChapter? { chapters.last { $0.start <= position } }
    var moments: [ListeningLog.Moment] { shelf.logs[slug ?? ""]?.moments ?? [] }

    init(shelf: BookShelf) { self.shelf = shelf }

    private var selection: String?

    func select(_ id: String) {
        selection = nil
        proposed = nil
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
        selection = nil
        if wantsPlayback && book.slug != slug { proposed = book }
        else { open(book) }
    }

    func resume(_ book: Book) {
        open(book)
        if !wantsPlayback { play() }
    }

    func open(_ book: Book) {
        browsing = false
        selection = nil
        proposed = nil
        guard book.slug != slug else { return }
        close()
        slug = book.slug
        speed = shelf.speed(book)
        singleDuration = shelf.logs[book.slug]?.fileDuration ?? 0
        useBookmark(book)
        refreshOnPlay = true
        let key = generation
        Task {
            await shelf.sync(book)
            guard generation == key, slug == book.slug, refreshOnPlay, !wantsPlayback else { return }
            useBookmark(book)
        }
    }

    private func useBookmark(_ book: Book) {
        let latest = moments.first { $0.listener == shelf.api.owner }?.seconds ?? 0
        if abs(latest - position) > 0.5 { replaceItem(nil) }
        position = max(0, latest)
        index = book.locate(position)
        lastCheckpoint = position
    }

    func close() {
        selection = nil
        proposed = nil
        pause()
        generation += 1
        loading?.cancel()
        preparing = false
        replaceItem(nil)
        for (command, target) in targets { command.removeTarget(target) }
        if !targets.isEmpty {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        targets = []
        for observer in [interruptionObserver, routeObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        interruptionObserver = nil
        routeObserver = nil
        shelf.priority = nil
        slug = nil
        position = 0
        singleDuration = 0
        undoPosition = nil
        error = nil
    }

    func changeSpeed(_ delta: Int) {
        speed = min(300, max(50, speed + delta))
        if let book { shelf.choose(speed, for: book) }
        if playing { player.rate = Float(speed) / 100 }
        publish()
    }

    func play() {
        guard let book, !wantsPlayback else { return }
        resumeAfterInterruption = false
        error = nil
        // Don't automatically jump to a delayed bookmark after playback begins.
        // An explicit Continue gets a short opportunity to use another device's latest position.
        if refreshOnPlay && shelf.online {
            refreshOnPlay = false
            generation += 1
            let key = generation
            preparing = true
            let refresh = Task {
                await shelf.sync(book, fresh: true)
                if generation == key && !Task.isCancelled { bookmarkReady = key }
            }
            loading = Task {
                defer { refresh.cancel() }
                for _ in 0..<24 {
                    if bookmarkReady == key { break }
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled || generation != key { return }
                }
                guard generation == key, let current = self.book else { return }
                // A prior in-flight sync may have updated the shelf while our
                // refresh was queued. Take the newest known bookmark once,
                // at the deadline, before actual playback starts.
                useBookmark(current)
                preparing = false
                start(current, replayFinished: true)
            }
        } else {
            refreshOnPlay = false
            start(book, replayFinished: true)
        }
    }

    private func start(_ book: Book, replayFinished: Bool = false) {
        if book.atNarrationFrontier(position) {
            waitingForNarration = true
            publish()
            return
        }
        guard book.count > 0 else { return }
        if duration > 0 && position >= duration {
            if replayFinished { seek(0, autoplay: true) }
            return
        }
        let next = book.locate(position)
        if player.currentItem == nil || loadedIndex != next {
            prepare(book, at: position, autoplay: true)
        } else { startLoaded(book) }
    }

    private func startLoaded(_ book: Book) {
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
            if targets.isEmpty { installControls() }
            playing = true
            waitingForNarration = false
            preparing = false
            refreshOnPlay = false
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
        if playing { samplePosition(book); checkpoint() }
        if shelf.logs[book.slug]?.pending.isEmpty == false { Task { await shelf.sync(book) } }
    }

    private func stopCurrent() {
        ahead?.cancel()
        if playing {
            player.pause()
            flush()
            playing = false
            publish()
        }
    }

    func pause() {
        resumeAfterInterruption = false
        if wantsPlayback { refreshOnPlay = true }
        waitingForNarration = false
        if preparing { generation += 1; loading?.cancel(); preparing = false; replaceItem(nil) }
        stopCurrent()
        publish()
    }

    func catchUp(_ seconds: Double) {
        seek(seconds, catchUp: true)
    }

    func undoCatchUp() {
        guard let undoPosition else { return }
        seek(undoPosition)
    }

    func seek(_ seconds: Double, autoplay: Bool? = nil, catchUp: Bool = false) {
        guard let book, book.count > 0, seconds.isFinite else { return }
        let resume = autoplay ?? wantsPlayback
        let destination = max(0, min(seconds, duration > 0 ? duration : seconds))
        let next = book.locate(destination)
        // A failed offline seek/catch-up must not change the bookmark, even if a
        // different listener's latest position or the TOC is already known.
        guard shelf.online || shelf.cached(book, next) else {
            error = "This section isn’t saved offline. Your place is unchanged."
            return
        }
        let previous = position
        resumeAfterInterruption = false
        refreshOnPlay = false
        waitingForNarration = false
        if preparing { generation += 1; loading?.cancel(); preparing = false; replaceItem(nil) }
        stopCurrent()
        if destination >= duration && duration > 0 {
            replaceItem(nil)
            commitPosition(book, destination, next, previous: catchUp ? previous : nil)
            if resume && book.atNarrationFrontier(destination) { waitingForNarration = true }
            publish()
            return
        }
        prepare(book, at: destination, autoplay: resume, commitSeek: true,
                undo: catchUp ? previous : nil, keepPlayingOnFailure: resume)
    }

    private func commitPosition(_ book: Book, _ seconds: Double, _ next: Int, previous: Double?) {
        position = seconds
        index = next
        lastCheckpoint = seconds
        undoPosition = previous
        shelf.record(book, seconds: seconds, played: false)
    }

    private func prepare(_ book: Book, at seconds: Double, autoplay: Bool,
                         commitSeek: Bool = false, undo: Double? = nil, keepPlayingOnFailure: Bool = false) {
        generation += 1
        let key = generation
        let next = book.locate(seconds)
        preparing = true
        error = nil
        loading = Task {
            defer { if key == generation { preparing = false } }
            do {
                let previousItem = player.currentItem
                let item: AVPlayerItem
                let length: Double
                if let previousItem, next == loadedIndex, previousItem.duration.seconds.isFinite,
                   previousItem.duration.seconds > 0, previousItem.status != .failed {
                    item = previousItem
                    length = item.duration.seconds
                } else {
                    let url = try await shelf.download(book, next, urgent: true)
                    let asset = AVURLAsset(url: url)
                    length = try await asset.load(.duration).seconds
                    guard generation == key, shelf.api.active, self.book?.slug == book.slug else { return }
                    guard length.isFinite && length > 0 else { throw URLError(.cannotDecodeContentData) }
                    item = AVPlayerItem(asset: asset)
                    item.audioTimePitchAlgorithm = .timeDomain
                    replaceItem(item, index: next)
                }
                let local = min(length, max(0, seconds - book.start(next)))
                let reached = await player.seek(to: CMTime(seconds: local, preferredTimescale: 600),
                                                toleranceBefore: .zero, toleranceAfter: .zero)
                guard generation == key, shelf.api.active else { return }
                if !reached {
                    // A replacement can reset the former item's local playhead.
                    // Retain the old bookmark but fail paused, and reload on Play.
                    replaceItem(nil)
                    throw URLError(.cannotDecodeContentData)
                }
                if book.edition == nil { singleDuration = length; shelf.duration(length, for: book) }
                if commitSeek { commitPosition(book, book.start(next) + local, next, previous: undo) }
                else {
                    index = next
                    position = book.start(next) + local
                    lastCheckpoint = position
                }
                preparing = false
                if autoplay { startLoaded(book) }
                else { publish() }
            } catch {
                if generation == key {
                    preparing = false
                    if keepPlayingOnFailure && player.currentItem != nil { startLoaded(book) }
                    self.error = shelf.online ? "Audio unavailable. Check storage or connection and retry." :
                        "This section isn’t saved offline. Your place is unchanged."
                }
            }
        }
    }

    // Item-ended notification is the primary boundary transition, including
    // when the phone is locked. The tick is a fallback/checkpoint, not the
    // sole owner of transport state.
    private func replaceItem(_ item: AVPlayerItem?, index: Int? = nil) {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        loadedIndex = index
        player.replaceCurrentItem(with: item)
        if let item {
            let identity = ObjectIdentifier(item)
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.finishedItem(identity) }
            }
        }
    }

    private func finishedItem(_ identity: ObjectIdentifier) {
        guard let book, playing, let item = player.currentItem, ObjectIdentifier(item) == identity else { return }
        guard index < book.count else {
            playing = false
            refreshOnPlay = true
            ahead?.cancel()
            replaceItem(nil)
            publish()
            return
        }
        position = book.start(index) + (book.edition?.segments[index].seconds ?? singleDuration)
        checkpoint()
        playing = false
        ahead?.cancel()
        replaceItem(nil)
        if index + 1 < book.count { prepare(book, at: position, autoplay: true) }
        else {
            waitingForNarration = book.atNarrationFrontier(position)
            if shelf.logs[book.slug]?.pending.isEmpty == false { Task { await shelf.sync(book) } }
            publish()
        }
    }

    private func samplePosition(_ book: Book) {
        let time = player.currentTime().seconds
        if time.isFinite {
            let old = position
            position = min(duration, book.start(index) + time)
            if chapters.contains(where: { old < $0.start && $0.start <= position }) { publish() }
        }
    }

    // The account session keeps time across app switches and display changes.
    func tick() {
        guard let book else { if slug != nil { close() }; return }
        guard index < book.count || book.count == 0 else { close(); return }
        if waitingForNarration {
            if !book.atNarrationFrontier(position) {
                waitingForNarration = false
                if position < duration { start(book) }
                else { publish() }
            }
            return
        }
        guard book.count > 0, playing, !preparing, let item = player.currentItem else { return }
        samplePosition(book)
        if book.edition != nil && position + 7140 >= bufferedUntil { buffer(book) }
        if item.status == .failed {
            pause()
            replaceItem(nil)
            error = "Playback failed. Try again."
        } else if player.timeControlStatus == .paused && item.status == .readyToPlay {
            if player.currentTime().seconds >= item.duration.seconds - 0.15 {
                finishedItem(ObjectIdentifier(item))
            } else {
                // Unknown output interruption. Never resume through the speaker
                // just because the transport happened to stop.
                stopCurrent()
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

    private func interruption(began: Bool, mayResume: Bool) {
        if began {
            let shouldResume = wantsPlayback
            pause()
            resumeAfterInterruption = shouldResume
        } else if resumeAfterInterruption {
            resumeAfterInterruption = false
            if mayResume, let book {
                refreshOnPlay = false
                start(book)
            }
        }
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
        bind(commands.togglePlayPauseCommand) { p, _ in p.wantsPlayback ? p.pause() : p.play() }
        bind(commands.skipBackwardCommand) { p, _ in p.seek(p.position - 15) }
        bind(commands.skipForwardCommand) { p, _ in p.seek(p.position + 30) }
        bind(commands.changePlaybackPositionCommand) { p, seconds in if let seconds, let c = p.currentChapter { p.seek(min(c.end, c.start + seconds)) } }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let began = type == AVAudioSession.InterruptionType.began.rawValue
            let resume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            guard type != nil else { return }
            Task { @MainActor in self?.interruption(began: began, mayResume: resume) }
        }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.pause() }
            }
        }
    }
}
