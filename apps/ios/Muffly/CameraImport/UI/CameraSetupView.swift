import SwiftUI

struct CameraSetupView: View {
    let model: ImportModel
    @AppStorage(PhotoDisplay.preference) private var keepScreenAwake = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Keep screen awake", isOn: $keepScreenAwake)
                        .accessibilityIdentifier("photos.keepScreenAwake")
                } footer: {
                    Text("While Photos is open, keep the screen on during copying and preview preparation. You can still lock your iPhone. Uploads and server edits don’t keep it awake.")
                }
                Section("Sony α7C") {
                    Label("Turn off Ctrl w/ Smartphone and PC Remote. Under Setup, set USB Connection to Mass Storage.", systemImage: "camera")
                    Label("Use a USB-C data cable. Turn on the camera, unlock your iPhone and keep Muffly open.", systemImage: "cable.connector")
                    Label("Allow camera access and permission to add to Photos when prompted.", systemImage: "photo.on.rectangle")
                    Button("Open Muffly settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                Section("Automatic import") {
                    if let name = model.cameraFolder.name {
                        Label(name, systemImage: "folder.fill")
                        Text("Muffly checks this folder when you open the app or reconnect the card while the app is open. If the card stays unavailable, select the folder again.")
                        Button("Forget folder") { model.forgetFolder() }
                    } else {
                        Text("Choose Import a folder → Browse → Locations and select DCIM on the camera. Muffly remembers DCIM or a folder inside it. Other folders are imported once.")
                        Text("If the card doesn’t appear in Files, try setting USB Connection to MTP and reconnect the camera.")
                    }
                }
                Section("When to unplug") {
                    Text("1. Keep Muffly open until you see Safe to unplug. Each new RAW needs room on this iPhone. Keep your card as a backup. If copying stops, reconnect the same card to finish.")
                    Text("2. Once you see You can switch apps, iOS can upload in the background. The server edits each shortlisted RAW. Reopen Muffly if iOS pauses work or you force quit.")
                    Text("3. You can reconnect for more shots while edits run. Tap a suggestion to inspect the full edit. Pinch or double-tap to zoom.")
                    Text("Dot can send you a message when edits are ready. Check Apps for messages or enable alerts in Account.")
                }
                Section("How Muffly picks photos") {
                    Text("Shoot ARW or DNG. A matching JPEG helps when the embedded preview is small or missing. Standalone JPEGs are skipped.")
                    Text("Import activity shows average speed during file reads and the total copy time. Preview work overlaps those reads. The speed includes iPhone file writes.")
                    Text("Dot compares previews across the whole import. The previews have no camera metadata. Only shortlisted RAWs upload with their metadata.")
                    Text("Dot reviews the finished edits together and chooses what to save or suggest. Keep works offline once the edit is on this phone. Dismiss removes the suggested edit after sync.")
                    Text("Muffly saves new edits as HEIC photos with their capture dates. The server retains pending edits and private review previews. Copied camera RAWs stay on this iPhone and use storage, even for skipped shots. Keep the originals on your card.")
                }
            }
            .navigationTitle("Camera setup")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
