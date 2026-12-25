import AVFAudio
import SwiftUI
import UIKit
import WebKit

struct MufflyIntro: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = false
    @State private var muted = false
    @State private var player: AVAudioPlayer?
    @State private var previousAudio: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    var audioInUse: () -> Bool = { false }
    let finish: () -> Void

    static func shouldPlay() -> Bool {
        #if targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-SamplePreview") || args.contains("-SampleSave") { return false }
        #endif

        // Consume this particular joke even on interruption or Reduce Motion.
        let key = "hasSeenMuffinArmageddon"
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
            .accessibilityHidden(true)

            Button(muted ? "Unmute" : "Mute") {
                muted.toggle()
                player?.volume = muted ? 0 : 1
            }
            .buttonStyle(.borderedProminent)
            .tint(.black.opacity(0.75))
            .controlSize(.large)
            .padding()
        }
        .task(id: started) {
            if started && !Task.isCancelled { playCue() }
            // Fail open if the web content process never starts.
            try? await Task.sleep(for: .seconds(started ? 56 * 60.0 / 204 : 3))
            if !Task.isCancelled { finish() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { finish() }
        }
        .onChange(of: reduceMotion) { if reduceMotion { finish() } }
        .onDisappear { stopCue() }
    }

    private func playCue() {
        let session = AVAudioSession.sharedInstance()
        guard let url = Bundle.main.url(forResource: "MufflyIntro", withExtension: "m4a") else { return }
        do {
            // A playing audiobook already owns a playback session. Leave it running.
            if !audioInUse() {
                let previous = (session.category, session.mode, session.categoryOptions)
                try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
                previousAudio = previous
                try session.setActive(true)
            }
            let cue = try AVAudioPlayer(contentsOf: url)
            cue.volume = muted ? 0 : 1
            player = cue
            if !cue.play() { stopCue() }
        } catch {
            stopCue()
        }
    }

    private func stopCue() {
        player?.stop()
        player = nil
        guard let (category, mode, options) = previousAudio else { return }
        previousAudio = nil
        guard !audioInUse() else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(category, mode: mode, options: options)
    }
}

private struct MuffinScene: UIViewRepresentable {
    let loaded: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(loaded) }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.isOpaque = false
        view.scrollView.isScrollEnabled = false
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
