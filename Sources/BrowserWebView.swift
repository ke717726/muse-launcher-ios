import SwiftUI
import UIKit
import WebKit

struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView
    var isActive: Bool = true

    // The representable vends a container, never the WKWebView
    // itself: WebViewStore rebuilds an account's web view in
    // place (blocked retry, proxy edit, eviction) and removes
    // the old instance from its superview. If the WKWebView
    // were the representable's view, SwiftUI would keep handing
    // back that detached old instance in updateUIView and the
    // replacement would never enter the view tree — a blank,
    // untappable page until the process is killed. The
    // container swaps its hosted subview whenever the instance
    // changes, so the new web view is always the one on screen.
    func makeUIView(context: Context) -> BrowserWebViewContainerView {
        let container = BrowserWebViewContainerView()
        container.host(webView, isActive: isActive)
        return container
    }

    func updateUIView(_ container: BrowserWebViewContainerView, context: Context) {
        container.host(webView, isActive: isActive)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: BrowserWebViewContainerView,
        context: Context
    ) -> CGSize? {
        // A plain container has no intrinsic size; always take
        // the full proposed area, exactly as the WKWebView did
        // when SwiftUI hosted it directly.
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleUIView(
        _ container: BrowserWebViewContainerView,
        coordinator: Void
    ) {
        container.unhost()
    }
}

/// Hosts exactly one WKWebView, pinned to its edges, and swaps
/// it when WebViewStore replaces the account's instance.
final class BrowserWebViewContainerView: UIView {
    /// Weak: the subview hierarchy retains the hosted web view,
    /// and WebViewStore owns its lifetime. Weak also means a
    /// discarded instance that deallocates (and whose address a
    /// replacement may reuse) never compares equal to the new
    /// instance, so the swap below cannot be fooled.
    private weak var hostedWebView: WKWebView?

    func host(_ webView: WKWebView, isActive: Bool) {
        if hostedWebView !== webView || webView.superview !== self {
            // Instance changed (rebuild), or the same instance
            // was pulled out externally (removeWebView calls
            // removeFromSuperview) and must be re-inserted.
            if let hostedWebView, hostedWebView !== webView,
               hostedWebView.superview === self {
                // Removing from the hierarchy also resigns any
                // first responder inside the outgoing page.
                hostedWebView.removeFromSuperview()
            }
            if webView.superview !== self {
                webView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(webView)
                // Pin to the container's edges, not its safe
                // area: the web view must keep receiving the
                // same safe-area insets it got when SwiftUI
                // hosted it directly.
                NSLayoutConstraint.activate([
                    webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                    webView.topAnchor.constraint(equalTo: topAnchor),
                    webView.bottomAnchor.constraint(equalTo: bottomAnchor)
                ])
            }
            hostedWebView = webView
            backgroundColor = webView.backgroundColor
            // Freshly hosted page never held the keyboard, so
            // set visibility directly without resigning input.
            webView.isHidden = !isActive
        } else if webView.isHidden == isActive {
            // Hidden web views stop compositing and cannot hold
            // first responder; instance/state preserved by
            // WebViewStore.
            webView.isHidden = !isActive
            if !isActive { webView.resignTextInputIfNeeded() }
        }
        // Mirror visibility on the container so an inactive
        // account's page is out of compositing and hit-testing
        // even between instance swaps.
        if isHidden == isActive {
            isHidden = !isActive
        }
    }

