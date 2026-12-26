import Foundation
import Photos
import UIKit

struct PhotoLibrary: PhotoDestination {
    struct AccessDenied: LocalizedError {
        var errorDescription: String? {
            "Allow Muffly to add photos in Settings, then try again. Your camera files are untouched."
        }
    }

    struct NeedsForeground: LocalizedError {
        var errorDescription: String? { "Open Muffly to allow automatic saves to Photos." }
    }

    @MainActor static var canRetry: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return status == .authorized || status == .limited ||
            (status == .notDetermined && UIApplication.shared.applicationState == .active)
    }

    @MainActor func prepare() async throws {
        // Permission prompts require the foreground. A background wake can
        // finish an authorized save, or defer just this save for first-time consent.
        if PHPhotoLibrary.authorizationStatus(for: .addOnly) == .notDetermined &&
                UIApplication.shared.applicationState != .active { throw NeedsForeground() }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw AccessDenied() }
    }

    func save(_ jpeg: URL, capturedAt: Date?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: jpeg, options: nil)
            if let capturedAt { request.creationDate = capturedAt }
        }
    }
}
