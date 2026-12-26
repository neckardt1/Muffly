#if os(iOS)
import Foundation
import ImageCaptureCore
import ImageIO

/// One session and one request at a time. Image Capture delivers device delegate
/// events on the main thread, but file and authorization callbacks on arbitrary queues.
@MainActor
final class USBCameraSource: NSObject, CameraSource {
    private let onActivity: @MainActor (SourceActivity) -> Void
    private var browser: ICDeviceBrowser?
    private var camera: ICCameraDevice?
    private var attached: ICDevice?
    var onRemoval: (() -> Void)?
    private var files: [String: ICCameraFile] = [:]
    private var catalogReady: Completion<CameraCatalog>?
    private var catalogUpdate: Task<Void, Never>?
    private var catalogItems = 0
    private var progress: Progress?
    private var timeout: Task<Void, Never>?

    init(onActivity: @escaping @MainActor (SourceActivity) -> Void) {
        self.onActivity = onActivity
        super.init()
    }

    func connect(skippingMetadataFor _: Set<String>) async throws -> CameraCatalog {
        guard browser == nil else { throw USBError.busy }
        return try await request { finish in
            catalogReady = finish
            catalogItems = 0
            let browser = ICDeviceBrowser()
            // Some runtimes ship a stub of the camera browser without media authorization.
            guard browser.responds(to: #selector(ICDeviceBrowser.requestContentsAuthorization(completion:))) else {
                finish(.failure(USBError.unavailable))
                return
            }
            self.browser = browser
            browser.delegate = self
            let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
            browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: mask) ?? .camera
            // Reading media needs contents access. We never take pictures or send PTP commands.
            let id = pending?.id
            onActivity(.authorizing)
            browser.requestContentsAuthorization { [weak self] status in
                Task { @MainActor in
                    guard let self, self.pending?.id == id, let browser = self.browser else { return }
                    guard status == .authorized else {
                        self.stop(USBError.accessDenied)
                        return
                    }
                    self.onActivity(.browsing)
                    browser.start()
                }
            }
        }
    }

    func preview(_ file: CameraFile, to directory: URL) async throws -> URL? {
        guard let item = files[file.id] else { throw USBError.disconnected }
        let data: Data? = try await request { finish in
            armTimeout()
            item.requestThumbnailData(options: [.imageSourceThumbnailMaxPixelSize: 1024]) { data, error in
                Task { @MainActor in finish(.success(error == nil ? data : nil)) }
            }
        }
        try Task.checkCancellation()
        guard let data else { return nil }
        return try await Self.savePreview(data, orientation: item.orientation.rawValue, to: directory)
    }

    // Fall back to the original for tiny embedded thumbnails or uncertain rotation.
    private nonisolated static func savePreview(_ data: Data, orientation: UInt, to directory: URL) async throws -> URL? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) >= 512, min(width, height) >= 256,
              orientation == 1 || info[kCGImagePropertyOrientation] as? UInt == orientation else {
            return nil
        }
        let url = directory.appendingPathComponent("preview.jpg")
        try data.write(to: url, options: .atomic)
        return url
    }

    func download(_ file: CameraFile, to directory: URL) async throws -> URL {
        guard let item = files[file.id] else { throw USBError.disconnected }
        let filename = (file.name as NSString).lastPathComponent
        let options: [ICDownloadOption: Any] = [
            .downloadsDirectoryURL: directory,
            .saveAsFilename: filename,
            .sidecarFiles: false,
            .deleteAfterSuccessfulDownload: false
        ]
        let savedName: String? = try await request { finish in
            armTimeout()
            progress = item.requestDownload(options: options) { name, error in
                Task { @MainActor in
                    if let error { finish(.failure(error)) }
                    else { finish(.success(name)) }
                }
            }
        }
        try Task.checkCancellation()
        let url = directory.appendingPathComponent(((savedName ?? filename) as NSString).lastPathComponent)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, file.byteCount <= 0 || size == file.byteCount else {
            throw USBError.incomplete(file.name)
        }
        return url
    }

    func disconnect() { stop(CancellationError()) }

    func stopWatching() {
        onRemoval = nil
        stop(CancellationError(), detach: true)
    }

    private func stop(_ error: Error, detach: Bool = false) {
        // Drop the session and catalog, including on a failed read. Only
        // the passive browser stays until the physical device is removed.
        if detach { attached = nil }
        else if onRemoval != nil, let camera { attached = camera }
        progress?.cancel()
        camera?.delegate = nil
        if camera?.hasOpenSession == true { camera?.requestCloseSession() }
        camera = nil
        if attached == nil {
            browser?.delegate = nil
            browser?.stop()
            browser = nil
        }
        files.removeAll()
        pending?.fail(error)
    }

    // Device removal can preempt any operation, even if its callback never comes.
    // Ignore late callbacks and cancellation from previous requests after reconnect.
    private typealias Completion<T> = @MainActor @Sendable (Result<T, Error>) -> Void
    private var pending: (id: UUID, fail: (Error) -> Void)?

    private func request<T: Sendable>(_ begin: (@escaping Completion<T>) -> Void) async throws -> T {
        guard pending == nil else { throw USBError.busy }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let finish: Completion<T> = { [weak self] result in
                    guard let self, pending?.id == id else { return }
                    pending = nil
                    catalogReady = nil
                    catalogUpdate?.cancel()
                    catalogUpdate = nil
                    progress = nil
                    timeout?.cancel()
                    timeout = nil
                    continuation.resume(with: result)
                }
                pending = (id, { finish(.failure($0)) })
                begin(finish)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.pending?.id == id else { return }
                self?.disconnect()
            }
        }
    }

    // Waiting for a cable has no deadline. After discovery, reset the timer on catalog progress.
    private func armTimeout() {
        timeout?.cancel()
        guard let id = pending?.id else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            guard !Task.isCancelled, self?.pending?.id == id else { return }
            self?.stop(USBError.timedOut)
        }
    }

    private func reportCatalog(_ device: ICCameraDevice) {
        onActivity(.cataloging(device.name ?? "USB camera",
                               percent: Int(device.contentCatalogPercentCompleted),
                               items: catalogItems))
    }
}

