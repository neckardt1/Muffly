import Foundation
import Photos

struct PhotoLibrary: PhotoDestination {
    struct AccessDenied: LocalizedError {
        var errorDescription: String? {
            "Allow Muffly to add photos in Settings, then try again. Your camera files are untouched."
        }
    }

    func prepare() async throws {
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
