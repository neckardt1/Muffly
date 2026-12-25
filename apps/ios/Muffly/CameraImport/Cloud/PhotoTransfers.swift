import Foundation

/// iOS owns the file uploads. SQLite plus photo_status, not an in-memory
/// completion handler, is the source of truth after a process restart.
@MainActor
final class PhotoTransfers: NSObject, URLSessionDataDelegate {
    static let shared = PhotoTransfers()
    static let identifier = "com.neckardt.Muffly.photo-uploads"
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    private var finish: (() -> Void)?
    private var pending = [Int: CheckedContinuation<(Data, URLResponse), Error>]()
    private var bodies = [Int: Data]()

    func reconnect(completion: @escaping () -> Void) {
        finish = completion
        _ = session
    }

    /// Rejoin a previous process's uploads before querying missing slots.
    func settle(owner: UUID) async throws {
        let prefix = PhotoProject.url.appending(path: "storage/v1/object/photos/\(owner.uuidString.lowercased())/").absoluteString
        while true {
            let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
                session.getAllTasks { continuation.resume(returning: $0) }
            }
            let previous = tasks.filter { $0.originalRequest?.url?.absoluteString.hasPrefix(prefix) == true }
            if Task.isCancelled {
                previous.forEach { $0.cancel() }
                throw CancellationError()
            }
            guard !previous.isEmpty else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func upload(_ request: URLRequest, file: URL, queued: @MainActor () -> Void) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let task = session.uploadTask(with: request, fromFile: file)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[task.taskIdentifier] = continuation
                task.resume()
                queued()
            }
        } onCancel: {
            task.cancel()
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
            guard let completion = pending.removeValue(forKey: task.taskIdentifier) else { return }
            let data = bodies.removeValue(forKey: task.taskIdentifier) ?? Data()
            if let error { completion.resume(throwing: error) }
            else if let response = task.response, response.url == task.originalRequest?.url {
                completion.resume(returning: (data, response))
            } else { completion.resume(throwing: PhotoServiceError.invalidResponse) }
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
