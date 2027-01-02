#if DEBUG
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// One serial delegate queue per intercepted request. Cap actual bytes as they
/// arrive, including when Content-Length is missing or smaller than the body.
final class RetainedReply: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let mime: String
    private var accepted = false
    private var data = Data()
    private var failure: PhotoServiceError?
    private var continuation: CheckedContinuation<Data, Error>?

    private init(limit: Int, mime: String) {
        self.limit = limit
        self.mime = mime
    }

    static func read(_ request: URLRequest, using configuration: URLSessionConfiguration,
                     limit: Int, mime: String) async throws -> Data {
        guard request.url?.host == "custody.invalid",
              configuration.protocolClasses?.count == 1,
              configuration.protocolClasses?.first is SyntheticCustodyTransport.Type
        else { throw CancellationError() }
        let reader = RetainedReply(limit: limit, mime: mime)
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let running = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.continuation = continuation
                let task = session.dataTask(with: request)
                running.withLock { $0 = task }
                if Task.isCancelled { task.cancel() }
                else { task.resume() }
            }
        } onCancel: { running.withLock { $0?.cancel() } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !accepted, response.url == dataTask.originalRequest?.url,
              let http = response as? HTTPURLResponse, http.statusCode == 200, response.mimeType == mime,
              response.expectedContentLength <= limit else {
            if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 { failure = .http(code) }
            else { failure = .invalidResponse }
            completionHandler(.cancel)
            return
        }
        accepted = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard accepted, failure == nil, chunk.count <= limit - data.count else {
            if failure == nil { failure = .invalidResponse }
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let failure { continuation?.resume(throwing: failure) }
        else if let error { continuation?.resume(throwing: error) }
        else if accepted, !data.isEmpty, let length = task.response?.expectedContentLength,
                length < 0 || length == data.count { continuation?.resume(returning: data) }
        else { continuation?.resume(throwing: PhotoServiceError.invalidResponse) }
    }

    static var available: Int {
        let free = os_proc_available_memory()
        #if targetEnvironment(simulator)
        if free == 0 { return PhotoRehearsalMemory.available }
        #endif
        return free
    }

    struct MemoryPressure: LocalizedError {
        var errorDescription: String? { "Not enough memory to verify this photo. Try again when more memory is available." }
    }

    static func allowTransfer(_ bytes: Int, free: Int = available) throws {
        guard (1...RawParts.singleLimit).contains(bytes) else { throw PhotoServiceError.invalidResponse }
        guard free >= 2 * bytes + 64 * 1024 * 1024 else { throw MemoryPressure() }
    }

    /// Inspect metadata before PhotoProcessor asks ImageIO for any pixels.
    /// Allow the 9504 x 6336 Sony output. Budget for 16-bit RGBA plus headroom.
    static func validateEdit(_ data: Data, suffix: String, free: Int = available) throws {
        guard let format = PhotoResultFormat(rawValue: suffix),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetType(source) as String? == (format == .heic ? UTType.heic : .jpeg).identifier,
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, (1...16_384).contains(w),
              let h = info[kCGImagePropertyPixelHeight] as? Int, (1...16_384).contains(h),
              info[kCGImagePropertyDepth] as? Int == (format == .heic ? 10 : 8),
              w * h <= 64 * 1024 * 1024
        else { throw CameraSelection.Failure.unexpectedResult }
        guard free >= w * h * 8 + 64 * 1024 * 1024 else { throw MemoryPressure() }
    }

    /// Reject image dimensions before asking ImageIO to decode pixels.
    static func thumbnail(_ data: Data, edge: Int) async throws {
        try Task.checkCancellation()
        guard data.suffix(2) == Data([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, (1...edge).contains(w),
              let h = info[kCGImagePropertyPixelHeight] as? Int, (1...edge).contains(h),
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceThumbnailMaxPixelSize:edge] as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw PhotoServiceError.invalidPreview }
    }
}
#endif