extension USBCameraSource: @preconcurrency ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        // Image Capture can also vend another iPhone's photo library.
        guard browser === self.browser, camera == nil, catalogReady != nil,
              let candidate = device as? ICCameraDevice,
              candidate.usbVendorID != 0x05ac, !candidate.isAccessRestrictedAppleDevice else { return }
        camera = candidate
        candidate.delegate = self
        onActivity(.opening(candidate.name ?? "USB camera"))
        armTimeout()
        candidate.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if browser === self.browser { didRemove(device) }
    }
}

extension USBCameraSource: @preconcurrency ICCameraDeviceDelegate {
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard let camera, device === camera, catalogReady != nil else { return }
        if let error { stop(error); return }
        armTimeout()
        reportCatalog(camera)
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        guard camera === self.camera, catalogReady != nil, !items.isEmpty else { return }
        catalogItems += items.count
        // Image Capture can deliver a callback for each file. Coalesce UI updates and
        // timer resets without repeatedly copying a large mediaFiles array.
        guard catalogUpdate == nil else { return }
        armTimeout()
        catalogUpdate = Task { [weak self, weak camera] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled, let self, let camera, camera === self.camera,
                  self.catalogReady != nil else { return }
            self.catalogUpdate = nil
            self.reportCatalog(camera)
        }
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        guard device === camera, let catalogReady else { return }
        let name = device.name ?? "USB camera"
        let deviceID = device.uuidString ?? "\(device.usbVendorID)-\(device.usbProductID)-\(name)"
        var catalog: [CameraFile] = []

        func append(_ item: ICCameraFile, folder: String) {
            guard let name = item.originalFilename ?? item.name else { return }
            // PTP handles and USB port locations are session-specific. Include the full
            // directory, size and date so reused DSC numbers usually remain distinct.
            let date = item.fileCreationDate ?? item.creationDate ?? item.modificationDate ?? item.exifCreationDate
            let stamp = date.map { String($0.timeIntervalSince1970) } ?? ""
            let id = "usb|\(deviceID)|\(folder)|\(name)|\(item.fileSize)|\(stamp)"
            let file = CameraFile(id: id, name: name, folder: folder, byteCount: item.fileSize,
                                  capturedAt: item.exifCreationDate ?? date)
            guard file.isSupported, files[id] == nil else { return }
            files[id] = item
            catalog.append(file)
        }

        let media = device.mediaFiles ?? []
        catalogItems = media.count
        reportCatalog(device)
        for case let item as ICCameraFile in media {
            var components: [String] = []
            var ancestor = item.parentFolder
            while let folder = ancestor {
                if let name = folder.name { components.append(name) }
                ancestor = folder.parentFolder
            }
            let path = components.reversed().joined(separator: "/")
            append(item, folder: path)
            // Some cameras expose ARWs only as the JPEG's paired file.
            if let raw = item.pairedRawImage { append(raw, folder: path) }
            for case let related as ICCameraFile in item.sidecarFiles ?? [] {
                append(related, folder: path)
            }
        }
        catalogReady(.success(CameraCatalog(name: name, files: catalog)))
    }

    func didRemove(_ device: ICDevice) {
        guard device === camera || device === attached else { return }
        stop(USBError.disconnected, detach: true)
        onRemoval?()
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        if device === camera { stop(error ?? USBError.disconnected) }
    }

    func device(_ device: ICDevice, didEncounterError error: Error?) {
        if device === camera, let error { stop(error) }
    }

    // The import uses a snapshot of the completed catalog and block-based file APIs.
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?,
                      for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?,
                      for item: ICCameraItem, error: Error?) {}
}

enum USBError: LocalizedError {
    case unavailable, accessDenied, disconnected, timedOut, busy, incomplete(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "Camera discovery isn’t available here. Use Import a folder to select the card in Files."
        case .accessDenied:
            "Allow Muffly to read external camera files in Settings, then reconnect the camera."
        case .disconnected:
            "The camera disconnected. Reconnect it and try again."
        case .timedOut:
            "The camera stopped responding. Check the USB cable and camera power, then try again."
        case .busy:
            "A camera transfer is already in progress."
        case .incomplete(let name):
            "The camera sent an incomplete copy of \(name). Reconnect and try again."
        }
    }
}
#endif
