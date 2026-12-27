import AVFoundation
import Photos
import UIKit
import UniformTypeIdentifiers

extension ClipRange {
    var timeRange: CMTimeRange {
        CMTimeRange(start: CMTime(value: Int64(start), timescale: 1000),
                    end: CMTime(value: Int64(end), timescale: 1000))
    }
}

// No sidecar guessing. Play a locally derived proxy and always trim from
// the selected full-size file. A short trim must not snap to a keyframe.
struct VideoMedia: VideoProcessing {
    private func inspect(_ asset: AVURLAsset) async throws -> (ClipInfo, CMTimeRange?) {
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard videos.count == 1, let track = videos.first, audio.count <= 1,
              try await asset.load(.isPlayable),
              let format = try await track.load(.formatDescriptions).first else { throw VideoIssue.unsupported }
        guard !track.hasMediaCharacteristic(.containsHDRVideo) else { throw VideoIssue.hdr }
        let codec: String
        switch CMFormatDescriptionGetMediaSubType(format) {
        case kCMVideoCodecType_H264: codec = "H.264"
        case kCMVideoCodecType_HEVC: codec = "HEVC"
        default: throw VideoIssue.unsupported
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        let duration = try await asset.load(.duration).seconds
        let rate = try await track.load(.nominalFrameRate)
        guard duration.isFinite, duration >= 0.1, duration <= 86_400,
              bounds.width > 0, bounds.height > 0, rate.isFinite, rate > 0 else { throw VideoIssue.unsupported }
        var created: Date?
        if let item = try? await asset.load(.creationDate) { created = try? await item.load(.dateValue) }
        let sound = try await audio.first?.load(.timeRange)
        let info = ClipInfo(duration: Int((duration * 1000).rounded()), width: Int(bounds.width.rounded()),
                            height: Int(bounds.height.rounded()), fps: Double(rate), codec: codec,
                            audio: sound != nil, created: created)
        return (info, sound)
    }

    func prepare(_ source: URL, sheet: URL, proxy: URL) async throws -> (ClipInfo, [Int]) {
        let asset = AVURLAsset(url: source)
        let (info, _) = try await inspect(asset)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 160)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceBefore = generator.requestedTimeToleranceAfter
        var images = [CGImage]()
        var times = [Int]()
        for ms in info.sampleTimes {
            try Task.checkCancellation()
            let frame = try await generator.image(at: CMTime(value: Int64(ms), timescale: 1000))
            guard frame.actualTime.seconds.isFinite else { throw VideoIssue.timing }
            images.append(frame.image)
            times.append(min(info.duration, max(0, Int((frame.actualTime.seconds * 1000).rounded()))))
        }
        try await Self.contactSheet(images).write(to: sheet, options: .atomic)
        // Long takes can play directly without waiting for a full-length transcode.
        // A partial export is never selected for playback.
        try? FileManager.default.removeItem(at: proxy)
        if max(info.width, info.height) > 640 && info.duration <= 120_000 {
            do {
                try await export(asset, preset: AVAssetExportPreset640x480, range: nil, to: proxy)
                let (small, _) = try await inspect(AVURLAsset(url: proxy))
                try info.checkExport(small, range: info.full, proxy: true)
                if VideoStore.size(proxy) >= VideoStore.size(source) { try FileManager.default.removeItem(at: proxy) }
            } catch {
                try? FileManager.default.removeItem(at: proxy)
                try Task.checkCancellation()
            }
        }
        return (info, times)
    }

    @MainActor private static func contactSheet(_ frames: [CGImage]) throws -> Data {
        let columns = min(frames.count, 4)
        let rows = (frames.count + columns - 1) / columns
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        let size = CGSize(width: columns * 224, height: rows * 144)
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for (i, frame) in frames.enumerated() {
                let factor = min(222.0 / CGFloat(frame.width), 142.0 / CGFloat(frame.height))
                let width = CGFloat(frame.width) * factor, height = CGFloat(frame.height) * factor
                let x = CGFloat(i % columns * 224) + (224 - width) / 2
                let y = CGFloat(i / columns * 144) + (144 - height) / 2
                UIImage(cgImage: frame).draw(in: CGRect(x: x, y: y, width: width, height: height))
            }
        }
        guard let data = image.jpegData(compressionQuality: 0.65), data.count <= 150_000 else { throw VideoIssue.storage }
        return data
    }

    private func export(_ asset: AVURLAsset, preset: String, range: ClipRange?, to url: URL) async throws {
        let type: AVFileType = range == nil ? .mp4 : .mov
        guard let session = AVAssetExportSession(asset: asset, presetName: preset),
              session.supportedFileTypes.contains(type) else { throw VideoIssue.unsupported }
        if let range { session.timeRange = range.timeRange }
        try? FileManager.default.removeItem(at: url)
        try await session.export(to: url, as: type)
        try Task.checkCancellation()
    }

    func trim(_ source: URL, info: ClipInfo, range: ClipRange, to output: URL) async throws {
        let asset = AVURLAsset(url: source)
        let (_, before) = try await inspect(asset)
        let preset = info.codec == "HEVC" ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        try await export(asset, preset: preset, range: range, to: output)
        let (result, after) = try await inspect(AVURLAsset(url: output))
        try info.checkExport(result, range: range, proxy: false)
        if let before, let after {
            let wanted = CMTimeRangeGetIntersection(before, otherRange: range.timeRange)
            guard wanted.isValid, !wanted.isEmpty,
                  abs(wanted.start.seconds - range.timeRange.start.seconds - after.start.seconds) < 0.08,
                  abs(wanted.duration.seconds - after.duration.seconds) < 0.08 else { throw VideoIssue.timing }
        }
    }

    static func copyFile(_ url: URL, to destination: URL) async throws -> Int64 {
        guard ["mp4","mov","m4v"].contains(url.pathExtension.lowercased()) else { throw VideoIssue.unsupported }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var failure: NSError?
        var result: Result<Int64, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &failure) { location in
            result = Result { try VideoStore.stage(location, to: destination) }
        }
        if let failure { throw failure }
        guard let result else { throw VideoIssue.incomplete }
        return try result.get()
    }

    @MainActor static func save(_ url: URL, captured: Date?, owner: UUID, account: PhotoAccount) async throws {
        try await PhotoLibrary().prepare()
        try Task.checkCancellation()
        guard account.userID == owner else { throw CancellationError() }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
            if let captured { request.creationDate = captured }
        }
    }
}
