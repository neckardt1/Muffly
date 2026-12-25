import AVFAudio
import SwiftUI
import UIKit
import WebKit

struct MufflyIntro: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = false
    @State private var player: AVAudioPlayer?
    let finish: () -> Void

    static func shouldPlay() -> Bool {
        #if targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-SamplePreview") || args.contains("-SampleSave") { return false }
        #endif

        // Consume this particular joke even on skip, interruption or Reduce Motion.
        let key = "hasSeenMuffinRave"
        guard !UserDefaults.standard.bool(forKey: key) else { return false }
        UserDefaults.standard.set(true, forKey: key)
        return !UIAccessibility.isReduceMotionEnabled
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            MuffinScene { ready in
                if ready { started = true } else { finish() }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            Button("Skip", action: finish)
                .buttonStyle(.borderedProminent)
                .tint(.black.opacity(0.75))
                .controlSize(.large)
                .padding()
                .accessibilityLabel("Skip Muffly intro")
        }
        .task(id: started) {
            if started { playCue() }
            // Fail open if the web content process never starts.
            try? await Task.sleep(for: .seconds(started ? 10 : 3))
            if !Task.isCancelled { finish() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { finish() }
        }
        .onChange(of: reduceMotion) { if reduceMotion { finish() } }
        .onDisappear { player?.stop() }
    }

    private func playCue() {
        let session = AVAudioSession.sharedInstance()
        guard !session.isOtherAudioPlaying,
              let url = Bundle.main.url(forResource: "MufflyIntro", withExtension: "m4a") else { return }
        do {
            try session.setCategory(.ambient)
            player = try AVAudioPlayer(contentsOf: url)
            player?.volume = 0.65
            player?.play()
        } catch {
            // The animation can play silently.
        }
    }
}

private struct MuffinScene: UIViewRepresentable {
    let loaded: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(loaded) }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.isOpaque = false
        view.navigationDelegate = context.coordinator
        if let url = Bundle.main.url(forResource: "MufflyIntro", withExtension: "html") {
            view.loadFileURL(url, allowingReadAccessTo: url)
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let loaded: (Bool) -> Void

        init(_ loaded: @escaping (Bool) -> Void) { self.loaded = loaded }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript("start()") { [weak self] _, error in
                self?.loaded(error == nil)
            }
        }
    }
}
