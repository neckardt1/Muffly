import Foundation
import Observation

protocol VideoProcessing: Sendable {
    func prepare(_ source: URL, sheet: URL, proxy: URL) async throws -> (ClipInfo, [Int])
    func trim(_ source: URL, info: ClipInfo, range: ClipRange, to output: URL) async throws
}

@MainActor @Observable
final class VideoInbox {
    let store: VideoStore
    private let media: any VideoProcessing
    private let active: @MainActor () -> Bool
    private let add: @MainActor (URL, Date?) async throws -> Void
    private let review: @MainActor (UUID, URL?, Bool) async throws -> VideoReply
    private(set) var batches = [VideoBatch]()
    private(set) var copying: UUID?
    private(set) var preparing: (batch: UUID, clip: Int)?
    private(set) var exporting: (batch: UUID, clip: Int)?
    private(set) var syncing = Set<UUID>()
    private(set) var networkErrors = [UUID: String]()
    var error: String?
    private var worker: Task<Void, Never>?
    private var transfers = [UUID: Task<Void, Never>]()
    private var refreshAgain = Set<UUID>()
    private var detached = false
    var current: Bool { !detached && active() }

    init(store: VideoStore, media: any VideoProcessing, active: @escaping @MainActor () -> Bool,
         add: @escaping @MainActor (URL, Date?) async throws -> Void,
         review: @escaping @MainActor (UUID, URL?, Bool) async throws -> VideoReply) throws {
        self.store = store
        self.media = media
        self.active = active
        self.add = add
        self.review = review
        batches = try store.load()
    }

    func detach() {
        detached = true
        worker?.cancel()
        for task in transfers.values { task.cancel() }
        batches = []
    }

    func batch(_ id: UUID) -> VideoBatch? { batches.first { $0.id == id } }

    // Re-read after every await. A hint can arrive while an export is finishing.
    private func change(_ id: UUID, _ update: (inout VideoBatch) throws -> Void) throws {
        guard current, let i = batches.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
        var next = batches[i]
        try update(&next)
        try store.commit(next)
        batches[i] = next
    }

    typealias Copy = @MainActor (_ index: Int, _ destination: URL) async throws -> Int64

    func importClips(source: VideoBatch.Source, names: [String], retry: (UUID, Int)? = nil, copy: Copy) async {
        guard current, copying == nil else { return }
        error = nil
        do {
            let selection: VideoBatch
            if let (id, n) = retry {
                guard let prior = batch(id), prior.source == source, prior.clips.indices.contains(n - 1),
                      prior.clips[n - 1].stage == .missing, names == [prior.clips[n - 1].name]
                else { throw VideoIssue.changed }
                selection = prior
            } else {
                selection = try VideoBatch(owner: store.owner, source: source, names: names)
                try store.commit(selection)
                batches.insert(selection, at: 0)
            }
            copying = selection.id
            defer { copying = nil }
            for index in names.indices {
                let slot = retry.map { $0.1 - 1 } ?? index
                let original = store.movie(selection.id, selection.clips[slot])
                try Task.checkCancellation()
                guard current else { return }
                let bytes = try await copy(index, original)
                guard bytes > 0, VideoStore.size(original) == bytes else { throw VideoIssue.incomplete }
                try change(selection.id) {
                    $0.clips[slot].bytes = bytes
                    $0.clips[slot].stage = .staged
                    $0.clips[slot].problem = nil
                }
            }
        } catch {
            if current { self.error = "Selection incomplete. " + error.localizedDescription }
        }
        resume()
    }

    func resume() {
        guard current else { return }
        for batch in batches where batch.review != .local && batch.reviewFinished { stopReview(batch.id) }
        refresh()
        guard worker == nil else { return }
        worker = Task {
            defer { worker = nil; preparing = nil }
            while current && !Task.isCancelled {
                guard let batch = batches.last(where: { group in
                    group.clips.contains { $0.stage == .staged && $0.problem == nil }
                }), let clip = batch.clips.first(where: { $0.stage == .staged && $0.problem == nil }) else { break }
                let id = batch.id, n = clip.id
                preparing = (id, n)
                do {
                    let proxy = store.proxy(id, n)
                    let (info, times) = try await media.prepare(store.movie(id, clip), sheet: store.sheet(id, n), proxy: proxy)
                    try Task.checkCancellation()
                    try change(id) {
                        $0.clips[n - 1].info = info
                        $0.clips[n - 1].stage = .ready
                        $0.clips[n - 1].samples = times
                        $0.clips[n - 1].proxyBytes = VideoStore.size(proxy)
                    }
                } catch {
                    guard current, !Task.isCancelled else { return }
                    do { try change(id) { $0.clips[n - 1].problem = error.localizedDescription } }
                    catch { self.error = error.localizedDescription; return }
                }
            }
            for batch in batches where batch.review == .local { prepareRequest(batch.id) }
        }
    }

    // Only a local draft follows changes to eligibility. Once queued, retries
    // must use the exact same packet even if a clip is decided in the meantime.
    private func prepareRequest(_ id: UUID) {
        guard let batch = batch(id), batch.review == .local else { return }
        if batch.packetIDs == batch.readyClips.map(\.id) && VideoStore.size(store.packet(id)) == batch.uploadBytes { return }
        do { try change(id) { try store.buildPacket(&$0) } }
        catch { self.error = "Review locally. Couldn’t prepare a preview request." }
    }

