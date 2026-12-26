import SwiftUI

struct CameraSetupView: View {
    let model: ImportModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            List {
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
                    Text("For an alert when suggestions are ready, enable notifications in your Muffly account. Reopen Muffly if iOS pauses the import.")
                }
                Section("How Muffly picks photos") {
                    Text("Shoot ARW or DNG. A matching JPEG helps when the embedded preview is small or missing. Standalone JPEGs are skipped.")
                    Text("Import activity shows average speed during file reads and the total copy time. Preview work overlaps those reads. The speed includes iPhone file writes.")
                    Text("Each burst covers up to three seconds and 20 shots. Codex sees small previews without camera metadata. Codex uses these only to shortlist frames worth editing. Muffly uploads those RAWs, including maybes, with their metadata.")
                    Text("Codex scores the finished edits out of ten. Muffly automatically saves at most one keeper per burst. You can compare other suggestions with the saved photo. Keep saves the edited JPEG even offline. Dismiss frees its local copy.")
                    Text("Muffly saves the returned JPEG with its capture date. After delivery or rejection the server clears the files. Your camera originals stay untouched.")
                }
            }
            .navigationTitle("Camera setup")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
