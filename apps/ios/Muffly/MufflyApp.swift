import SwiftUI

@main
struct MufflyApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var delegate
    @State private var showIntro = MufflyIntro.shouldPlay()

    var body: some Scene {
        WindowGroup {
            if showIntro {
                MufflyIntro { showIntro = false }
            } else {
                MufflyShell()
            }
        }
    }
}
