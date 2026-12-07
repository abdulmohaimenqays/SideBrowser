import WebKit
import Combine
import UIKit

/// Prevents WKUserContentController from retaining the tab (retain cycle).
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

final class BrowserTab: NSObject, ObservableObject, Identifiable,
                        WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id = UUID()
    let webView: WKWebView

    @Published var title = "New Tab"
    @Published var urlString = ""
    @Published var progress = 0.0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var errorMessage: String?

    var onOpenNewTab: ((URL) -> Void)?
    var onVisit: ((String, String) -> Void)?

    private var observers: [NSKeyValueObservation] = []
    private var lastRequested: URL?

    // Reports play/pause of any <video>/<audio> to native code (for Now Playing).
    private static let mediaHook = """
    (function(){
      if (window.__mediaHooked) return; window.__mediaHooked = true;
      function send(e){
        var m = e.target;
        if (!m || !m.tagName || !/^(VIDEO|AUDIO)$/.test(m.tagName)) return;
        window.webkit.messageHandlers.media.postMessage({
          state: (e.type === 'play' || e.type === 'playing') ? 'playing' : 'paused',
          title: document.title,
          duration: isFinite(m.duration) ? m.duration : 0,
          position: m.currentTime
        });
      }
      ['play','playing','pause','ended'].forEach(function(t){
        document.addEventListener(t, send, true);
      });
    })();
    """

    override init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true                    // video plays inside the page
        cfg.mediaTypesRequiringUserActionForPlayback = []       // allow autoplay
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.websiteDataStore = .default()                       // persistent cookies/logins
        cfg.preferences.isElementFullscreenEnabled = true       // fullscreen button on web players
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"

        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: BrowserTab.mediaHook,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: true))
        cfg.userContentController = ucc

        webView = WKWebView(frame: .zero, configuration: cfg)
        super.init()

        ucc.add(WeakHandler(self), name: "media")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        if #available(iOS 16.4, *) { webView.isInspectable = true }

        observers = [
            webView.observe(\.title) { [weak self] w, _ in
                if let t = w.title, !t.isEmpty { self?.title = t }
            },
            webView.observe(\.url) { [weak self] w, _ in self?.urlString = w.url?.absoluteString ?? "" },
            webView.observe(\.estimatedProgress) { [weak self] w, _ in self?.progress = w.estimatedProgress },
            webView.observe(\.isLoading) { [weak self] w, _ in self?.isLoading = w.isLoading },
            webView.observe(\.canGoBack) { [weak self] w, _ in self?.canGoBack = w.canGoBack },
            webView.observe(\.canGoForward) { [weak self] w, _ in self?.canGoForward = w.canGoForward }
        ]
    }

    // MARK: Actions
    func load(_ url: URL) { lastRequested = url; errorMessage = nil; webView.load(URLRequest(url: url)) }
    func goHome() { load(URLResolver.home) }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func stop() { webView.stopLoading() }
    func reload() {
        errorMessage = nil
        if webView.url != nil { webView.reload() }
        else if let u = lastRequested { load(u) }
    }

    /// Runs a snippet against the first media element on the page (used by lock-screen / car controls).
    func mediaCommand(_ js: String) {
        webView.evaluateJavaScript("(function(){var m=document.querySelector('video,audio'); if(!m) return; \(js)})()")
    }

    // MARK: Media messages
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let d = m.body as? [String: Any], let state = d["state"] as? String else { return }
        MediaSession.shared.update(tab: self,
                                   playing: state == "playing",
                                   title: d["title"] as? String,
                                   duration: d["duration"] as? Double,
                                   position: d["position"] as? Double)
    }

    // MARK: WKNavigationDelegate
    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        let scheme = url.scheme?.lowercased() ?? ""
        if ["http", "https", "about", "blob", "data", "file"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            // tel:, mailto:, itms-apps:, custom app schemes… hand off to iOS
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        errorMessage = nil
        onVisit?(w.title ?? "", w.url?.absoluteString ?? "")
    }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { fail(e) }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { fail(e) }

    private func fail(_ error: Error) {
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        errorMessage = ns.localizedDescription
    }

    // MARK: WKUIDelegate — popups (window.open / target=_blank) open in a new tab
    func webView(_ w: WKWebView, createWebViewWith cfg: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { onOpenNewTab?(url) }
        return nil
    }

    // JS dialogs
    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame f: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: f.request.url?.host, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(a, fallback: completionHandler)
    }

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame f: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: f.request.url?.host, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(a, fallback: { completionHandler(false) })
    }

    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame f: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: f.request.url?.host, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(a.textFields?.first?.text) })
        present(a, fallback: { completionHandler(nil) })
    }

    private func present(_ vc: UIViewController, fallback: () -> Void) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let p = top?.presentedViewController { top = p }
        if let top { top.present(vc, animated: true) } else { fallback() }
    }
}
