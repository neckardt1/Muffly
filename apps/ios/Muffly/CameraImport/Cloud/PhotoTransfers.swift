import Foundation

/// iOS owns the file uploads. SQLite plus photo_status, not an in-memory
/// completion handler, is the source of truth after a process restart.
@MainActor
final class PhotoTransfers: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate {
    static let shared = PhotoTransfers()
    static let identifier = "com.neckardt.Muffly.photo-uploads"
    static let videoHeader = "X-Muffly-Video"
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        // Per-request policy defaults to Wi-Fi only. The session itself permits
        // cellular so an explicit opt-in can enable it for newly queued tasks.
        config.allowsCellularAccess = true
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    private var finish: (() -> Void)?
    private struct PendingUpload {
        let completion: CheckedContinuation<(Data, URLResponse), Error>
        let sent: @MainActor (Int64) -> Void
        var counted: Int64 = 0
    }
    private struct PendingDownload {
        let completion: CheckedContinuation<URLResponse, Error>
        let destination: URL
        let received: @MainActor (Int64) -> Void
        var fileError: Error?
        var counted: Int64 = 0
    }
    private var pending = [Int: PendingUpload]()
    private var downloads = [Int: PendingDownload]()
    private var bodies = [Int: Data]()

    func reconnect(completion: @escaping () -> Void) {
        finish = completion
        _ = session
    }