    func retryPreparation(_ id: UUID, _ n: Int) {
        guard let clip = batch(id)?.clips.first(where: { $0.id == n }), clip.stage == .staged else { return }
        do { try change(id) { $0.clips[n - 1].problem = nil }; resume() }
        catch { self.error = error.localizedDescription }
    }

    func canAsk(_ batch: VideoBatch) -> Bool {
        batch.canAsk && copying != batch.id && exporting?.batch != batch.id
    }

    func ask(_ id: UUID) {
        guard let batch = batch(id), canAsk(batch) else { return }
        do { try change(id) { $0.review = .queued }; refresh(only: id) }
        catch { self.error = error.localizedDescription }
    }

    func refresh(only target: UUID? = nil) {
        guard current else { return }
        for batch in batches where batch.needsSync && (target == nil || batch.id == target) {
            let id = batch.id
            guard transfers[id] == nil else { refreshAgain.insert(id); continue }
            syncing.insert(id)
            networkErrors[id] = nil
            transfers[id] = Task {
                defer {
                    transfers[id] = nil
                    syncing.remove(id)
                    if current && refreshAgain.remove(id) != nil { refresh(only: id) }
                }
                do {
                    let result = try await review(id, batch.review == .queued ? store.packet(id) : nil,
                                                  batch.review == .closing)
                    guard current, self.batch(id)?.review == batch.review else { return }
                    try change(id) { try $0.accept(result) }
                    try? FileManager.default.removeItem(at: store.packet(id))
                } catch {
                    if current { networkErrors[id] = "Review sync paused. Check the connection and retry." }
                }
            }
        }
    }

    func stopReview(_ id: UUID) {
        guard let batch = batch(id), [.queued, .waiting, .ready].contains(batch.review) else { return }
        do {
            try change(id) { $0.review = .closing; $0.hints = [] }
            transfers[id]?.cancel()
            refresh(only: id)
        } catch { self.error = error.localizedDescription }
    }

    func remember(_ id: UUID, clip n: Int, range: ClipRange) {
        guard current, let clip = batch(id)?.clips.first(where: { $0.id == n }),
              clip.stage == .ready, let info = clip.info, range.valid(for: info.duration),
              (clip.range ?? info.full) != range else { return }
        do { try change(id) { $0.clips[n - 1].range = range } }
        catch { self.error = error.localizedDescription }
    }

    func keep(_ id: UUID, clip n: Int, range: ClipRange) async {
        guard current, exporting == nil, let clip = batch(id)?.clips.first(where: { $0.id == n }),
              clip.stage == .ready, let info = clip.info, range.valid(for: info.duration) else { return }
        error = nil
        exporting = (id,n)
        defer { exporting = nil }
        let source = store.movie(id, clip)
        let export = store.folder(id).appendingPathComponent("keeper.mov")
        defer { try? FileManager.default.removeItem(at: export) }
        var added = false
        do {
            guard VideoStore.size(source) == clip.bytes else { throw VideoIssue.incomplete }
            try change(id) { $0.clips[n - 1].range = range }
            if range != info.full { try await media.trim(source, info: info, range: range, to: export) }
            try Task.checkCancellation()
            try change(id) { $0.clips[n - 1].stage = .writing }
            try await add(range == info.full ? source : export, info.created)
            added = true
            try finish(id, n, .saved)
        } catch {
            if !added {
                try? change(id) { $0.clips[n - 1].stage = .ready }
                prepareRequest(id)
            }
            if current { self.error = error.localizedDescription }
        }
    }

    func checkedPhotos(_ id: UUID, _ n: Int, present: Bool) {
        guard exporting == nil, batch(id)?.clips.first(where: { $0.id == n })?.stage == .writing else { return }
        do {
            if present { try finish(id, n, .verified) }
            else {
                try change(id) { $0.clips[n - 1].stage = .ready }
                prepareRequest(id)
            }
        } catch { self.error = error.localizedDescription }
    }

    func dismiss(_ id: UUID, _ n: Int) {
        guard let clip = batch(id)?.clips.first(where: { $0.id == n }),
              !clip.decided && clip.stage != .writing, copying != id,
              !(preparing?.batch == id && preparing?.clip == n),
              !(exporting?.batch == id && exporting?.clip == n) else { return }
        do { try finish(id, n, .dismissed) }
        catch { self.error = error.localizedDescription }
    }

    private func finish(_ id: UUID, _ n: Int, _ stage: VideoClip.Stage) throws {
        try change(id) {
            $0.clips[n - 1].stage = stage
            $0.hints.removeAll { $0.clip == n }
        }
        guard let batch = batch(id) else { return }
        for file in [store.movie(id, batch.clips[n - 1]), store.proxy(id, n), store.sheet(id, n)] {
            try? FileManager.default.removeItem(at: file)
        }
        if batch.review == .local { prepareRequest(id) }
        else if batch.reviewFinished { stopReview(id) }
    }

    func hide(_ id: UUID) {
        guard current, let batch = batch(id), batch.complete, [.closed,.local].contains(batch.review) else { return }
        do {
            try FileManager.default.removeItem(at: store.folder(id))
            batches.removeAll { $0.id == id }
        } catch { self.error = error.localizedDescription }
    }
}
