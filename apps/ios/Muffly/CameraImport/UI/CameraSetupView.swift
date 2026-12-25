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
                    Text("Muffly scores shots on your iPhone and picks one from each three-second burst. It skips very low scores and favors non-utility images.")
                    Text("ARW and DNG files take priority over matching JPEGs. JPEG and HEIF photos work on their own. The camera originals stay untouched.")
                    Text("The first import checks the whole card. Muffly remembers reviewed files, including shots it skipped.")
                }
            }
            .navigationTitle("Camera setup")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
