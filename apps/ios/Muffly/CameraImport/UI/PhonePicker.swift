import PhotosUI
import SwiftUI

/// A PHPicker without a PHPhotoLibrary grants access only to the user's selection.
struct PhonePicker: UIViewControllerRepresentable {
    let model: ImportModel
    let owner: UUID
    @Binding var presented: Bool
    var policy: PhotoSavePolicy?
    var focusNote: String?
    var didSelect: (() -> Void)?

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .all(of: [.images, .not(.livePhotos)])
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhonePicker
        init(_ parent: PhonePicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.presented = false
            guard !results.isEmpty else { return }
            parent.didSelect?()
            Task { @MainActor [parent] in
                await parent.model.acceptStills(owner: parent.owner, count: results.count, policy: parent.policy,
                                                focusNote: parent.focusNote) { index, folder in
                    let provider = results[index].itemProvider
                    let type = try PhoneStill.typeIdentifier(for: provider)
                    return try await withCheckedThrowingContinuation { continuation in
                        provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                            do {
                                guard let url else { throw error ?? PhoneStill.Failure.incomplete }
                                let copy = try PhoneStill.copy(url, into: folder, index: index)
                                continuation.resume(returning: copy)
                            } catch { continuation.resume(throwing: error) }
                        }
                    }
                }
            }
        }
    }
}

struct PhoneInboxPanel: View {
    let model: ImportModel
    let choose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let progress = model.inboxProgress {
                Label(progress + " · Keep Muffly open", systemImage: "tray.and.arrow.down")
                    .font(.subheadline.monospacedDigit())
            } else {
                Button(action: choose) {
                    Label("Choose iPhone photos", systemImage: "photo.on.rectangle")
                }.buttonStyle(.bordered)
            }
            if let error = model.inboxError { Text(error).foregroundStyle(.orange) }
            DisclosureGroup("How to use Muffly Inbox") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pin a Muffly Inbox album in Photos. Add one group from your Personal Library, then choose those same stills here. Try a few disposable photos first without deleting anything.")
                    if PhoneInbox.group != nil {
                        Text("Or open the album, select all, share to Muffly, then open Muffly.")
                    }
                    Text("Photos supplies the current JPEG or HEIF still. Live motion, RAW, edit history, HDR, depth and other Burst frames may be missing. Compare the count and keep any originals you need.")
                    Text("Dot sees previews first. Only shortlisted stills upload at full size, including any embedded metadata. An edit saves a new HEIC photo. An unchanged pick saves a copy of the supplied file.")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
            }.foregroundStyle(.secondary)
            ForEach(model.inbox.filter { $0.handedOff || model.inboxProgress == nil }) { batch in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(batch.saved) saves confirmed · \(batch.unchanged) unchanged · \(batch.saved - batch.unchanged) edited")
                        if batch.verified > 0 { Text("\(batch.verified) marked present by you, unverified by Muffly.") }
                        if batch.skipped > 0 || batch.issues > 0 {
                            Text("\(batch.skipped) skipped · \(batch.issues) blocked")
                        }
                        if !batch.handedOff {
                            Text(batch.stored ? "Keep originals. Reopen Muffly to retry this stored selection. Don’t submit it twice." :
                                 "Keep originals. The handoff didn’t finish. Select the group again.")
                        } else if batch.confirmed {
                            Text("Copies keep the capture date when supplied. Check each one in Photos → Library → Sort by Recently Added. Muffly can’t see album membership. Before any manual deletion, match the exact originals, not just the count. Keep Shared Library originals, Live Photos, Bursts and anything uncertain.")
                            Text("Removing from an album leaves the library intact. Deleting from the library also affects iCloud devices.")
                        } else {
                            Text("Keep your originals. Muffly can’t verify the entire album or every copy.")
                        }
                        Button(batch.stored && !batch.handedOff ? "Cancel import · Keep originals" : "Keep originals · Hide reminder") {
                            Task { await model.keepOriginals(batch.id) }
                        }
                            .disabled(model.inboxProgress != nil)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Inbox · " + batch.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline.weight(.medium))
                        Text("\(batch.copied)/\(batch.expected) queued · " + batch.status)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.footnote)
    }
}

extension InboxReceipt {
    var status: String {
        if !handedOff { return stored ? "Stored · Retry on reopen" : "Incomplete · Keep originals" }
        if issues > 0 || skipped > 0 { return "Needs attention · Keep originals" }
        if pending > 0 { return "Processing" }
        if unresolvedKeeps > 0 { return "Save pending" }
        if suggestions > 0 { return "\(suggestions) to review" }
        if syncing > 0 { return "Syncing decisions" }
        if confirmed { return "\(saved) saved · Check copies" }
        return "Keep originals"
    }
}