    func unhost() {
        // Detach only if the page is still ours: on an identity
        // change SwiftUI may host the same instance in the new
        // container before dismantling this one, and yanking it
        // back out would blank the visible page. The instance
        // itself stays alive in WebViewStore for reuse.
        if let hostedWebView, hostedWebView.superview === self {
            hostedWebView.removeFromSuperview()
        }
        hostedWebView = nil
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
    private var lastTerminationAt = Date.distantPast
    /// True between a WebContent termination (or manual recovery)
    /// and the next finish/failure, so failures during recovery
    /// re-show the recovery overlay instead of a black page.
    private var awaitingRecovery = false
    private var lastState: BrowserNavigationState?
    private var lastPublishAt = Date.distantPast
    private var pendingPublish: DispatchWorkItem?
    /// Called only when automatic recovery is exhausted or a
    /// recovery load fails — not on every termination, so the
    /// overlay never covers a page that is reloading fine.
    var onTerminated: ((UUID) -> Void)?
    /// Mirrors WebViewStore.loadBlockedReasons for this account
    /// (fail-closed proxy / cookie cleanup). While true, no
    /// recovery path here may navigate: reloading or loading
    /// home would go direct and defeat the block. Kept in sync
    /// by the store, which owns the reason.
    var loadBlocked = false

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
        guard let webView, !loadBlocked else {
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
        // KVO throttle: bucket progress, dedupe, max ~10/s while
        // loading — but only progress-only changes are throttled.
        // canGoBack/canGoForward/URL/isLoading changes publish
        // immediately, and a throttled progress value gets a
        // trailing publish so the final state is never dropped.
        state.progress = (state.progress * 20).rounded() / 20
        let now = Date()
        if state == lastState { return }
        if let last = lastState, state.isLoading,
           now.timeIntervalSince(lastPublishAt) < 0.1,
           last.isLoading, last.currentURL == state.currentURL,
           last.canGoBack == state.canGoBack,
           last.canGoForward == state.canGoForward {
            pendingPublish?.cancel()
            let work = DispatchWorkItem { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.pendingPublish = nil
                self.publishState(from: webView)
            }
            pendingPublish = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
            return
        }
        pendingPublish?.cancel()
        pendingPublish = nil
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
        } else if navigationAction.navigationType == .linkActivated {
            // Only a real user tap may hand a non-web scheme
            // (tel:, mailto:, another app) to the system. A page
            // redirect/script must never auto-open an external app
            // -- that escapes this account's proxy/data-store
            // isolation without the user choosing it.
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel)
        } else {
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
        awaitingRecovery = false
        finishRefreshing(for: webView)
        onFinish(accountID, webView.url)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        recoveryLoadFailed(error)
        finishRefreshing(for: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        recoveryLoadFailed(error)
        finishRefreshing(for: webView)
    }

    private func recoveryLoadFailed(_ error: Error) {
        // Cancelled loads are superseded navigations, not failures.
        guard awaitingRecovery,
              (error as NSError).code != NSURLErrorCancelled else { return }
        awaitingRecovery = false
        onTerminated?(accountID)
    }

    /// Manual recovery from the overlay: a failure of this load
    /// must bring the overlay back.
    func beginManualRecovery() {
        awaitingRecovery = true
        terminationCount = 0
        lastTerminationAt = .distantPast
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Fail-closed account: the blank page was withheld on
        // purpose. Auto-reloading (or loading home when url is
        // nil) would navigate direct, bypassing the unusable
        // proxy / cookie-replay block. The blocked overlay
        // already explains and offers retry via rebuild.
        guard !loadBlocked else {
            awaitingRecovery = false
            publishState(from: webView)
            return
        }
        let now = Date()
        // Terminations far apart are independent incidents; a
        // burst within a minute is a crash loop.
        if now.timeIntervalSince(lastTerminationAt) > 60 {
            terminationCount = 0
        }
        lastTerminationAt = now
        terminationCount += 1
        awaitingRecovery = true
        guard terminationCount <= 3 else {
            // Exhausted: stop auto-reloading (battery) and show
            // the manual recovery overlay instead of a black page.
            awaitingRecovery = false
            onTerminated?(accountID)
            publishState(from: webView)
            return
        }
        // Backoff 0.5s / 1s / 2s; overlay stays hidden while an
        // automatic reload is in flight.
        let delay = 0.5 * pow(2.0, Double(terminationCount - 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
            guard let self, let webView, self.webView === webView,
                  self.awaitingRecovery else { return }
            // Block may have been set during the backoff delay
            // (async cookie cleanup); re-check before navigating.
            guard !self.loadBlocked else {
                self.awaitingRecovery = false
                return
            }
            if webView.url != nil { webView.reload() }
            else { webView.load(URLRequest(url: WebViewStore.homeURL)) }
        }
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
        if URLPolicy.inAppSchemes.contains(scheme) {
            // Muse, sign-in and ordinary external popups all stay
            // inside this account's web view (the return bar
            // appears for external pages). Never auto-open Safari:
            // that would drop the per-account proxy and data-store
            // isolation and expose the real egress IP, including
            // for window.open calls the user never tapped. The
            // explicit "open in Safari" button remains available.
            webView.load(navigationAction.request)
        } else if navigationAction.navigationType == .linkActivated {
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
