import SwiftUI
import WebKit

enum ModuleSite {
    static let host = "apps.neckardt.com"

    static func trusted(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host == host, url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return false }
        return ["/", "/tasks", "/recall", "/audiobooks", "/nounly", "/sites", "/profile", "/settings/sharing"].contains(url.path)
            || url.path.hasPrefix("/sites/")
    }

    static func permitsReply(mainFrame: Bool, scheme: String, frameHost: String, port: Int,
                             page: URL?, project: String?) -> Bool {
        mainFrame && scheme == "https" && frameHost == host && (port == 0 || port == 443)
            && trusted(page) && project == PhotoProject.url.absoluteString
    }

    static func entry(_ path: String) -> URL {
        // Use the same fragment as the Pages fallback, without a 404 round trip.
        URL(string: "https://" + host + "/#pages:" + path)!
    }
}

struct WebModule: View {
    let account: PhotoAccount
    let owner: UUID
    let path: String
    @State private var retry = 0
    @State private var state = LoadState.loading

    enum LoadState { case loading, ready, failed }

    var body: some View {
        ModulePage(account: account, owner: owner, path: path, state: $state)
            .id(retry)
            .opacity(state == .ready ? 1 : 0)
            .allowsHitTesting(state == .ready)
            .overlay {
                if state == .loading {
                    ProgressView("Opening…")
                        .task {
                            try? await Task.sleep(for: .seconds(20))
                            if !Task.isCancelled && state == .loading { state = .failed }
                        }
                } else if state == .failed {
                    ContentUnavailableView {
                        Label("Couldn’t open this app", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("Check your connection and try again. Your other apps are still available.")
                    } actions: {
                        Button("Retry") { state = .loading; retry += 1 }
                    }
                }
            }
    }
}

private struct ModulePage: UIViewRepresentable {
    let account: PhotoAccount
    let owner: UUID
    let path: String
    @Binding var state: WebModule.LoadState

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Preserve downloads and unsynced work per account. No web auth storage.
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: owner)
        config.allowsInlineMediaPlayback = true
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "muffly")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: ModuleSite.entry(path)))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.active = false
        view.configuration.userContentController.removeScriptMessageHandler(forName: "muffly", contentWorld: .page)
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
        let page: ModulePage
        var active = true
        init(_ page: ModulePage) { self.page = page }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let frame = action.targetFrame else { return .cancel }
            let url = action.request.url
            if !frame.isMainFrame {
                // Sites and Nounly use sandboxed srcdoc. Native session replies require the main frame.
                return ["about:srcdoc", "about:blank"].contains(url?.absoluteString ?? "") ? .allow : .cancel
            }
            return ModuleSite.trusted(url) ? .allow : .cancel
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            let frame = message.frameInfo
            let origin = frame.securityOrigin
            guard active, let body = message.body as? [String: String],
                  ModuleSite.permitsReply(mainFrame: frame.isMainFrame, scheme: origin.protocol, frameHost: origin.host,
                                          port: origin.port, page: message.webView?.url, project: body["project"]),
                  page.owner == page.account.userID else { reply(nil, "Unavailable"); return }
            switch body["action"] {
            case "identity":
                reply(["id": page.owner.uuidString.lowercased()], nil)
                page.state = .ready
            case "token":
                Task {
                    guard let token = try? await page.account.token(for: page.owner), active,
                          page.owner == page.account.userID, ModuleSite.trusted(message.webView?.url)
                    else { reply(nil, "Unavailable"); return }
                    reply(token, nil)
                }
            default: reply(nil, "Unavailable")
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if active && (error as NSError).code != NSURLErrorCancelled { page.state = .failed }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if active { page.state = .failed }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { page.state = .failed }

        // Sharing revocations require an explicit confirmation from the user.
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
            guard active, frame.isMainFrame, ModuleSite.trusted(webView.url),
                  let presenter = webView.window?.rootViewController, presenter.presentedViewController == nil
            else { completionHandler(false); return }
            let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "Confirm", style: .destructive) { _ in completionHandler(true) })
            presenter.present(alert, animated: true)
        }
    }
}
