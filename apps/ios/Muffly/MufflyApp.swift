import SwiftUI

@main
struct MufflyApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var delegate
    @State private var incoming: MufflyLink?

    var body: some Scene {
        WindowGroup {
            MufflyShell(incoming: $incoming)
                .onOpenURL { receive($0) }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { receive(url) }
                }
        }
    }

    private func receive(_ url: URL) {
        if let link = MufflyLink(url) ?? MufflyLink.browserFallback(url) { incoming = link }
    }
}