    /// Called once at launch, before new parts are staged. A suspended
    /// task keeps its file until its completion callback. Force-quit can
    /// leave files with no task, including an interrupted staging write.
    func reconcileRawParts() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: RawParts.scratch.path)) ?? []
        guard !files.isEmpty else { return }
        Task {
            let active = Set(await allTasks().compactMap(\.taskDescription))
            RawParts.discardUnused(files, active: active)
        }
    }

    private func allTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    /// Reconcile an exact transfer, never unrelated jobs in the account.
    /// If an earlier process already sent this object, return to photo_status
    /// before creating another request, even if its completion was lost.
    private func settle(_ request: URLRequest) async throws {
        var found = false
        while try await Self.waitForPrevious(await allTasks(), matching: request) {
            found = true
        }
        if found { throw PhotoServiceError.transferSettled }
    }

    static func waitForPrevious(_ tasks: [URLSessionTask], matching request: URLRequest) async throws -> Bool {
        let previous = tasks.filter {
            $0.originalRequest?.url == request.url && $0.originalRequest?.httpMethod == request.httpMethod &&
            $0.originalRequest?.value(forHTTPHeaderField: videoHeader) == request.value(forHTTPHeaderField: videoHeader)
        }
        do {
            try Task.checkCancellation()
            guard !previous.isEmpty else { return false }
            try await Task.sleep(for: .milliseconds(500))
            return true
        } catch {
            // Pause also owns the exact transfer reattached from a previous launch.
            previous.forEach { $0.cancel() }
            throw error
        }
    }

    func cancelVideos(owner: UUID) async {
        for task in await allTasks() {
            if let video = task.originalRequest?.value(forHTTPHeaderField: Self.videoHeader),
               video.hasPrefix(owner.uuidString.lowercased() + "/") { task.cancel() }
        }
    }

    func cancel(owner: UUID, onlyCellularEligible: Bool = false) async {
        let prefix = PhotoProject.url.appending(path: "storage/v1/object/photos/\(owner.uuidString.lowercased())/").absoluteString
        let downloadPrefix = PhotoProject.url.appending(path: "storage/v1/object/authenticated/photos/\(owner.uuidString.lowercased())/").absoluteString
        for task in await allTasks() {
            if onlyCellularEligible && task.originalRequest?.allowsCellularAccess != true { continue }
            if let video = task.originalRequest?.value(forHTTPHeaderField: Self.videoHeader),
               video.hasPrefix(owner.uuidString.lowercased() + "/") { task.cancel() }
            if let url = task.originalRequest?.url?.absoluteString,
               url.hasPrefix(prefix) || url.hasPrefix(downloadPrefix) { task.cancel() }
        }
    }

    func upload(_ request: URLRequest, file: URL, queued: @MainActor () -> Void,
                sent: @escaping @MainActor (Int64) -> Void) async throws -> (Data, URLResponse) {
        try await settle(request)
        try Task.checkCancellation()
        let task = session.uploadTask(with: request, fromFile: file)
        if file.deletingLastPathComponent().path == RawParts.scratch.path {
            task.taskDescription = file.lastPathComponent
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation may arrive between creating the suspended task
                // and registering its continuation.
                guard !Task.isCancelled else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[task.taskIdentifier] = PendingUpload(completion: continuation, sent: sent)
                task.resume()
                if Task.isCancelled { task.cancel() }
                else { queued() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func download(_ request: URLRequest, to destination: URL,
                  received: @escaping @MainActor (Int64) -> Void) async throws -> URLResponse {
        try await settle(request)
        try Task.checkCancellation()
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                downloads[task.taskIdentifier] = PendingDownload(completion: continuation,
                    destination: destination, received: received)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// A system-finished download may arrive during a cold launch with no
    /// continuation. Derive only the exact app-owned delivery file for the
    /// validated private owner/job path; never use server-provided file names.
    private func recoveredDelivery(_ task: URLSessionTask) -> URL? {
        guard let url = task.originalRequest?.url, task.originalRequest?.httpMethod == "GET" else { return nil }
        let parts = url.pathComponents
        guard parts.count >= 3, let name = parts.last, let format = PhotoResultFormat.result(name),
              let owner = UUID(uuidString: parts[parts.count - 3]),
              let job = UUID(uuidString: parts[parts.count - 2]) else { return nil }
        let ownerPart = owner.uuidString.lowercased()
        let jobPart = job.uuidString.lowercased()
        guard url == PhotoProject.url.appending(path: "storage/v1/object/authenticated/photos/\(ownerPart)/\(jobPart)/\(name)")
        else { return nil }
        let folder = URL.applicationSupportDirectory.appendingPathComponent("Photography").appendingPathComponent(ownerPart)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder.appendingPathComponent(jobPart + "-delivery." + format.rawValue)
    }

    private func countSent(_ taskID: Int, total: Int64) {
        guard var transfer = pending[taskID] else { return }
        let delta = max(0, total - transfer.counted)
        transfer.counted += delta
        pending[taskID] = transfer
        if delta > 0 { transfer.sent(delta) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                                totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        MainActor.assumeIsolated { countSent(task.taskIdentifier, total: totalBytesSent) }
    }

    private func countReceived(_ taskID: Int, total: Int64) {
        guard var transfer = downloads[taskID] else { return }
        let delta = max(0, total - transfer.counted)
        transfer.counted += delta
        downloads[taskID] = transfer
        if delta > 0 { transfer.received(delta) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated { countReceived(downloadTask.taskIdentifier, total: totalBytesWritten) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated {
            guard let response = downloadTask.response as? HTTPURLResponse,
                  (200...299).contains(response.statusCode), let url = response.url,
                  url == downloadTask.originalRequest?.url,
                  let format = PhotoResultFormat.result(url.lastPathComponent),
                  response.mimeType == format.mimeType else { return }
            let id = downloadTask.taskIdentifier
            guard let target = downloads[id]?.destination ?? recoveredDelivery(downloadTask) else { return }
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    _ = try FileManager.default.replaceItemAt(target, withItemAt: location)
                } else {
                    try FileManager.default.moveItem(at: location, to: target)
                }
            } catch {
                downloads[id]?.fileError = error
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest) async -> URLRequest? { nil }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            let id = dataTask.taskIdentifier
            if pending[id] != nil && (bodies[id]?.count ?? 0) < 4096 { bodies[id, default: Data()].append(data) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            let id = task.taskIdentifier
            countReceived(id, total: task.countOfBytesReceived)
            if let transfer = downloads.removeValue(forKey: id) {
                if let error = error ?? transfer.fileError { transfer.completion.resume(throwing: error) }
                else if let response = task.response, response.url == task.originalRequest?.url {
                    transfer.completion.resume(returning: response)
                } else { transfer.completion.resume(throwing: PhotoServiceError.invalidResponse) }
                return
            }
            countSent(id, total: task.countOfBytesSent)
            guard let transfer = pending.removeValue(forKey: id) else {
                // Background completion after a relaunch has no continuation.
                RawParts.discard(task.taskDescription)
                return
            }
            let data = bodies.removeValue(forKey: id) ?? Data()
            if let error { transfer.completion.resume(throwing: error) }
            else if let response = task.response, response.url == task.originalRequest?.url {
                transfer.completion.resume(returning: (data, response))
            } else { transfer.completion.resume(throwing: PhotoServiceError.invalidResponse) }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            let completion = finish
            finish = nil
            completion?()
        }
    }
}
