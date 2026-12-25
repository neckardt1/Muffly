import SwiftUI

@main
struct MufflyApp: App {
    @State private var showIntro = MufflyIntro.shouldPlay()

    var body: some Scene {
        WindowGroup {
            if showIntro {
                MufflyIntro { showIntro = false }
            } else {
                CameraImportView()
            }
        }
    }
}
