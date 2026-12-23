import SwiftUI
import UIKit
import WebKit

struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // The WKWebView instance is owned and cached by WebViewStore.
        // Keeping update empty preserves page state when switching accounts.
    }
}

final class BrowserWebViewDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let accountID: UUID
    private let onStateChange: (UUID, BrowserNavigationState) -> Void
    private let onFinish: (UUID, URL?) -> Void
    private var observations: [NSKeyValueObservation] = []
    private weak var webView: WKWebView?
    private weak var refreshControl: UIRefreshControl?
    private var terminationCount = 0
    private var lastState: BrowserNavigationState?
    private var lastPublishAt = Date.distantPast
    var onTerminated: ((UUID) -> Void)?

    init(
        accountID: UUID,
        onStateChange: @escaping (UUID, BrowserNavigationState) -> Void,
        onFinish: @escaping (UUID, URL?) -> Void
    ) {
        self.accountID = accountID
        self.onStateChange = onStateChange
        self.onFinish = onFinish
        super.init()
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    func attach(to webView: WKWebView) {
        self.webView = webView
        webView.navigationDelegate = self
        webView.uiDelegate = self

        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(
            self,
            action: #selector(handleRefresh(_:)),
            for: .valueChanged
        )
        webView.scrollView.refreshControl = refreshControl
        self.refreshControl = refreshControl

        observations.forEach { $0.invalidate() }
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.url, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            }
        ]
        publishState(from: webView)
    }

    @objc private func handleRefresh(_ sender: UIRefreshControl) {
        guard let webView else {
            sender.endRefreshing()
            return
        }
        webView.reload()
    }

    private func publishState(from webView: WKWebView) {
        // KVO callbacks are not guaranteed to arrive on the main thread;
        // reading WKWebView properties off-main is unsafe. Hop first.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.publishState(from: webView)
            }
            return
        }
        var state = BrowserNavigationState(
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            isLoading: webView.isLoading,
            progress: webView.estimatedProgress,
            currentURL: webView.url
        )
        // KVO throttle: bucket progress, dedupe, max ~10/s while loading.
        state.progress = (state.progress * 20).rounded() / 20
        let now = Date()
        if state == lastState { return }
        if state.isLoading, now.timeIntervalSince(lastPublishAt) < 0.1,
           lastState?.isLoading == true, lastState?.currentURL == state.currentURL { return }
        lastState = state
        lastPublishAt = now
        onStateChange(accountID, state)
    }

    private func finishRefreshing(for webView: WKWebView) {
        refreshControl?.endRefreshing()
        publishState(from: webView)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if URLPolicy.inAppSchemes.contains(scheme) {
            // Same-page navigation stays in-app even to external sites;
            // the return bar appears for non-Muse, non-auth pages.
            decisionHandler(.allow)
        } else {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        publishState(from: webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        publishState(from: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        terminationCount = 0
        finishRefreshing(for: webView)
        onFinish(accountID, webView.url)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        finishRefreshing(for: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        finishRefreshing(for: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        terminationCount += 1
        onTerminated?(accountID)
        // Always attempt recovery; UI also shows a manual reload button
        // instead of leaving a black page after N failures.
        if webView.url != nil { webView.reload() }
        else { webView.load(URLRequest(url: WebViewStore.homeURL)) }
        publishState(from: webView)
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        if URLPolicy.isMuseHost(url.host) || URLPolicy.isAuthHost(url.host) {
            // Muse and sign-in popups stay inside this account's data store.
            webView.load(navigationAction.request)
        } else if scheme == "http" || scheme == "https" {
            // Ordinary external links open in the system browser.
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        } else if URLPolicy.inAppSchemes.contains(scheme) {
            webView.load(navigationAction.request)
        } else {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        guard let presenter = topViewController(from: webView),
              !(presenter is UIAlertController) else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler()
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let presenter = topViewController(from: webView),
              !(presenter is UIAlertController) else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            completionHandler(false)
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(true)
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        guard let presenter = topViewController(from: webView),
              !(presenter is UIAlertController) else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { textField in
            textField.text = defaultText
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        if URLPolicy.isMediaTrustedHost(origin.host) {
            decisionHandler(.grant)
        } else {
            decisionHandler(.prompt)
        }
    }

    private func topViewController(from webView: WKWebView) -> UIViewController? {
        guard var topViewController = webView.window?.rootViewController else {
            return nil
        }
        while let presentedViewController = topViewController.presentedViewController {
            topViewController = presentedViewController
        }
        return topViewController
    }
}
