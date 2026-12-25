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
                Section("How Muffly picks photos") {
                    Text("Shoot ARW or DNG. A matching JPEG helps Muffly make a preview. Standalone JPEGs are skipped.")
                    Text("Each burst covers up to three seconds and 20 shots. Codex sees small previews without camera metadata. Codex ranks distinct moments and chooses which to save automatically.")
                    Text("Review suggestions whenever you like. Keep sends that RAW for editing. Dismiss removes only the local preview. Scores are out of ten and rank is within the burst.")
                    Text("Muffly saves the returned JPEG with its capture date. After a save or rejection the server clears the files. Your camera originals stay untouched.")
                    Text("Offline work stays queued under your account. Reopen Muffly to resume. Keep the card connected until the selected RAWs have been sent.")
                }
            }
            .navigationTitle("Camera setup")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
