import SwiftUI
import WebKit

enum ModuleSite {
    static let host = "apps.neckardt.com"

    static func trusted(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host == host, url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return false }
        if case .experience = MufflyLink(url) { return true }
        return ["/", "/tasks", "/recall", "/audiobooks", "/nounly", "/sites", "/profile", "/settings/sharing"].contains(url.path)
            || url.path.hasPrefix("/sites/")
    }

    static func permitsReply(mainFrame: Bool, scheme: String, frameHost: String, port: Int,
                             page: URL?, project: String?) -> Bool {
        mainFrame && scheme == "https" && frameHost == host && (port == 0 || port == 443)
            && trusted(page) && project == PhotoProject.url.absoluteString
    }

    // A deliberate user tap may leave the embedded session. Redirects and
    // arbitrary navigation never get this privilege, nor do custom URL schemes.
    static func externalURL(_ url: URL?, linkActivated: Bool, visible: Bool) -> URL? {
        guard linkActivated, visible, let url, ["http", "https"].contains(url.scheme ?? ""),
              !(url.host ?? "").isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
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
    let visible: Bool
    let openExternal: (URL) -> Void
    struct Experience {
        let app: ShellCatalog.Entry
        let behindApps: Bool
        let current: () -> Bool
        let open: (MufflyLink) -> Void
        let refresh: () -> Void
    }
    var experience: Experience? = nil
    @State private var retry = 0
    @State private var state = LoadState.loading

    enum LoadState { case loading, ready, failed }

    var body: some View {
        ModulePage(account: account, owner: owner, path: path, visible: visible, openExternal: openExternal,
                   experience: experience, state: $state)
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
    let visible: Bool
    let openExternal: (URL) -> Void
    let experience: WebModule.Experience?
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

    func updateUIView(_ view: WKWebView, context: Context) {
        let changed = visible != context.coordinator.visible
            || experience?.behindApps != context.coordinator.page.experience?.behindApps
        context.coordinator.page = self
        if changed { context.coordinator.updateVisibility(view) }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.active = false
        view.configuration.userContentController.removeScriptMessageHandler(forName: "muffly", contentWorld: .page)
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
        var page: ModulePage
        var active = true
        var visible: Bool { page.visible }
        var current: Bool {
            active && page.owner == page.account.userID && (page.experience.map { visible && $0.current() } ?? true)
        }
        init(_ page: ModulePage) { self.page = page }

        func updateVisibility(_ view: WKWebView) {
            guard active, let experience = page.experience, page.owner == page.account.userID else { return }
            if !visible {
                view.pauseAllMediaPlayback(completionHandler: nil)
                let detail = experience.behindApps ? "apps" : "hidden"
                view.evaluateJavaScript("window.mufflyCovered=true; window.dispatchEvent(new CustomEvent('mufflycover',{detail:'\(detail)'}))",
                                        completionHandler: nil)
            } else if current {
                view.evaluateJavaScript("window.mufflyCovered=false; window.dispatchEvent(new Event('mufflyresume'))",
                                        completionHandler: nil)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // A rapid switch can cover the page before its document exists.
            if !visible { updateVisibility(webView) }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let url = action.request.url
            if let frame = action.targetFrame {
                if frame.isMainFrame && ModuleSite.trusted(url) {
                    if url == ModuleSite.entry(page.path) && webView.url == nil { return .allow }
                    guard action.sourceFrame.isMainFrame else { return .cancel }
                    if let app = page.experience?.app, !app.matches(url) { return .cancel }
                    return .allow
                }
                if !frame.isMainFrame && ["about:srcdoc", "about:blank"].contains(url?.absoluteString ?? "") { return .allow }
            }
            // Never navigate a credential-bearing WebView to the external origin.
            // Only a user-activated link from the visible, authenticated view can
            // present a separate browser. No forwarding of native session headers.
            if active, action.sourceFrame.isMainFrame, page.experience == nil,
               page.owner == page.account.userID, ModuleSite.trusted(webView.url),
               let external = ModuleSite.externalURL(url, linkActivated: action.navigationType == .linkActivated, visible: visible) {
                page.openExternal(external)
            }
            return .cancel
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
                    guard current, let token = try? await page.account.token(for: page.owner), current,
                          ModuleSite.trusted(message.webView?.url)
                    else { reply(nil, "Unavailable"); return }
                    reply(token, nil)
                }
            case "open", "photoChoice":
                guard let host = page.experience, current else { reply(nil, "Unavailable"); return }
                guard let command = ExperienceCommand(body, page: message.webView?.url, app: host.app, visible: visible)
                else {
                    if body["id"] == host.app.id && body["revision"] != host.app.revision { host.refresh() }
                    reply(nil, "Unavailable")
                    return
                }
                switch command {
                case .open(let link):
                    reply(["ok": true], nil)
                    host.open(link)
                case .photo(let job, let choice, let batch):
                    // After accepting a scoped tap, let the camera queue keep
                    // it even if this page is replaced. Never reply across views.
                    let owner = page.owner
                    Task {
                        guard page.account.userID == owner,
                              let status = try? await ImportModel.shared.photoChoice(
                                owner: owner, job: job, choice: choice, batch: batch),
                              current, page.owner == owner, page.experience?.app.revision == host.app.revision,
                              host.app.matches(message.webView?.url)
                        else { reply(nil, "Unavailable"); return }
                        reply(["status": status], nil)
                    }
                }
            default: reply(nil, "Unavailable")
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if active && (error as NSError).code != NSURLErrorCancelled { page.state = .failed }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if active && (error as NSError).code != NSURLErrorCancelled { page.state = .failed }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { page.state = .failed }

        // Sharing revocations require an explicit confirmation from the user.
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
            guard active, visible, frame.isMainFrame, ModuleSite.trusted(webView.url),
                  let presenter = webView.window?.rootViewController, presenter.presentedViewController == nil
            else { completionHandler(false); return }
            let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "Confirm", style: .destructive) { _ in completionHandler(true) })
            presenter.present(alert, animated: true)
        }
    }
}
