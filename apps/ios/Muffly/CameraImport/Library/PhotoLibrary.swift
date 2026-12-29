import Foundation
import Photos
import UniformTypeIdentifiers
import CoreLocation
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

    func save(_ image: URL, capturedAt: Date?) async throws {
        try await add(image, date: capturedAt, coordinates: nil)
    }

    func save(_ image: URL, shot: Shot) async throws {
        try await add(image, date: shot.date, coordinates: shot.original.coordinates)
    }

    private func add(_ image: URL, date: Date?, coordinates: CameraFile.Coordinates?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.uniformTypeIdentifier = UTType(filenameExtension: image.pathExtension)?.identifier
            request.addResource(with: .photo, fileURL: image, options: options)
            if let date { request.creationDate = date }
            if let coordinates {
                request.location = CLLocation(latitude: coordinates.latitude, longitude: coordinates.longitude)
            }
        }
    }
}
