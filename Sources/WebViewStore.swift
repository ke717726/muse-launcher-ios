import Combine
import CryptoKit
import Foundation
import UIKit
import WebKit

struct BrowserNavigationState: Equatable {
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress = 0.0
    var currentURL: URL?

    var isExternalPage: Bool {
        URLPolicy.isExternalPage(currentURL)
    }
}

/// Owns one cached WKWebView per activated account. Switching accounts
/// keeps page state; the account list order in the UI is independent.
@MainActor
final class WebViewStore: ObservableObject {
    /// Per-account navigation state, deliberately NOT @Published:
    /// progress callbacks fire at high frequency for every live
    /// account, and publishing the whole dictionary redrew the
    /// entire ContentView (toolbar included) on each tick. Only
    /// the selected account's state is published below; other
    /// accounts remain readable via navigationState(for:).
    private var navigationStates: [UUID: BrowserNavigationState] = [:]
    @Published private(set) var selectedNavigationState = BrowserNavigationState()
    @Published private(set) var terminatedAccountIDs: Set<UUID> = []
    /// Why an account's first load was withheld (fail-closed proxy
    /// / pending-cookie cleanup failure). Set in makeWebView,
    /// cleared once a load is actually issued; the UI overlays
    /// the reason with retry / edit-proxy actions instead of
    /// leaving a silent blank page.
    @Published private(set) var loadBlockedReasons: [UUID: LoadBlockedReason] = [:]
    private var recentAccountIDs: [UUID] = []
    private var resumeURLs: [UUID: URL] = [:]
    /// Latest explicit load requested while the account could not
    /// navigate yet (pending-cookie cleanup in flight, load
    /// blocked, or no live web view). Latest wins; mirrored into
    /// resumeURLs so a rebuild/retry lands on it instead of home.
    /// Consumed by the makeWebView initial-load task once the
    /// account is allowed to navigate.
    private var queuedLoadURLs: [UUID: URL] = [:]
    /// Accounts whose current web view is still inside the
    /// pending-cookie gate before its first navigation. load()
    /// queues during this window instead of navigating around
    /// the cookie timing.
    private var initialLoadPending: Set<UUID> = []
    /// Live web-view cap, adaptive to physical memory: <=3 GiB
    /// devices keep only the foreground page (a second WebContent
    /// process is what gets the app jetsammed there), larger
    /// devices keep current + most recent.
    static var maxLiveWebViews: Int {
        ProcessInfo.processInfo.physicalMemory <= 3 * 1024 * 1024 * 1024 ? 1 : 2
    }

    enum LoadBlockedReason: Equatable {
        case proxyUnusable
        case cookieCleanupFailed

        var localizationKey: String {
            switch self {
            case .proxyUnusable: return "load_blocked_proxy"
            case .cookieCleanupFailed: return "load_blocked_cookie"
            }
        }
    }

    private var webViews: [UUID: WKWebView] = [:]
    private var delegates: [UUID: BrowserWebViewDelegate] = [:]
    /// Hash of the proxy settings+password each live web view was built
    /// with; a mismatch forces a rebuild so the new proxy takes effect.
    private var appliedProxyFingerprints: [UUID: String] = [:]
    /// Incremented by explicit loads so a pending initial navigation
    /// cannot overwrite a conversation the user just opened.
    private var loadGenerations: [UUID: Int] = [:]
    private var taskProbeDeferred = false
    /// Account whose page currently has auto-approve / task probe
    /// started by applyAutoApprove/applyTaskProbe, so applying
    /// only ever touches the selected account plus the previously
    /// applied one instead of evaluating JS in every web view.
    private var autoApproveAppliedAccountID: UUID?
    private var taskProbeAppliedAccountID: UUID?
    /// Page-finished account whose probe restart was deferred for
    /// the keyboard; replayed when the deferred apply runs.
    private var taskProbePendingRestartID: UUID?
    private var memoryWarningObserver: NSObjectProtocol?

    /// Set by the UI layer whenever theme / auto-approve / selection change.
    var themeDark: Bool = false {
        didSet { if oldValue != themeDark { applyThemeToAll() } }
    }
    var autoApproveLevel: Int = 0 {
        didSet { if oldValue != autoApproveLevel { applyAutoApprove() } }
    }
    var selectedAccountID: UUID? {
        didSet {
            guard oldValue != selectedAccountID else { return }
            if let old = oldValue, let previous = webViews[old] {
                previous.resignTextInputIfNeeded()
            }
            publishSelectedNavigationState()
            applyAutoApprove(); applyTaskProbe()
        }
    }

    /// Republishes the selected account's stored navigation state
    /// (empty when nothing is selected / it has no state yet).
    private func publishSelectedNavigationState() {
        let state = selectedAccountID.flatMap { navigationStates[$0] }
            ?? BrowserNavigationState()
        if selectedNavigationState != state {
            selectedNavigationState = state
        }
    }

    private func setLoadBlockedReason(_ reason: LoadBlockedReason?, for accountID: UUID) {
        if loadBlockedReasons[accountID] != reason {
            loadBlockedReasons[accountID] = reason
        }
        // Mirror onto the delegate so its termination/refresh
        // recovery paths fail closed too, not just load().
        delegates[accountID]?.loadBlocked = reason != nil
    }
    var taskBoardEnabled: Bool = false {
        didSet { if oldValue != taskBoardEnabled { applyTaskProbe() } }
    }
    /// Called after a page finishes loading (login-state refresh etc.).
    var onPageFinished: ((UUID) -> Void)?

    static let homeURL = URLPolicy.homeURL
    static let safariUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"

    func webView(for account: Account) -> WKWebView {
        touch(account.id)
        if let existingWebView = webViews[account.id] {
            if appliedProxyFingerprints[account.id] == proxyFingerprint(for: account) {
                return existingWebView
            }
            // Proxy changed: rebuild so the new configuration is set on
            // the data store before the replacement web view loads.
            let resumeURL = existingWebView.url
                ?? queuedLoadURLs[account.id] ?? resumeURLs[account.id]
            removeWebView(for: account.id)
            return makeWebView(for: account, initialURL: resumeURL ?? Self.homeURL)
        }
        return makeWebView(for: account, initialURL: resumeURLs[account.id] ?? Self.homeURL)
    }

    /// Tears down every non-selected live web view whose applied
    /// proxy fingerprint no longer matches its account's current
    /// configuration (endpoint, password or forceProxy). The
    /// selected account is left for `webView(for:)` to rebuild in
    /// place; a background page must not keep loading under the
    /// old configuration (e.g. direct after forceProxy was just
    /// switched on) until the user happens to select it. The
    /// resume URL is kept, so selecting it later rebuilds with
    /// the new configuration on the same page. Evicted accounts
    /// have no live view and need nothing.
    func invalidateStaleProxyWebViews(accounts: [Account]) {
        for account in accounts where account.id != selectedAccountID {
            guard let webView = webViews[account.id],
                  appliedProxyFingerprints[account.id]
                    != proxyFingerprint(for: account) else {
                continue
            }
            if let url = webView.url { resumeURLs[account.id] = url }
            removeWebView(for: account.id)
            recentAccountIDs.removeAll { $0 == account.id }
        }
    }

    private func touch(_ id: UUID) {
        recentAccountIDs.removeAll { $0 == id }
        recentAccountIDs.append(id)
    }

    /// Live WebContent processes this store is responsible for:
    /// cached account pages plus the hidden Meta identity probe
    /// while it runs (it is a real web view even though it never
    /// enters webViews).
    private var liveWebViewCount: Int {
        webViews.count + (hiddenMetaReservation == nil ? 0 : 1)
    }

    /// Keep only current + most recent web view live (iOS 17 memory).
    /// The hidden Meta probe counts against the cap: creating a
    /// page while it runs evicts a non-selected page to make room,
    /// and if only protected pages remain the expendable probe is
    /// cancelled rather than exceeding the cap.
    private func evictExcessWebViews(keeping keepID: UUID) {
        while liveWebViewCount > Self.maxLiveWebViews {
            guard let victim = recentAccountIDs.first(where: { $0 != keepID && $0 != selectedAccountID && webViews[$0] != nil }) else {
                if hiddenMetaReservation != nil {
                    cancelHiddenMeta(reason: "live-webview-cap")
                }
                break
            }
            if let url = webViews[victim]?.url { resumeURLs[victim] = url }
            removeWebView(for: victim)
            recentAccountIDs.removeAll { $0 == victim }
        }
    }

    func recoverWebView(for account: Account) {
        // Fail-closed: recovery must not navigate around the
        // blocked overlay (retry there rebuilds instead).
        guard loadBlockedReasons[account.id] == nil else { return }
        // First navigation is still gated on pending-cookie
        // cleanup: queue the recovery target for that task
        // instead of navigating around the cookie timing.
        if initialLoadPending.contains(account.id) {
            let target = queuedLoadURLs[account.id]
                ?? resumeURLs[account.id] ?? Self.homeURL
            queuedLoadURLs[account.id] = target
            resumeURLs[account.id] = target
            return
        }
        terminatedAccountIDs.remove(account.id)
        delegates[account.id]?.beginManualRecovery()
        if let webView = webViews[account.id] {
            if webView.url != nil { webView.reload() }
            else { webView.load(URLRequest(url: resumeURLs[account.id] ?? Self.homeURL)) }
        } else {
            _ = webView(for: account)
            delegates[account.id]?.beginManualRecovery()
        }
    }

    /// Forces a rebuild (e.g. after a proxy edit) preserving the page.
    @discardableResult
    func rebuildWebView(for account: Account) -> WKWebView {
        // A blocked page never loaded, so its web view URL is nil:
        // fall back to the queued/resume target (the initial URL
        // saved when the block was set, or a load requested while
        // blocked) instead of dropping the user back home.
        let resumeURL = webViews[account.id]?.url
            ?? queuedLoadURLs[account.id] ?? resumeURLs[account.id]
        removeWebView(for: account.id)
        return makeWebView(for: account, initialURL: resumeURL ?? Self.homeURL)
    }

    private func proxyFingerprint(for account: Account) -> String {
        // forceProxy is part of the fingerprint: toggling it with
        // no proxy settings must still rebuild, or the existing
        // direct web view would keep loading fail-open.
        let material = (account.proxySettings?.fingerprintMaterial(
            password: ProxyCredentialStore.password(for: account.id)
        ) ?? "direct") + "|force=\(account.forceProxy)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func makeWebView(for account: Account, initialURL: URL) -> WKWebView {
        if memoryWarningObserver == nil {
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // The hidden identity probe is expendable:
                    // abandon it first under memory pressure.
                    self.cancelHiddenMeta(reason: "memory-warning")
                    // Shed every non-selected web view under pressure.
                    for id in Array(self.webViews.keys) where id != self.selectedAccountID {
                        if let url = self.webViews[id]?.url { self.resumeURLs[id] = url }
                        self.removeWebView(for: id)
                        self.recentAccountIDs.removeAll { $0 == id }
                    }
                }
            }
        }
        let configuration = WKWebViewConfiguration()
        // iOS 17+ persistent, per-account website data store. Cookies,
        // local storage, IndexedDB and cache are isolated by account UUID.
        // MainActor only: creating a data store off-main traps in WebKit.
        let dataStore = WKWebsiteDataStore(forIdentifier: account.id)
        var proxyUsable = true
        if let settings = account.proxySettings {
            if let proxy = settings.makeConfiguration(
                password: ProxyCredentialStore.password(for: account.id)
            ) {
                dataStore.proxyConfigurations = [proxy]
            } else {
                // Configured but unusable proxy: fail closed by not
                // navigating at all rather than silently going direct.
                proxyUsable = false
                dataStore.proxyConfigurations = []
                setLoadBlockedReason(.proxyUnusable, for: account.id)
                // Persist where this page was headed so fixing the
                // proxy and retrying returns there, not home. A
                // queued explicit load is newer and wins.
                resumeURLs[account.id] = queuedLoadURLs[account.id] ?? initialURL
            }
        } else if account.forceProxy {
            // forceProxy with no proxy configured: fail closed
            // exactly like an unusable proxy. Loading direct here
            // would silently expose the real IP the user asked to
            // hide; block with the same reason/overlay instead.
            proxyUsable = false
            dataStore.proxyConfigurations = []
            setLoadBlockedReason(.proxyUnusable, for: account.id)
            resumeURLs[account.id] = queuedLoadURLs[account.id] ?? initialURL
        } else {
            dataStore.proxyConfigurations = []
        }
        appliedProxyFingerprints[account.id] = proxyFingerprint(for: account)
        configuration.websiteDataStore = dataStore
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        installUserScripts(on: configuration.userContentController)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.safariUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.overrideUserInterfaceStyle = themeDark ? .dark : .light
        webView.backgroundColor = themeBackgroundColor
        webView.isOpaque = true

        let delegate = BrowserWebViewDelegate(
            accountID: account.id,
            onStateChange: { [weak self] accountID, state in
                Task { @MainActor in
                    guard let self else { return }
                    if self.navigationStates[accountID] != state {
                        self.navigationStates[accountID] = state
                        // Only the selected account is published;
                        // background progress ticks stay silent.
                        if accountID == self.selectedAccountID {
                            self.publishSelectedNavigationState()
                        }
                    }
                }
            },
            onFinish: { [weak self] accountID, _ in
                Task { @MainActor in
                    self?.handlePageFinished(accountID: accountID)
                }
            }
        )
        delegate.onTerminated = { [weak self] id in Task { @MainActor in self?.terminatedAccountIDs.insert(id) } }
        // Block may already be set (unusable proxy) before the
        // delegate exists; later changes sync via the setter.
        // Until the initial-load task below issues the first
        // navigation, the delegate stays fail-closed either way:
        // termination/refresh recovery must not navigate around
        // the pending-cookie gate. The task clears this via
        // setLoadBlockedReason(nil) when it loads, or keeps it
        // set with a reason when blocked.
        delegate.loadBlocked = true
        delegates[account.id] = delegate
        webViews[account.id] = webView
        evictExcessWebViews(keeping: account.id)
        delegate.attach(to: webView)

        // Re-inject pending imported session cookies before first
        // navigation; if they cannot be cleared afterwards, do not
        // navigate (replay protection from the reference design).
        let accountID = account.id
        let generation = loadGenerations[accountID] ?? 0
        initialLoadPending.insert(accountID)
        Task { @MainActor in
            let cleared = await CredentialService.applyPendingCookies(for: accountID)
            // A newer web view superseded this one; it owns the
            // pending/blocked state now. (Explicit loads during
            // the pending window queue instead of bumping the
            // generation, so they never supersede this task.)
            guard (self.loadGenerations[accountID] ?? 0) == generation,
                  self.webViews[accountID] === webView else { return }
            self.initialLoadPending.remove(accountID)
            if !cleared {
                // Pending imported cookies could not be cleared:
                // navigating would risk replay, so stay blocked
                // (proxy reason, if any, takes precedence). Save
                // the target so the retry rebuild lands on it.
                if proxyUsable {
                    self.setLoadBlockedReason(.cookieCleanupFailed, for: accountID)
                }
                self.resumeURLs[accountID] =
                    self.queuedLoadURLs[accountID] ?? initialURL
                return
            }
            guard proxyUsable else {
                self.resumeURLs[accountID] =
                    self.queuedLoadURLs[accountID] ?? initialURL
                return
            }
            self.setLoadBlockedReason(nil, for: accountID)
            // A load queued while pending/blocked (including one
            // requested in the window after a fixing rebuild but
            // before this task cleared the old reason) wins over
            // the initial URL and is not swallowed.
            let target = self.queuedLoadURLs.removeValue(forKey: accountID)
                ?? initialURL
            self.resumeURLs[accountID] = target
            webView.load(URLRequest(url: target))
        }
        return webView
    }

    func existingWebView(for accountID: UUID) -> WKWebView? {
        webViews[accountID]
    }

    func navigationState(for accountID: UUID) -> BrowserNavigationState {
        navigationStates[accountID] ?? BrowserNavigationState()
    }

    func removeWebView(for accountID: UUID) {
        if let webView = webViews.removeValue(forKey: accountID) {
            webView.stopLoading()
            webView.evaluateJavaScript(InjectedScripts.autoApproveStopScript, completionHandler: nil)
            webView.evaluateJavaScript(InjectedScripts.taskProbeStopScript, completionHandler: nil)
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }
        delegates.removeValue(forKey: accountID)
        terminatedAccountIDs.remove(accountID)
        navigationStates.removeValue(forKey: accountID)
        if accountID == selectedAccountID {
            publishSelectedNavigationState()
        }
        appliedProxyFingerprints.removeValue(forKey: accountID)
        assistantAvatarLastProbeAt.removeValue(forKey: accountID)
        if autoApproveAppliedAccountID == accountID {
            autoApproveAppliedAccountID = nil
        }
        if taskProbeAppliedAccountID == accountID {
            taskProbeAppliedAccountID = nil
        }
        if taskProbePendingRestartID == accountID {
            taskProbePendingRestartID = nil
        }
        // The pending initial-load task for the removed view
        // aborts on its generation/identity guard; a queued load
        // survives as the resume target for the next creation.
        initialLoadPending.remove(accountID)
        loadGenerations[accountID] = (loadGenerations[accountID] ?? 0) + 1
    }

    /// Full per-account teardown for account deletion: the live
    /// web view plus every resume/recent/terminated/navigation/
    /// fingerprint/load-generation/avatar/identity trace, so a
    /// deleted account leaves nothing behind (and a re-created
    /// account with a recycled UUID inherits no stale gating).
    /// Plain eviction/rebuild must use removeWebView instead:
    /// those keep resume URL, identity gating and blocked reason.
    func forgetAccount(id accountID: UUID) {
        if hiddenMetaReservation?.accountID == accountID {
            cancelHiddenMeta(reason: "account-removed")
        }
        removeWebView(for: accountID)
        resumeURLs.removeValue(forKey: accountID)
        queuedLoadURLs.removeValue(forKey: accountID)
        initialLoadPending.remove(accountID)
        recentAccountIDs.removeAll { $0 == accountID }
        setLoadBlockedReason(nil, for: accountID)
        loadGenerations.removeValue(forKey: accountID)
        assistantAvatarLastProbeAt.removeValue(forKey: accountID)
        assistantAvatarInFlight.remove(accountID)
        assistantAvatarSummaries.removeValue(forKey: accountID)
        identityLastProbeAt.removeValue(forKey: accountID)
        identityProbedThisLaunch.remove(accountID)
        identityFetchDoneThisLaunch.remove(accountID)
        identitySettingsDoneThisLaunch.remove(accountID)
        identityRSCDoneThisLaunch.remove(accountID)
        identityPageScriptDoneThisLaunch.remove(accountID)
        identityIndexedDBDoneThisLaunch.remove(accountID)
        identityMetaPageProbedThisLaunch.remove(accountID)
        identityMetaFallbackDoneThisLaunch.remove(accountID)
        identityMetaFallbackResults.removeValue(forKey: accountID)
        identityProbeInFlight.remove(accountID)
        identitySourceFailures.removeValue(forKey: accountID)
        identitySourceNextRetryAt.removeValue(forKey: accountID)
        identityLastLoginState.removeValue(forKey: accountID)
        identityPageNotReadyRetries.removeValue(forKey: accountID)
        identityRetryTasks.removeValue(forKey: accountID)?.cancel()
        identityRetryFireAt.removeValue(forKey: accountID)
        UserDefaults.standard.removeObject(
            forKey: metaIdentityLocationKey(accountID)
        )
        if selectedAccountID == accountID {
            selectedAccountID = nil
        }
    }

    // MARK: - Theme / auto-approve application

    private func handlePageFinished(accountID: UUID) {
        terminatedAccountIDs.remove(accountID)
        // No theme re-injection here: the atDocumentEnd user
        // script already applied it to this document, and
        // applyThemeToAll replaces that script (not just the
        // current document) when the theme changes, so it
        // cannot go stale. Re-evaluating on every page finish
        // was redundant JS on the hot path.
        // Restart only matters if the finished page is the
        // selected one (navigation wiped its injected scripts);
        // the apply functions no-op for background finishes.
        applyAutoApprove(restarting: accountID)
        applyTaskProbe(restarting: accountID)
        onPageFinished?(accountID)
    }

    private var themeBackgroundColor: UIColor {
        themeDark
            ? UIColor(red: 0.05, green: 0.055, blue: 0.067, alpha: 1)
            : UIColor(red: 0.957, green: 0.965, blue: 0.976, alpha: 1)
    }

    /// (Re)installs the persistent user scripts with the
    /// current theme baked in. The theme script runs at
    /// documentEnd on every navigation, so it must be
    /// replaced when the theme changes — evaluating the new
    /// theme into the current document alone leaves the old
    /// script to write the stale class/colorScheme/cookie
    /// back on the next navigation or refresh.
    private func installUserScripts(on controller: WKUserContentController) {
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(
            source: InjectedScripts.imeTrackerScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Apply the current theme as early as possible on each document.
        controller.addUserScript(WKUserScript(
            source: InjectedScripts.themeScript(dark: themeDark),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
    }

    private func applyThemeToAll() {
        for (_, webView) in webViews {
            webView.overrideUserInterfaceStyle = themeDark ? .dark : .light
            webView.backgroundColor = themeBackgroundColor
            // Future documents: replace the baked-in theme script.
            installUserScripts(on: webView.configuration.userContentController)
            // Current document: apply immediately.
            webView.evaluateJavaScript(
                InjectedScripts.themeScript(dark: themeDark),
                completionHandler: nil
            )
        }
    }

    /// L1 runs only on the currently selected (foreground)
    /// account. Touches at most two web views: stops the
    /// previously applied account when it is no longer desired,
    /// starts the selected one when newly desired or when its
    /// page just finished (restarting: navigation wiped the
    /// injected script). All other web views are left alone.
    private func applyAutoApprove(restarting restartedID: UUID? = nil) {
        let desiredID = autoApproveLevel >= 1 ? selectedAccountID : nil
        if let appliedID = autoApproveAppliedAccountID, appliedID != desiredID {
            webViews[appliedID]?.evaluateJavaScript(
                InjectedScripts.autoApproveStopScript,
                completionHandler: nil
            )
            autoApproveAppliedAccountID = nil
        }
        guard let desiredID, let webView = webViews[desiredID] else {
            if desiredID == nil { autoApproveAppliedAccountID = nil }
            return
        }
        if autoApproveAppliedAccountID != desiredID || restartedID == desiredID {
            webView.evaluateJavaScript(
                InjectedScripts.autoApproveStartScript,
                completionHandler: nil
            )
            autoApproveAppliedAccountID = desiredID
        }
    }

    /// Same targeted shape as applyAutoApprove: probe runs on
    /// the selected account only, stopping just the previously
    /// applied account instead of evaluating JS everywhere.
    /// (TaskBoard/workflow snapshot probes start the probe on
    /// their own accounts directly and are unaffected.)
    private func applyTaskProbe(restarting restartedID: UUID? = nil) {
        if KeyboardActivityCenter.shared.isVisible, taskBoardEnabled {
            if let restartedID { taskProbePendingRestartID = restartedID }
            if taskProbeDeferred { return }
            taskProbeDeferred = true
            Task { @MainActor [weak self] in
                await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 30)
                guard let self else { return }
                self.taskProbeDeferred = false
                let pending = self.taskProbePendingRestartID
                self.taskProbePendingRestartID = nil
                self.applyTaskProbe(restarting: pending)
            }
            return
        }
        taskProbeDeferred = false
        taskProbePendingRestartID = nil
        let desiredID = taskBoardEnabled ? selectedAccountID : nil
        if let appliedID = taskProbeAppliedAccountID, appliedID != desiredID {
            webViews[appliedID]?.evaluateJavaScript(
                InjectedScripts.taskProbeStopScript,
                completionHandler: nil
            )
            taskProbeAppliedAccountID = nil
        }
        guard let desiredID, let webView = webViews[desiredID] else {
            if desiredID == nil { taskProbeAppliedAccountID = nil }
            return
        }
        if taskProbeAppliedAccountID != desiredID || restartedID == desiredID {
            webView.evaluateJavaScript(
                InjectedScripts.taskProbeStartScript,
                completionHandler: nil
            )
            taskProbeAppliedAccountID = desiredID
        }
    }

    // MARK: - Page queries (all MainActor; web views never leave it)

    struct ConversationScan {
        var threads: [ScannedThread] = []
        var pageNotFound = false
        var currentURLString: String?
    }

    func scanConversations(accountID: UUID) async -> ConversationScan {
        guard let webView = webViews[accountID] else { return ConversationScan() }
        let current = webView.url?.absoluteString
        guard let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.conversationScanScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ConversationScan(currentURLString: current)
        }
        var scan = ConversationScan(currentURLString: current)
        scan.pageNotFound = object["pageNotFound"] as? Bool ?? false
        if let items = object["threads"] as? [[String: Any]] {
            scan.threads = items.compactMap { item in
                guard let url = item["url"] as? String, !url.isEmpty else { return nil }
                return ScannedThread(
                    title: String((item["title"] as? String ?? "").prefix(120)),
                    urlString: url
                )
            }
        }
        return scan
    }

    struct CurrentPageInfo {
        var title: String = ""
        var urlString: String = ""
        var selectedText: String = ""
    }

    func currentPageInfo(accountID: UUID) async -> CurrentPageInfo {
        guard let webView = webViews[accountID] else { return CurrentPageInfo() }
        var info = CurrentPageInfo(
            title: webView.title ?? "",
            urlString: webView.url?.absoluteString ?? "",
            selectedText: ""
        )
        if let raw = try? await webView.evaluateJavaScript(
               InjectedScripts.currentPageInfoScript
           ),
           let json = raw as? String,
           let data = json.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            info.title = String((object["title"] as? String ?? info.title).prefix(200))
            info.urlString = String((object["url"] as? String ?? info.urlString).prefix(2048))
            info.selectedText = String((object["selectedText"] as? String ?? "").prefix(8000))
        }
        return info
    }

    /// Fills the account page composer without sending. Retries briefly
    /// while the page is still loading/hydrating.
    func fillComposer(accountID: UUID, text: String) async -> Bool {
        guard let webView = webViews[accountID] else { return false }
        for attempt in 0..<12 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            while KeyboardActivityCenter.shared.isVisible, !Task.isCancelled {
                await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 5)
            }
            if let raw = try? await webView.evaluateJavaScript(
                   InjectedScripts.fillComposerScript(text: text)
               ),
               (raw as? String) == "filled" {
                return true
            }
        }
        return false
    }

    /// Feeds a file into the account page as a composer attachment via
    /// chunked base64 + DataTransfer (see InjectedScripts). Retries
    /// the assemble step briefly while the page hydrates; chunks are
    /// re-sent if a navigation wiped them. Never sends the message.
    /// Returns the script's verdict: "input"/"drop"/"paste" on a
    /// claimed success, nil when the page would not take the file.
    func feedFile(
        accountID: UUID,
        fileName: String,
        mimeType: String,
        data: Data
    ) async -> String? {
        guard let webView = webViews[accountID],
              Int64(data.count) <= SharedSpaceStore.maxFeedSize else {
            return nil
        }
        // Raw chunk size is a multiple of 3 so base64 chunks join
        // without padding in the middle.
        let chunkSize = 384 * 1024
        for round in 0..<3 {
            if round > 0 {
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
            guard webViews[accountID] === webView,
                  let host = webView.url?.host,
                  URLPolicy.isMuseHost(host) else {
                continue
            }
            let began = try? await webView.evaluateJavaScript(
                InjectedScripts.feedBeginScript
            )
            guard (began as? String) == "ready" else { continue }
            var sent = true
            var offset = 0
            while offset < data.count {
                while KeyboardActivityCenter.shared.isVisible, !Task.isCancelled {
                    await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 5)
                }
                let end = min(offset + chunkSize, data.count)
                let chunk = data.subdata(in: offset..<end)
                let result = try? await webView.evaluateJavaScript(
                    InjectedScripts.feedAppendScript(
                        base64Chunk: chunk.base64EncodedString()
                    )
                )
                if (result as? String) != "ok" {
                    sent = false
                    break
                }
                offset = end
            }
            guard sent else { continue }
            for attempt in 0..<6 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
                guard webViews[accountID] === webView else { break }
                let verdict = try? await webView.evaluateJavaScript(
                    InjectedScripts.feedAssembleScript(
                        fileName: fileName,
                        mimeType: mimeType
                    )
                )
                if let verdict = verdict as? String,
                   ["input", "drop", "paste"].contains(verdict) {
                    return verdict
                }
                // "notfound" may just mean the upload control has not
                // rendered yet; chunks stay in the page for the retry
                // unless a navigation cleared them (then re-send).
                let alive = try? await webView.evaluateJavaScript(
                    "window.__museFeedChunks ? window.__museFeedChunks.length : -1"
                )
                if (alive as? NSNumber)?.intValue ?? -1 <= 0 {
                    break
                }
            }
        }
        _ = try? await webView.evaluateJavaScript(InjectedScripts.feedCleanupScript)
        return nil
    }

    // MARK: - Workflow dispatch (MainActor only, like everything here)

    struct WorkflowPageSnapshot {
        var status: AccountTaskStatus = .unknown
        var assistantText: String = ""
        var assistantCount: Int = 0
        var lastCodeText: String = ""
        var composerLength: Int = 0
        var urlString: String = ""
    }

    enum WorkflowSendOutcome: Equatable {
        case sent
        /// The send gate refused (cancel/delete/non-active run)
        /// before the send completed; aborted immediately. A click
        /// already made before the gate refused cannot be retracted.
        case cancelled
        /// Composer holds an unrelated user draft; nothing was sent.
        case composerDraft
        case notActivated
        case notMusePage
        case composerNotFound
        case sendNotConfirmed
    }

    /// Installs the task probe (idempotent) and reads one workflow
    /// snapshot. Returns nil when the account has no live web view.
    func workflowSnapshot(accountID: UUID) async -> WorkflowPageSnapshot? {
        guard let webView = webViews[accountID] else { return nil }
        _ = try? await webView.evaluateJavaScript(InjectedScripts.taskProbeStartScript)
        guard webViews[accountID] === webView,
              let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.workflowSnapshotScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return WorkflowPageSnapshot(urlString: webView.url?.absoluteString ?? "")
        }
        var snapshot = WorkflowPageSnapshot()
        snapshot.status = AccountTaskStatus(rawValue: object["status"] as? String ?? "")
            ?? .unknown
        snapshot.assistantText = String((object["assistantText"] as? String ?? "").prefix(80_000))
        snapshot.assistantCount = (object["assistantCount"] as? NSNumber)?.intValue ?? 0
        snapshot.lastCodeText = String((object["lastCodeText"] as? String ?? "").prefix(80_000))
        snapshot.composerLength = (object["composerLength"] as? NSNumber)?.intValue ?? 0
        snapshot.urlString = String((object["url"] as? String ?? "").prefix(2_048))
        return snapshot
    }

    /// Fills the composer with exactly `text` and clicks send, then
    /// verifies the send took effect (composer cleared, activity
    /// started, or a new message appeared). Retries the fill/click
    /// briefly while the page hydrates. Never destroys a user draft.
    ///
    /// `sendGate` is awaited at entry, before every fill attempt,
    /// before every click attempt, and after every internal `await`
    /// before its result is acted on, so a cancel/delete landing
    /// anywhere inside this call (not just before it) aborts with
    /// `.cancelled` before the next fill/click; a pause blocks
    /// inside the gate until it lifts. The default gate always
    /// passes, for callers with no run to cancel.
    func workflowSend(
        accountID: UUID,
        text: String,
        sendGate: @MainActor () async -> Bool = { true }
    ) async -> WorkflowSendOutcome {
        guard await sendGate() else { return .cancelled }
        guard let webView = webViews[accountID] else { return .notActivated }
        guard let host = webView.url?.host, URLPolicy.isMuseHost(host) else {
            return .notMusePage
        }
        let baseline = await workflowSnapshot(accountID: accountID)
        var filled = false
        for attempt in 0..<14 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            // Gate after the baseline/sleep await, immediately
            // before this fill attempt touches the composer.
            guard await sendGate() else { return .cancelled }
            guard webViews[accountID] === webView else { return .notActivated }
            let raw = try? await webView.evaluateJavaScript(
                InjectedScripts.workflowFillScript(text: text)
            )
            // Gate after the fill await before acting on its
            // result (retrying, or proceeding to the click loop).
            guard await sendGate() else { return .cancelled }
            switch raw as? String {
            case "filled":
                filled = true
            case "draft":
                return .composerDraft
            default:
                continue
            }
            break
        }
        guard filled else { return .composerNotFound }

        var clicked = false
        for attempt in 0..<16 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // Gate after the fill/sleep await, immediately before
            // this click attempt can send the message.
            guard await sendGate() else { return .cancelled }
            guard webViews[accountID] === webView else { return .notActivated }
            let raw = try? await webView.evaluateJavaScript(
                InjectedScripts.workflowSendScript
            )
            // Gate after the click await before acting on its
            // result (retrying, or entering verification). A click
            // that already landed cannot be retracted, but a
            // refused gate still aborts here as `.cancelled`.
            guard await sendGate() else { return .cancelled }
            if (raw as? String) == "clicked" {
                clicked = true
                break
            }
        }
        guard clicked else { return .sendNotConfirmed }

        // Verify: composer cleared, probe running, or message count grew.
        for _ in 0..<24 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard await sendGate() else { return .cancelled }
            while KeyboardActivityCenter.shared.isVisible, !Task.isCancelled {
                await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 5)
            }
            guard await sendGate() else { return .cancelled }
            guard webViews[accountID] === webView else { return .notActivated }
            guard let snapshot = await workflowSnapshot(accountID: accountID) else {
                continue
            }
            // Gate after the snapshot await before reporting
            // `.sent`. A pause waited out here cannot unsend a
            // click the snapshot already confirmed.
            guard await sendGate() else { return .cancelled }
            if snapshot.composerLength == 0
                || snapshot.status == .running
                || snapshot.status == .waitingApproval
                || snapshot.assistantCount > (baseline?.assistantCount ?? 0) {
                return .sent
            }
        }
        return .sendNotConfirmed
    }

    func load(accountID: UUID, url: URL) {
        // Cannot navigate yet — fail-closed block (unusable proxy
        // / cookie cleanup), pending-cookie cleanup still in
        // flight, or no live web view: queue the request instead
        // of bypassing the gate or swallowing it. The initial-
        // load task (or the next creation/retry rebuild, via the
        // resume mirror) navigates to it once allowed. The load
        // generation is deliberately not bumped here, so the
        // pending task that will consume the queue stays valid.
        guard loadBlockedReasons[accountID] == nil,
              !initialLoadPending.contains(accountID),
              let webView = webViews[accountID] else {
            queuedLoadURLs[accountID] = url
            resumeURLs[accountID] = url
            return
        }
        queuedLoadURLs.removeValue(forKey: accountID)
        resumeURLs[accountID] = url
        loadGenerations[accountID] = (loadGenerations[accountID] ?? 0) + 1
        webView.load(URLRequest(url: url))
    }

    // MARK: - Identity probe

    enum IdentityProbeOutcome: Equatable {
        case detected(String)
        /// Signed in (or session state unknown) but no source matched.
        case notDetected
        case notLoggedIn
        /// No live muse.ai page to probe (not activated / still loading).
        case pageNotReady
        case busy
        case rateLimited
    }

    /// Rate limiting: while no identity is known, probe at most once
    /// per 15s per account (page finishes can burst during sign-in
    /// redirects); once known, probe once per app launch so a changed
    /// sign-in inside the same profile is picked up next launch.
    /// The 15s timestamp is stamped only when a probe actually runs
    /// its sources (Meta deep scan or the muse.ai rounds, or a
    /// cookie hit): pageNotReady / rateLimited / notLoggedIn exits
    /// consume no quota and instead schedule one delayed retry, so
    /// a cold-start probe before the page is ready cannot starve
    /// the page-finished probe that follows it.
    /// Each heavy source round is gated per launch, but the gate
    /// is set on success (or after the failure budget below), not
    /// before the await: a failed / unhydrated / timed-out round
    /// records a failure and becomes eligible again after backoff
    /// (60s, 120s, 240s; the 4th failure closes the gate for the
    /// launch) instead of counting as done. Landing on a Meta page
    /// bypasses the 15s limit while its source gate is eligible.
    /// A loggedOut -> signed-in transition observed by a probe
    /// clears every gate for the account, so rounds that ran (or
    /// failed) before sign-in never block post-login detection.
    private var identityLastProbeAt: [UUID: Date] = [:]
    private var identityProbedThisLaunch: Set<UUID> = []
    private var identityFetchDoneThisLaunch: Set<UUID> = []
    private var identitySettingsDoneThisLaunch: Set<UUID> = []
    private var identityRSCDoneThisLaunch: Set<UUID> = []
    private var identityPageScriptDoneThisLaunch: Set<UUID> = []
    private var identityIndexedDBDoneThisLaunch: Set<UUID> = []
    private var identityMetaPageProbedThisLaunch: Set<UUID> = []
    private var identityMetaFallbackDoneThisLaunch: Set<UUID> = []
    private var identityMetaFallbackResults: [UUID: String] = [:]
    private var identityProbeInFlight: Set<UUID> = []
    private var identityLastLoginState: [UUID: LoginState] = [:]
    private var identityPageNotReadyRetries: [UUID: Int] = [:]
    private var identityRetryTasks: [UUID: Task<Void, Never>] = [:]
    private var identityRetryFireAt: [UUID: Date] = [:]

    private enum IdentitySource: Hashable {
        case fetch, settings, rsc, indexedDB, pageScript
        case metaPage, metaFallback
    }
    private var identitySourceFailures: [UUID: [IdentitySource: Int]] = [:]
    private var identitySourceNextRetryAt: [UUID: [IdentitySource: Date]] = [:]
    /// Failures per source per launch before its gate closes
    /// until relaunch / sign-in transition / manual force.
    private static let identitySourceMaxFailures = 4

    private func identitySourceEligible(
        _ source: IdentitySource, accountID: UUID,
        done: Bool, force: Bool
    ) -> Bool {
        if force { return true }
        if done { return false }
        if let next = identitySourceNextRetryAt[accountID]?[source],
           Date() < next {
            return false
        }
        return true
    }

    private func recordIdentitySourceSuccess(
        _ source: IdentitySource, accountID: UUID
    ) {
        identitySourceFailures[accountID]?[source] = nil
        identitySourceNextRetryAt[accountID]?[source] = nil
    }

    /// A source round ran and missed/failed: back off instead of
    /// closing the gate, and schedule the retry probe for when
    /// the source becomes eligible again. The final failure
    /// closes the gate for this launch via markDone.
    private func recordIdentitySourceFailure(
        _ source: IdentitySource, accountID: UUID,
        markDone: () -> Void
    ) {
        let failures = (identitySourceFailures[accountID]?[source] ?? 0) + 1
        identitySourceFailures[accountID, default: [:]][source] = failures
        if failures >= Self.identitySourceMaxFailures {
            identitySourceNextRetryAt[accountID]?[source] = nil
            markDone()
            return
        }
        let delay = min(60.0 * pow(2.0, Double(failures - 1)), 600.0)
        identitySourceNextRetryAt[accountID, default: [:]][source] =
            Date().addingTimeInterval(delay)
        scheduleIdentityRetry(accountID: accountID, delay: delay + 1)
    }

    /// One pending delayed retry per account (earliest wins).
    /// Firing reuses the page-finished trigger the UI wired up
    /// (login-state refresh + identity/avatar probe), which is
    /// the only path that can apply a detected identity; the
    /// probe's own gates decide whether anything actually runs.
    private func scheduleIdentityRetry(accountID: UUID, delay: TimeInterval) {
        let fireAt = Date().addingTimeInterval(max(delay, 0.5))
        if let existing = identityRetryFireAt[accountID],
           existing <= fireAt, identityRetryTasks[accountID] != nil {
            return
        }
        identityRetryTasks[accountID]?.cancel()
        identityRetryFireAt[accountID] = fireAt
        identityRetryTasks[accountID] = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(max(delay, 0.5) * 1_000_000_000)
            )
            guard let self, !Task.isCancelled else { return }
            self.identityRetryTasks[accountID] = nil
            self.identityRetryFireAt[accountID] = nil
            // Page gone (evicted/deleted): selection or the next
            // page finish re-triggers probing; do not resurrect.
            guard self.webViews[accountID] != nil else { return }
            self.onPageFinished?(accountID)
        }
    }

    /// pageNotReady exits schedule a bounded retry ladder
    /// (3s/6s/12s/24s) instead of consuming rate-limit quota;
    /// after that, page finish / selection / foreground remain
    /// the triggers. Reset whenever a probe really executes.
    private func schedulePageNotReadyRetry(accountID: UUID) {
        let retries = identityPageNotReadyRetries[accountID] ?? 0
        guard retries < 4 else { return }
        identityPageNotReadyRetries[accountID] = retries + 1
        scheduleIdentityRetry(
            accountID: accountID,
            delay: 3.0 * pow(2.0, Double(retries))
        )
    }

    /// Schedules a retry for the earliest source still backing
    /// off. Called at probe exits so an earlier pending retry
    /// (pageNotReady/rateLimited) firing first cannot swallow
    /// the source-backoff retry: that probe re-schedules here.
    private func scheduleNextIdentitySourceRetry(accountID: UUID) {
        guard let next = identitySourceNextRetryAt[accountID]?.values.min(),
              next > Date() else { return }
        scheduleIdentityRetry(
            accountID: accountID,
            delay: next.timeIntervalSinceNow + 1
        )
    }

    private func clearIdentityGates(accountID: UUID) {
        identityLastProbeAt.removeValue(forKey: accountID)
        identityProbedThisLaunch.remove(accountID)
        identityFetchDoneThisLaunch.remove(accountID)
        identitySettingsDoneThisLaunch.remove(accountID)
        identityRSCDoneThisLaunch.remove(accountID)
        identityPageScriptDoneThisLaunch.remove(accountID)
        identityIndexedDBDoneThisLaunch.remove(accountID)
        identityMetaPageProbedThisLaunch.remove(accountID)
        identityMetaFallbackDoneThisLaunch.remove(accountID)
        identityMetaFallbackResults.removeValue(forKey: accountID)
        identitySourceFailures.removeValue(forKey: accountID)
        identitySourceNextRetryAt.removeValue(forKey: accountID)
        identityPageNotReadyRetries.removeValue(forKey: accountID)
    }

    private enum IdentitySourceResult {
        case detected(String)
        case missed
        /// Page swapped/host left muse.ai mid-round: the round
        /// did not really run, so no failure is recorded.
        case interrupted
        case skipped
    }

    /// Runs one gated muse.ai source round. The done gate is
    /// set only on a hit (or by the failure budget), never
    /// before the await. Keyboard visibility is re-checked
    /// before every source, not just at probe entry: sources run
    /// sequentially for seconds, and the user can raise the
    /// keyboard mid-round — the next heavy scan must not start
    /// under active typing. A keyboard interruption records no
    /// failure and closes no gate; the caller schedules a retry.
    private func runGatedIdentitySource(
        _ source: IdentitySource, done: Bool, force: Bool,
        script: String, asyncBody: Bool,
        webView: WKWebView, accountID: UUID,
        markDone: () -> Void
    ) async -> IdentitySourceResult {
        guard identitySourceEligible(
            source, accountID: accountID, done: done, force: force
        ) else { return .skipped }
        if !force, KeyboardActivityCenter.shared.isVisible {
            return .interrupted
        }
        if let identity = await runIdentityScript(
            script, webView: webView, accountID: accountID,
            asyncBody: asyncBody
        ) {
            recordIdentitySourceSuccess(source, accountID: accountID)
            markDone()
            return .detected(identity)
        }
        guard webViews[accountID] === webView,
              URLPolicy.isMuseHost(webView.url?.host) else {
            return .interrupted
        }
        recordIdentitySourceFailure(
            source, accountID: accountID, markDone: markDone
        )
        return .missed
    }

    /// Detects the signed-in email/phone. On a Meta page (any
    /// *.meta.com subdomain; where the email is actually
    /// displayed, verified on device) the deep scan runs directly
    /// and the page host+path is remembered for the fallback. On muse.ai, sources in order:
    /// 1) native cookie scan (JWT payload / plain identity cookie),
    /// 2) same-origin session/account endpoints fetched in page
    ///    context (JSON responses only), 3) settings/account pages
    ///    fetched in page context and scanned like page source,
    /// 4) RSC flight payload / page-source scan (script tags +
    ///    HTML, identity key hint required), 5) IndexedDB sampling
    ///    (identity-shaped keys only), 6) page script (embedded
    ///    JSON, full web-storage scan, account-area DOM, unique
    ///    full-page DOM value), 7) hidden same-data-store web view
    ///    loading Meta Accounts Center candidates and deep-scanning
    ///    them (DOM + script/HTML source, polled), gated per launch
    ///    with failure backoff like the other sources.
    /// MainActor throughout: web views and cookie stores are only
    /// ever touched here. `force` is the edit sheet's manual
    /// re-detect: it bypasses rate limits but not the in-flight guard.
    func probeIdentity(accountID: UUID, alreadyKnown: Bool,
                       force: Bool = false) async -> IdentityProbeOutcome {
        guard !identityProbeInFlight.contains(accountID) else {
            scheduleIdentityRetry(accountID: accountID, delay: 16)
            return .busy
        }
        identityProbeInFlight.insert(accountID)
        defer { identityProbeInFlight.remove(accountID) }

        // Login state first, before any gate: a sign-in transition
        // must clear the gates that would otherwise block the
        // post-login probe (refreshLoginState lives in
        // AccountStore, so the transition is observed here, where
        // the gates live). Session-cookie-only .unknown after
        // .loggedOut also means a session just appeared.
        let cookies = await CookieService.allCookies(for: accountID)
        let loginState = CookieService.loginState(from: cookies)
        if identityLastLoginState[accountID] == .loggedOut,
           loginState != .loggedOut {
            clearIdentityGates(accountID: accountID)
        }
        identityLastLoginState[accountID] = loginState

        // Landing on a Meta account page gets a DOM scan while
        // its source gate is eligible, even inside the normal
        // rate-limit window: navigation there is exactly when
        // the email is on screen.
        let currentHost = webViews[accountID]?.url?.host
        let onMetaAccountPage = URLPolicy.isMetaIdentityHost(currentHost)
        let metaPageBypass = onMetaAccountPage
            && identitySourceEligible(
                .metaPage, accountID: accountID,
                done: identityMetaPageProbedThisLaunch.contains(accountID),
                force: force
            )
        if !force {
            if alreadyKnown, identityProbedThisLaunch.contains(accountID),
               !metaPageBypass {
                // Intentional once-per-launch stop, not a starved
                // probe: no retry is scheduled for this exit.
                return .rateLimited
            }
            if let last = identityLastProbeAt[accountID],
               Date().timeIntervalSince(last) < 15, !metaPageBypass {
                scheduleIdentityRetry(
                    accountID: accountID,
                    delay: 15 - Date().timeIntervalSince(last) + 0.5
                )
                return .rateLimited
            }
        }

        // 1) Cookies (JWT payload / plain value), no page needed.
        // Gated on a live muse.ai session so a stale cookie from a
        // previous sign-in is never adopted.
        if loginState != .loggedOut,
           let identity = CookieService.identity(from: cookies) {
            identityLastProbeAt[accountID] = Date()
            identityPageNotReadyRetries[accountID] = nil
            identityProbedThisLaunch.insert(accountID)
            return .detected(identity)
        }

        guard let webView = webViews[accountID] else {
            schedulePageNotReadyRetry(accountID: accountID)
            return .pageNotReady
        }
        // Let the page hydrate account UI before reading it. Manual
        // re-detect skips the wait; the user is watching a spinner.
        if !force {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        guard webViews[accountID] === webView,
              let host = webView.url?.host else {
            schedulePageNotReadyRetry(accountID: accountID)
            return .pageNotReady
        }
        if KeyboardActivityCenter.shared.isVisible {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            if KeyboardActivityCenter.shared.isVisible, !force {
                schedulePageNotReadyRetry(accountID: accountID)
                return .pageNotReady
            }
        }

        // Meta page (any *.meta.com subdomain, incl. auth.meta.com
        // where the account page was seen on device): the email is
        // displayed there, so the deep scan (visible DOM + HTML +
        // script source, relaxed account-page adoption) is the
        // route — regardless of muse.ai session state, and manual
        // re-detect works there too. Polled a few times because
        // hydration can lag the navigation-finish trigger.
        if URLPolicy.isMetaIdentityHost(host) {
            guard identitySourceEligible(
                .metaPage, accountID: accountID,
                done: identityMetaPageProbedThisLaunch.contains(accountID),
                force: force
            ) else {
                // Gate closed/backing off: retry when it reopens.
                scheduleNextIdentitySourceRetry(accountID: accountID)
                return .notDetected
            }
            identityLastProbeAt[accountID] = Date()
            identityPageNotReadyRetries[accountID] = nil
            var interrupted = false
            for attempt in 0..<4 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard webViews[accountID] === webView,
                          URLPolicy.isMetaIdentityHost(webView.url?.host)
                    else {
                        interrupted = true
                        break
                    }
                }
                // Per-attempt keyboard re-check, like every other
                // identity source: no deep scan under typing.
                if !force, KeyboardActivityCenter.shared.isVisible {
                    interrupted = true
                    break
                }
                let scan = await runMetaDeepScan(webView: webView)
                if let identity = scan.identity {
                    // Remember where the email was actually seen
                    // (host + path only) so the hidden fallback can
                    // go straight there next time.
                    rememberMetaIdentityLocation(
                        accountID: accountID, url: webView.url
                    )
                    recordIdentitySourceSuccess(
                        .metaPage, accountID: accountID
                    )
                    identityMetaPageProbedThisLaunch.insert(accountID)
                    identityProbedThisLaunch.insert(accountID)
                    return .detected(identity)
                }
            }
            if interrupted {
                scheduleIdentityRetry(accountID: accountID, delay: 16)
                return .pageNotReady
            }
            recordIdentitySourceFailure(
                .metaPage, accountID: accountID
            ) { [self] in
                identityMetaPageProbedThisLaunch.insert(accountID)
            }
            scheduleNextIdentitySourceRetry(accountID: accountID)
            return .notDetected
        }

        guard loginState != .loggedOut else {
            // No sources ran and no quota is consumed: the
            // sign-in transition clears gates and the login
            // page-finish probe runs immediately.
            return .notLoggedIn
        }
        guard URLPolicy.isMuseHost(host) else {
            schedulePageNotReadyRetry(accountID: accountID)
            return .pageNotReady
        }

        // Sources are about to really run: stamp the rate limit
        // now, not at probe entry.
        identityLastProbeAt[accountID] = Date()
        identityPageNotReadyRetries[accountID] = nil

        // 2)-6) Gated muse.ai rounds in order: session/account
        // endpoints, settings/account pages, RSC flight payload /
        // page source, IndexedDB sampling, page script. Each is
        // a heavy scan, hence the per-launch gate with failure
        // backoff (see runGatedIdentitySource).
        let sources: [(
            source: IdentitySource, done: Bool, script: String,
            asyncBody: Bool, markDone: () -> Void
        )] = [
            (.fetch, identityFetchDoneThisLaunch.contains(accountID),
             InjectedScripts.identityFetchProbeScript, true,
             { [self] in identityFetchDoneThisLaunch.insert(accountID) }),
            (.settings, identitySettingsDoneThisLaunch.contains(accountID),
             InjectedScripts.identitySettingsProbeScript, true,
             { [self] in identitySettingsDoneThisLaunch.insert(accountID) }),
            (.rsc, identityRSCDoneThisLaunch.contains(accountID),
             InjectedScripts.identityRSCProbeScript, false,
             { [self] in identityRSCDoneThisLaunch.insert(accountID) }),
            (.indexedDB, identityIndexedDBDoneThisLaunch.contains(accountID),
             InjectedScripts.identityIndexedDBProbeScript, true,
             { [self] in identityIndexedDBDoneThisLaunch.insert(accountID) }),
            (.pageScript, identityPageScriptDoneThisLaunch.contains(accountID),
             InjectedScripts.identityProbeScript, false,
             { [self] in identityPageScriptDoneThisLaunch.insert(accountID) }),
        ]
        for entry in sources {
            guard webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                scheduleIdentityRetry(accountID: accountID, delay: 16)
                return .pageNotReady
            }
            switch await runGatedIdentitySource(
                entry.source, done: entry.done, force: force,
                script: entry.script, asyncBody: entry.asyncBody,
                webView: webView, accountID: accountID,
                markDone: entry.markDone
            ) {
            case .detected(let identity):
                identityProbedThisLaunch.insert(accountID)
                return .detected(identity)
            case .interrupted:
                scheduleIdentityRetry(accountID: accountID, delay: 16)
                return .pageNotReady
            case .missed, .skipped:
                continue
            }
        }

        // 7) Hidden Meta Accounts Center fallback: every muse.ai
        // route missed while signed in, and the email is known to
        // live on the Meta account page. Gated with failure
        // backoff like the other sources; never disturbs the
        // visible page. A skipped/cancelled run (cap, another
        // account's probe, memory warning) is not a failure and
        // leaves the gate open.
        if identitySourceEligible(
            .metaFallback, accountID: accountID,
            done: identityMetaFallbackDoneThisLaunch.contains(accountID),
            force: force
        ) {
            guard webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                scheduleIdentityRetry(accountID: accountID, delay: 16)
                return .pageNotReady
            }
            // The hidden fallback is the longest source (up to
            // 30s of page loads/scans): never start it under the
            // keyboard, and it re-checks per candidate/poll.
            if !force, KeyboardActivityCenter.shared.isVisible {
                scheduleIdentityRetry(accountID: accountID, delay: 16)
                return .pageNotReady
            }
            switch await hiddenMetaAccountIdentity(
                accountID: accountID, sourceWebView: webView,
                force: force
            ) {
            case .detected(let identity):
                recordIdentitySourceSuccess(
                    .metaFallback, accountID: accountID
                )
                identityMetaFallbackDoneThisLaunch.insert(accountID)
                identityProbedThisLaunch.insert(accountID)
                return .detected(identity)
            case .missed:
                recordIdentitySourceFailure(
                    .metaFallback, accountID: accountID
                ) { [self] in
                    identityMetaFallbackDoneThisLaunch.insert(accountID)
                }
            case .skipped(let reason):
                identityMetaFallbackDoneThisLaunch.remove(accountID)
                if reason == "hidden-busy" {
                    scheduleIdentityRetry(accountID: accountID, delay: 35)
                }
            case .cancelled(let reason):
                identityMetaFallbackDoneThisLaunch.remove(accountID)
                // Keyboard interruption retries soon after typing
                // settles; other cancellations keep the long delay.
                scheduleIdentityRetry(
                    accountID: accountID,
                    delay: reason == "keyboard" ? 16 : 60
                )
            }
        }
        // Known identity + every source gate closed: stop for
        // this launch. While any source is merely backing off,
        // stay eligible so its scheduled retry can still run.
        if alreadyKnown,
           identityFetchDoneThisLaunch.contains(accountID),
           identitySettingsDoneThisLaunch.contains(accountID),
           identityRSCDoneThisLaunch.contains(accountID),
           identityIndexedDBDoneThisLaunch.contains(accountID),
           identityPageScriptDoneThisLaunch.contains(accountID),
           identityMetaFallbackDoneThisLaunch.contains(accountID) {
            identityProbedThisLaunch.insert(accountID)
        }
        scheduleNextIdentitySourceRetry(accountID: accountID)
        return .notDetected
    }

    // MARK: - Hidden Meta fallback reservation

    private enum HiddenMetaOutcome {
        case detected(String)
        /// Ran its candidates and found nothing.
        case missed
        /// Never started (live cap / another probe running):
        /// not a failure, the source gate stays open.
        case skipped(String)
        /// Abandoned mid-run (memory warning / cap / deletion):
        /// not a failure, the source gate stays open.
        case cancelled(String)
    }

    /// The one hidden Meta probe web view allowed at a time,
    /// registered for its whole run so it counts against the
    /// live cap (see liveWebViewCount / evictExcessWebViews)
    /// instead of becoming an uncounted extra WebContent
    /// process when the user switches accounts mid-probe.
    private var hiddenMetaReservation: (
        accountID: UUID, generation: Int, webView: WKWebView
    )?
    private var hiddenMetaNextGeneration = 0
    private var hiddenMetaCancelReasons: [Int: String] = [:]

    /// Abandons the running hidden probe: stops its load now;
    /// its poll loops observe the cancellation and tear down
    /// (the reservation clears when the probe function exits).
    private func cancelHiddenMeta(reason: String) {
        guard let reservation = hiddenMetaReservation else { return }
        hiddenMetaCancelReasons[reservation.generation] = reason
        reservation.webView.stopLoading()
    }

    private func hiddenMetaCancelReason(generation: Int) -> String? {
        hiddenMetaCancelReasons[generation]
    }

    /// Loads Meta Accounts Center candidates in a hidden web view
    /// sharing the account's exact data store (so it carries the
    /// same sign-in state and proxy configuration) and deep-scans
    /// each for the account email/phone: visible DOM plus script
    /// text and whole HTML, polled every 1.25s for up to 7s per
    /// candidate because hydration can lag the load event well
    /// past a brief rescan (verified on device: the plain DOM
    /// scan missed on the locale-redirected accounts-center page
    /// where the email is displayed). If a landing page shows
    /// only entry cards, one cautious account-entry click is
    /// attempted mid-poll. MainActor throughout, overall
    /// time-boxed to 30s, silent on failure; the hidden web view
    /// is always torn down. Only one hidden probe runs at a time
    /// across all accounts, it is registered against the live
    /// cap for its whole run, and a memory warning abandons it.
    /// Records a structural result line for the diagnostic report
    /// (candidate label, poll count, final HTML size, source
    /// email-hit count, click attempt, final host/path only —
    /// no query, no page text).
    private func hiddenMetaAccountIdentity(
        accountID: UUID, sourceWebView: WKWebView, force: Bool = false
    ) async -> HiddenMetaOutcome {
        // Single-flight across accounts: a second hidden web
        // view would be another unbudgeted WebContent process.
        // Skip (not a failure) so a later probe can retry.
        guard hiddenMetaReservation == nil else {
            identityMetaFallbackResults[accountID] = "skipped:hidden-busy"
            return .skipped("hidden-busy")
        }
        // The hidden web view is a real WebContent process and
        // must count against the live cap: evict non-selected
        // background pages to make room, or skip entirely when
        // only the selected/source pages are live (e.g. the
        // 1-slot low-memory cap).
        while webViews.count >= Self.maxLiveWebViews {
            guard let victim = recentAccountIDs.first(where: {
                $0 != accountID && $0 != selectedAccountID && webViews[$0] != nil
            }) else {
                identityMetaFallbackResults[accountID] =
                    "skipped:live-webview-cap"
                return .skipped("live-webview-cap")
            }
            if let url = webViews[victim]?.url { resumeURLs[victim] = url }
            removeWebView(for: victim)
            recentAccountIDs.removeAll { $0 == victim }
        }
        // The remembered page where the email was actually seen
        // (recorded when the user opened it manually) goes first,
        // so one manual visit makes later fallbacks go straight
        // there. Then meta.com candidates (they carry the Meta
        // sign-in), including auth.meta.com account paths — the
        // account page was seen under that host on device, exact
        // path unknown. accountscenter.facebook.com last — on
        // device it bounced to the Facebook login page, so it only
        // helps profiles that also hold a Facebook session. Locale
        // redirects (/sg/accountscenter, /en-gb/account) are
        // followed as-is.
        var candidateStrings = [
            "https://accountscenter.meta.com/",
            "https://www.meta.com/accountscenter/",
            "https://auth.meta.com/account",
            "https://auth.meta.com/accountscenter",
            "https://www.meta.com/account/",
            "https://accountscenter.facebook.com/",
        ]
        if let remembered = rememberedMetaIdentityURL(accountID: accountID) {
            candidateStrings.removeAll {
                URL(string: $0)?.absoluteString == remembered.absoluteString
            }
            candidateStrings.insert(remembered.absoluteString, at: 0)
        }
        let candidates = candidateStrings.compactMap { URL(string: $0) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore =
            sourceWebView.configuration.websiteDataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let hidden = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            configuration: configuration
        )
        hidden.customUserAgent = Self.safariUserAgent
        hidden.isHidden = true
        // Register before the first await: from here until the
        // defer runs, account switches count this process
        // against the cap and evict/cancel instead of exceeding
        // it. No await between the single-flight guard above and
        // this registration, so it cannot race another probe.
        hiddenMetaNextGeneration += 1
        let generation = hiddenMetaNextGeneration
        hiddenMetaReservation = (
            accountID: accountID, generation: generation, webView: hidden
        )
        defer {
            hidden.stopLoading()
            hidden.navigationDelegate = nil
            hidden.uiDelegate = nil
            hidden.removeFromSuperview()
            if hiddenMetaReservation?.generation == generation {
                hiddenMetaReservation = nil
            }
            hiddenMetaCancelReasons[generation] = nil
        }

        let deadline = Date().addingTimeInterval(30)
        var attempts: [String] = []
        for candidate in candidates {
            let label = (candidate.host ?? "?") + candidate.path
            // Per-candidate keyboard re-check: a hidden page load
            // still burns WebContent CPU under active typing.
            if !force, KeyboardActivityCenter.shared.isVisible {
                attempts.append("cancelled:keyboard")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return .cancelled("keyboard")
            }
            if let reason = hiddenMetaCancelReason(generation: generation) {
                attempts.append("cancelled:\(reason)")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return .cancelled(reason)
            }
            if Date() > deadline {
                attempts.append("\(label):timeout")
                break
            }
            hidden.load(URLRequest(url: candidate))
            // Wait for the load (and any redirect chain) to settle,
            // then poll anyway: a still-loading page may already
            // hold the email in source, and polling covers the rest.
            let loadDeadline = min(
                Date().addingTimeInterval(5), deadline
            )
            while Date() < loadDeadline {
                if hiddenMetaCancelReason(generation: generation) != nil {
                    break
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !hidden.isLoading, hidden.url != nil {
                    break
                }
            }
            if let reason = hiddenMetaCancelReason(generation: generation) {
                attempts.append("cancelled:\(reason)")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return .cancelled(reason)
            }
            guard URLPolicy.isMetaIdentityHost(hidden.url?.host) else {
                let finalHost = hidden.url?.host ?? "?"
                let finalPath = hidden.url?.path ?? ""
                attempts.append(
                    "\(label):miss polls=0 html=0B emailHits=0 "
                        + "clicked=no final=\(finalHost)\(finalPath)"
                )
                continue
            }
            // Poll the deep scan every 1.25s for up to 7s.
            let pollDeadline = min(
                Date().addingTimeInterval(7), deadline
            )
            var polls = 0
            var htmlSize = 0
            var emailHits = 0
            var clicked = false
            var identity: String?
            while true {
                if hiddenMetaCancelReason(generation: generation) != nil {
                    break
                }
                // Per-poll keyboard re-check before each deep scan;
                // a keyboard cancellation, not a failure.
                if !force, KeyboardActivityCenter.shared.isVisible {
                    attempts.append("cancelled:keyboard")
                    identityMetaFallbackResults[accountID] =
                        attempts.joined(separator: "; ")
                    return .cancelled("keyboard")
                }
                guard URLPolicy.isMetaIdentityHost(
                    hidden.url?.host
                ) else { break }
                polls += 1
                let scan = await runMetaDeepScan(webView: hidden)
                htmlSize = scan.htmlSize
                emailHits = scan.emailHits
                if let found = scan.identity {
                    identity = found
                    break
                }
                if Date() >= pollDeadline { break }
                // Landing page may be entry cards only: after a
                // couple of misses, open the obvious account entry
                // once and keep polling on the page it leads to.
                if !clicked, polls >= 2 {
                    clicked = await runMetaEntryClick(webView: hidden)
                    if clicked {
                        let settleDeadline = min(
                            Date().addingTimeInterval(2), pollDeadline
                        )
                        while Date() < settleDeadline, hidden.isLoading {
                            if hiddenMetaCancelReason(
                                generation: generation
                            ) != nil { break }
                            try? await Task.sleep(
                                nanoseconds: 300_000_000
                            )
                        }
                        if Date() >= pollDeadline { break }
                        continue
                    }
                }
                let remaining = pollDeadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                try? await Task.sleep(
                    nanoseconds: UInt64(min(1.25, remaining) * 1_000_000_000)
                )
            }
            let finalHost = hidden.url?.host ?? "?"
            let finalPath = hidden.url?.path ?? ""
            let detail = "polls=\(polls) html=\(htmlSize)B "
                + "emailHits=\(emailHits) "
                + "clicked=\(clicked ? "yes" : "no") "
                + "final=\(finalHost)\(finalPath)"
            if let identity {
                rememberMetaIdentityLocation(
                    accountID: accountID, url: hidden.url
                )
                attempts.append("\(label):hit \(identity) \(detail)")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return .detected(identity)
            }
            attempts.append("\(label):miss \(detail)")
            if let reason = hiddenMetaCancelReason(generation: generation) {
                attempts.append("cancelled:\(reason)")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return .cancelled(reason)
            }
        }
        identityMetaFallbackResults[accountID] =
            attempts.isEmpty ? "not-run" : attempts.joined(separator: "; ")
        return .missed
    }

    /// One deep Meta scan in the hidden web view; identity is
    /// validated natively, stats feed the diagnostic line even on
    /// a miss.
    private func runMetaDeepScan(
        webView: WKWebView
    ) async -> (
        identity: String?, htmlSize: Int, emailHits: Int,
        candidateValues: [String]
    ) {
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.identityMetaAccountDeepProbeScript
        )
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return (nil, 0, 0, [])
        }
        let htmlSize = (object["htmlSize"] as? NSNumber)?.intValue ?? 0
        let emailHits = (object["emailHits"] as? NSNumber)?.intValue ?? 0
        let identity = (object["identity"] as? String)
            .flatMap { CookieService.cleanedIdentity($0) }
        let candidateValues = (object["candidateValues"] as? [Any] ?? [])
            .compactMap { $0 as? String }
        return (identity, htmlSize, emailHits, candidateValues)
    }

    // MARK: - Remembered Meta identity page

    /// Last Meta page (host + path only, never query/fragment)
    /// where this account's email was actually seen, so the hidden
    /// fallback can go straight there. Local hint only, stored per
    /// account in UserDefaults; not part of accounts.json or any
    /// export.
    private func metaIdentityLocationKey(_ accountID: UUID) -> String {
        "identity.metaLocation.\(accountID.uuidString)"
    }

    private func rememberMetaIdentityLocation(
        accountID: UUID, url: URL?
    ) {
        guard let url, let host = url.host?.lowercased(),
              URLPolicy.isMetaIdentityHost(host) else { return }
        let path = url.path.isEmpty ? "/" : url.path
        guard path.hasPrefix("/"), path.count <= 512 else { return }
        UserDefaults.standard.set(
            ["host": host, "path": path],
            forKey: metaIdentityLocationKey(accountID)
        )
    }

    private func rememberedMetaIdentityURL(accountID: UUID) -> URL? {
        guard let stored = UserDefaults.standard.dictionary(
                  forKey: metaIdentityLocationKey(accountID)
              ),
              let host = stored["host"] as? String,
              let path = stored["path"] as? String,
              URLPolicy.isMetaIdentityHost(host),
              path.hasPrefix("/"), path.count <= 512,
              !path.contains("?"), !path.contains("#") else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        return components.url
    }

    /// One cautious account-entry click in the hidden Meta page.
    private func runMetaEntryClick(webView: WKWebView) async -> Bool {
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.identityMetaAccountEntryClickScript
        )
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return false
        }
        return (object["clicked"] as? Bool) == true
    }

    /// Evaluates one identity probe script and validates the result
    /// natively before it can reach the account record.
    private func runIdentityScript(_ script: String, webView: WKWebView,
                                   accountID: UUID,
                                   asyncBody: Bool,
                                   requireLiveWebView: Bool = true) async -> String? {
        let raw: Any?
        if asyncBody {
            raw = try? await webView.callAsyncJavaScript(
                script, arguments: [:], in: nil, contentWorld: .page
            )
        } else {
            raw = try? await webView.evaluateJavaScript(script)
        }
        // The hidden Meta fallback web view is not the live one;
        // every other route must still be on the account's page.
        guard !requireLiveWebView || webViews[accountID] === webView,
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let identity = object["identity"] as? String,
              let cleaned = CookieService.cleanedIdentity(identity) else {
            return nil
        }
        return cleaned
    }

    // MARK: - Muse assistant avatar probe

    struct AssistantAvatarFetch {
        var imageData: Data
        var imageExtension: String
        var sourceURLHash: String
    }

    private struct AssistantAvatarCandidate {
        var src: String
        var score: Int
        var reasons: String
    }

    /// Adoption threshold for the page-side scoring (see
    /// InjectedScripts.assistantAvatarProbeScript). An exact
    /// "Muse" alt/aria label alone clears it; context-only
    /// candidates need several agreeing signals.
    private static let assistantAvatarScoreThreshold = 55
    private var assistantAvatarLastProbeAt: [UUID: Date] = [:]
    private var assistantAvatarInFlight: Set<UUID> = []
    private var assistantAvatarSummaries: [UUID: String] = [:]

    /// Fetches the Muse assistant avatar from the account's live
    /// muse.ai page. Rate limited: at most every 20s while no
    /// avatar is cached, every 30 minutes once one is (to pick up
    /// a changed avatar), unless forced. The page script is
    /// polled a few times because the header/message avatar can
    /// hydrate after navigation finishes. Download order for an
    /// https source: an account with a proxy configured (or
    /// forceProxy on) only ever uses the page-context fetch, so
    /// the request rides the account proxy and never exposes the
    /// real IP; only a proxy-less account may try a native
    /// download first, and native downloads never carry cookies
    /// (session cookies must not leave through a direct
    /// connection). blob:/data: sources go straight to page
    /// fetch / decoding.
    /// Returns nil when nothing trustworthy was found or the
    /// source is unchanged; the caller applies the result through
    /// AccountStore, which re-checks custom-avatar priority.
    /// Re-validates an in-flight avatar probe against the
    /// account's *latest* record, not the snapshot it started
    /// with: the live web view must still be the same instance
    /// on a Muse host, and its applied proxy fingerprint must
    /// still match the latest proxy settings/password/forceProxy.
    /// Any proxy edit during the probe's awaits therefore aborts
    /// the round (the rebuild's page finish re-triggers it)
    /// instead of letting a native download or page fetch ride
    /// the old, possibly direct, configuration. Returns the
    /// latest account for the download-route decision.
    private func avatarProbeCurrentAccount(
        accountID: UUID,
        webView: WKWebView,
        currentAccount: @MainActor () -> Account?
    ) -> Account? {
        guard let latest = currentAccount(),
              latest.id == accountID,
              webViews[accountID] === webView,
              URLPolicy.isMuseHost(webView.url?.host),
              appliedProxyFingerprints[accountID]
                == proxyFingerprint(for: latest) else {
            return nil
        }
        return latest
    }

    func probeAssistantAvatar(
        account: Account,
        knownURLHash: String?,
        hasCachedImage: Bool,
        force: Bool = false,
        currentAccount: @MainActor () -> Account?
    ) async -> AssistantAvatarFetch? {
        let accountID = account.id
        guard !assistantAvatarInFlight.contains(accountID) else {
            return nil
        }
        if !force, let last = assistantAvatarLastProbeAt[accountID] {
            let interval: TimeInterval = hasCachedImage ? 1800 : 20
            if Date().timeIntervalSince(last) < interval {
                return nil
            }
        }
        guard let webView = webViews[accountID],
              let host = webView.url?.host,
              URLPolicy.isMuseHost(host) else {
            return nil
        }
        // The live web view must have been built with the
        // account's current proxy configuration; a stale one
        // (proxy just added/changed, rebuild pending) could
        // page-fetch direct. Skip this round; the rebuild's
        // page finish re-triggers the probe.
        guard appliedProxyFingerprints[accountID]
                == proxyFingerprint(for: account) else {
            return nil
        }
        if KeyboardActivityCenter.shared.isVisible {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            if KeyboardActivityCenter.shared.isVisible { return nil }
        }
        // The keyboard wait is an await: a proxy edit in between
        // invalidates the entry fingerprint check above.
        guard avatarProbeCurrentAccount(
            accountID: accountID, webView: webView,
            currentAccount: currentAccount
        ) != nil else {
            return nil
        }
        assistantAvatarLastProbeAt[accountID] = Date()
        assistantAvatarInFlight.insert(accountID)
        defer { assistantAvatarInFlight.remove(accountID) }

        var candidate: AssistantAvatarCandidate?
        let attempts = force ? 4 : 3
        for attempt in 0..<attempts {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard avatarProbeCurrentAccount(
                    accountID: accountID, webView: webView,
                    currentAccount: currentAccount
                ) != nil else {
                    return nil
                }
            }
            // Per-attempt keyboard re-check (entry check alone is
            // stale after the 900ms hydration sleeps): no DOM scan
            // under typing. Clear the rate-limit stamp so the
            // next trigger retries immediately instead of waiting
            // out the 20s/30min interval for a scan that never ran.
            if KeyboardActivityCenter.shared.isVisible {
                assistantAvatarLastProbeAt.removeValue(forKey: accountID)
                return nil
            }
            let candidates = await runAssistantAvatarProbe(webView: webView)
            candidate = Self.adoptableAssistantAvatarCandidate(candidates)
            if candidate != nil {
                break
            }
            if attempt == attempts - 1 {
                assistantAvatarSummaries[accountID] = candidates.first.map {
                    "miss top=\(Self.avatarSourceLabel($0.src))"
                        + " score=\($0.score) reasons=\($0.reasons)"
                } ?? "miss no-candidates"
            }
        }
        guard let candidate else { return nil }
        // The probe script itself awaited: re-check the latest
        // account proxy state before adopting anything from the
        // page or starting any download route below.
        guard avatarProbeCurrentAccount(
            accountID: accountID, webView: webView,
            currentAccount: currentAccount
        ) != nil else {
            return nil
        }
        let label = Self.avatarSourceLabel(candidate.src)

        // data: source: decode in place (size-capped by the script
        // and re-checked here).
        if candidate.src.hasPrefix("data:image/") {
            guard let comma = candidate.src.firstIndex(of: ","),
                  candidate.src[..<comma].contains(";base64"),
                  let data = Data(
                      base64Encoded: String(candidate.src[candidate.src.index(after: comma)...])
                  ),
                  let normalized = Self.normalizedAvatarImage(data) else {
                assistantAvatarSummaries[accountID] =
                    "miss data-decode score=\(candidate.score)"
                return nil
            }
            assistantAvatarSummaries[accountID] =
                "hit data score=\(candidate.score) reasons=\(candidate.reasons)"
            return AssistantAvatarFetch(
                imageData: normalized.data,
                imageExtension: normalized.fileExtension,
                sourceURLHash: Self.sha256Hex(normalized.data)
            )
        }

        guard let url = URL(string: candidate.src),
              Self.isDownloadableAvatarURL(url) else {
            assistantAvatarSummaries[accountID] =
                "miss rejected-url \(label) score=\(candidate.score)"
            return nil
        }
        let urlHash = Self.sha256Hex(Data(candidate.src.utf8))
        if url.scheme == "https", urlHash == knownURLHash, hasCachedImage {
            assistantAvatarSummaries[accountID] =
                "unchanged \(label) score=\(candidate.score)"
                    + " reasons=\(candidate.reasons)"
            return nil
        }

        var downloaded: Data?
        var route = "none"
        // Native download is a direct connection: forbidden when
        // the account has a proxy (it would bypass it and expose
        // the real IP), and it never carries cookies either way.
        // The decision uses the latest account record re-checked
        // immediately before the download, never the snapshot
        // from probe entry: a proxy/forceProxy edit during the
        // probe awaits must not let this go direct. Proxied
        // accounts fall through to the page fetch below, which
        // rides the account's proxy configuration.
        if url.scheme == "https",
           let latest = avatarProbeCurrentAccount(
               accountID: accountID, webView: webView,
               currentAccount: currentAccount
           ),
           latest.proxySettings == nil, !latest.forceProxy {
            downloaded = await downloadAvatar(url: url)
            if downloaded != nil { route = "native" }
        }
        // Re-check again before the page fetch: the native
        // attempt above awaited, and the page must still be the
        // live one built with the latest proxy configuration.
        // The page fetch runs JS in the page, so it also waits
        // for a keyboard-free moment (native download above does
        // not touch the page and is not gated).
        if downloaded == nil,
           !KeyboardActivityCenter.shared.isVisible,
           avatarProbeCurrentAccount(
               accountID: accountID, webView: webView,
               currentAccount: currentAccount
           ) != nil {
            downloaded = await fetchAvatarInPage(
                webView: webView, urlString: candidate.src
            )
            if downloaded != nil { route = "page-fetch" }
        }
        // A proxy edit during the download itself cannot be
        // undone, but its result is discarded rather than
        // applied under the new configuration.
        if downloaded != nil,
           avatarProbeCurrentAccount(
               accountID: accountID, webView: webView,
               currentAccount: currentAccount
           ) == nil {
            return nil
        }
        guard let downloaded,
              let normalized = Self.normalizedAvatarImage(downloaded) else {
            // Keyboard skipped the page fetch: not a download
            // failure — clear the stamp so a later trigger retries.
            if downloaded == nil,
               KeyboardActivityCenter.shared.isVisible {
                assistantAvatarLastProbeAt.removeValue(forKey: accountID)
                return nil
            }
            assistantAvatarSummaries[accountID] =
                "miss download-failed \(label) score=\(candidate.score)"
                    + " reasons=\(candidate.reasons)"
            return nil
        }
        // Self-heal: a different adopted source replaces whatever
        // auto avatar was cached before (e.g. promo artwork grabbed
        // on the welcome page); the caller overwrites the cache.
        let replaced = hasCachedImage && knownURLHash != nil
            && urlHash != knownURLHash
        assistantAvatarSummaries[accountID] =
            "hit \(label) via=\(route) score=\(candidate.score)"
                + (replaced ? " replaced-cached" : "")
                + " reasons=\(candidate.reasons)"
        return AssistantAvatarFetch(
            imageData: normalized.data,
            imageExtension: normalized.fileExtension,
            sourceURLHash: url.scheme == "https"
                ? urlHash : Self.sha256Hex(normalized.data)
        )
    }

    private func runAssistantAvatarProbe(
        webView: WKWebView
    ) async -> [AssistantAvatarCandidate] {
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.assistantAvatarProbeScript
        )
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let items = object["candidates"] as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let src = item["src"] as? String, !src.isEmpty,
                  src.count <= 4_000_000 else {
                return nil
            }
            return AssistantAvatarCandidate(
                src: src,
                score: (item["score"] as? NSNumber)?.intValue ?? 0,
                reasons: String((item["reasons"] as? String ?? "").prefix(240))
            )
        }
    }

    /// Top candidate wins only past the threshold. A wrong avatar
    /// is worse than the letter tile, so without an exact Muse
    /// label (alt text or the name label under the picture) the
    /// bar is much higher and any near-tie is ambiguous; promo /
    /// toolbar-icon artwork is disqualified outright by the page
    /// script's scoring and re-checked here.
    private static func adoptableAssistantAvatarCandidate(
        _ candidates: [AssistantAvatarCandidate]
    ) -> AssistantAvatarCandidate? {
        guard let top = candidates.first,
              top.score >= assistantAvatarScoreThreshold,
              !top.reasons.contains("promo-gift") else {
            return nil
        }
        let exactLabel = top.reasons.contains("alt-muse")
            || top.reasons.contains("muse-label-below")
        if !exactLabel, top.score < 90 {
            return nil
        }
        if candidates.count > 1 {
            let second = candidates[1]
            if second.score >= assistantAvatarScoreThreshold,
               top.score - second.score < (exactLabel ? 8 : 15),
               !exactLabel {
                return nil
            }
        }
        return top
    }

    /// Structural one-liner for the diagnostic report: source
    /// host+path (never query), score and reason codes.
    private static func avatarSourceLabel(_ src: String) -> String {
        if src.hasPrefix("data:") { return "data:" }
        if src.hasPrefix("blob:") { return "blob:" }
        guard let url = URL(string: src), let host = url.host else {
            return "unknown"
        }
        return host + url.path
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Native download is only for public https image URLs:
    /// no credentials, no non-standard port, no localhost /
    /// private-IP literal hosts (the source string comes from
    /// page DOM and must not become a LAN probe).
    private static func isDownloadableAvatarURL(_ url: URL) -> Bool {
        if url.scheme == "blob" {
            return true
        }
        guard url.scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              host != "localhost",
              !host.hasSuffix(".local"),
              !host.hasSuffix(".internal") else {
            return false
        }
        // Reject IP-literal hosts entirely; avatar CDNs use names.
        if host.contains(":") {
            return false
        }
        let labels = host.split(separator: ".")
        if labels.count == 4,
           labels.allSatisfy({ UInt8($0) != nil }) {
            return false
        }
        return true
    }

    /// Direct native download for proxy-less accounts only
    /// (caller enforces); never sends cookies.
    private func downloadAvatar(url: URL) async -> Data? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 10
        )
        request.setValue(Self.safariUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            "image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count >= 100, data.count <= 5 * 1024 * 1024 else {
            return nil
        }
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?
            .lowercased(),
           !contentType.hasPrefix("image/"),
           !contentType.hasPrefix("application/octet-stream") {
            return nil
        }
        return data
    }

    private func fetchAvatarInPage(
        webView: WKWebView, urlString: String
    ) async -> Data? {
        let raw = try? await webView.callAsyncJavaScript(
            InjectedScripts.assistantAvatarFetchScript(urlString: urlString),
            arguments: [:], in: nil, contentWorld: .page
        )
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let base64 = object["base64"] as? String,
              base64.count <= 7_000_000,
              let decoded = Data(base64Encoded: base64),
              decoded.count >= 100,
              decoded.count <= 5 * 1024 * 1024 else {
            return nil
        }
        return decoded
    }

    /// Validates and normalises a downloaded avatar: real image,
    /// sane dimensions, centre-cropped square, at most 512px,
    /// PNG (JPEG when PNG would be oversized).
    private static func normalizedAvatarImage(
        _ data: Data
    ) -> (data: Data, fileExtension: String)? {
        guard data.count <= 5 * 1024 * 1024,
              let image = UIImage(data: data) else {
            return nil
        }
        let size = image.size
        guard size.width >= 16, size.height >= 16,
              size.width <= 4096, size.height <= 4096 else {
            return nil
        }
        let side = min(size.width, size.height)
        guard max(size.width, size.height) / side <= 2 else {
            return nil
        }
        let targetSide = min(512, side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: targetSide, height: targetSide),
            format: format
        )
        let square = renderer.image { _ in
            let scale = targetSide / side
            let drawSize = CGSize(
                width: size.width * scale, height: size.height * scale
            )
            image.draw(in: CGRect(
                x: (targetSide - drawSize.width) / 2,
                y: (targetSide - drawSize.height) / 2,
                width: drawSize.width, height: drawSize.height
            ))
        }
        if let png = square.pngData(), png.count <= 2 * 1024 * 1024 {
            return (png, "png")
        }
        guard let jpeg = square.jpegData(compressionQuality: 0.88) else {
            return nil
        }
        return (jpeg, "jpg")
    }

    // MARK: - Identity diagnostics

    /// Builds a plain-text structural report for when detection
    /// still fails, so the user can copy it back for calibration.
    /// Contains current host + whether it is a Meta account page,
    /// page path, login state, muse.ai cookie names, storage key
    /// names + value lengths, endpoint status codes + content
    /// types + top-level field names, settings-page
    /// status/size/hit counts, IndexedDB database/store names +
    /// sampled counts, script/HTML hit counts with nearby key
    /// hints, DOM candidate areas, the hidden Meta fallback
    /// result, and per-route outcomes.
    /// Email/phone candidates are included (the user's own);
    /// cookie values, tokens, passwords and conversation text
    /// never are. Manual trigger only, no rate limit; returns nil
    /// while a probe is already in flight for this account.
    func identityDiagnosticReport(accountID: UUID) async -> String? {
        guard !identityProbeInFlight.contains(accountID) else {
            return nil
        }
        identityProbeInFlight.insert(accountID)
        defer { identityProbeInFlight.remove(accountID) }

        let cookies = await CookieService.allCookies(for: accountID)
        let login = CookieService.loginState(from: cookies)
        let cookieIdentity = CookieService.identity(from: cookies)
        let cookieNames = Array(Set(
            cookies
                .filter { CookieService.isMuseCookieDomain($0.domain) }
                .map(\.name)
        )).sorted()

        var page: [String: Any] = [:]
        var pageNote = "no live web view"
        if let webView = webViews[accountID] {
            if let host = webView.url?.host,
               URLPolicy.isMuseHost(host)
                || URLPolicy.isMetaIdentityHost(host) {
                let raw = try? await webView.callAsyncJavaScript(
                    InjectedScripts.identityDiagnosticScript,
                    arguments: [:], in: nil, contentWorld: .page
                )
                if webViews[accountID] === webView,
                   let json = raw as? String,
                   let data = json.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(
                       with: data
                   ) as? [String: Any] {
                    page = object
                    pageNote = "ok"
                } else {
                    pageNote = "diagnostic script returned nothing"
                }
            } else {
                pageNote = "current page is not muse.ai or a Meta page"
            }
        }

        // Current page on a Meta host: deep-scan it directly
        // (visible DOM + HTML + script source) and report the
        // candidates, since that is where the email is displayed
        // and the structural script alone may not surface it.
        var currentDeepIdentity: String?
        var currentDeepEmailHits = 0
        var currentDeepCandidates: [String] = []
        var currentDeepRan = false
        if let webView = webViews[accountID],
           URLPolicy.isMetaIdentityHost(webView.url?.host) {
            let scan = await runMetaDeepScan(webView: webView)
            currentDeepRan = true
            currentDeepIdentity = scan.identity
            currentDeepEmailHits = scan.emailHits
            currentDeepCandidates = scan.candidateValues
            if scan.identity != nil {
                rememberMetaIdentityLocation(
                    accountID: accountID, url: webView.url
                )
            }
        }

        // Hidden Meta fallback: run it for the report when signed
        // in on muse.ai, it has not run this launch, and no page
        // route above produced an identity. The result line is
        // reported either way (stored from an earlier probe).
        var metaFallbackIdentity: String?
        if login != .loggedOut,
           !identityMetaFallbackDoneThisLaunch.contains(accountID),
           let webView = webViews[accountID],
           URLPolicy.isMuseHost(webView.url?.host),
           cookieIdentity == nil,
           diagString(page, "settingsIdentity") == nil,
           diagString(page, "embeddedIdentity") == nil,
           diagString(page, "storageIdentity") == nil,
           diagString(diagDict(page, "indexedDB"), "identity") == nil,
           !diagArray(page, "endpoints").contains(where: {
               diagString($0 as? [String: Any] ?? [:], "identity") != nil
           }) {
            // Same gating as probeIdentity: gate closes on a
            // hit (or the failure budget), a miss backs off, and
            // a skipped/cancelled run leaves the gate open.
            switch await hiddenMetaAccountIdentity(
                accountID: accountID, sourceWebView: webView
            ) {
            case .detected(let identity):
                metaFallbackIdentity = identity
                recordIdentitySourceSuccess(
                    .metaFallback, accountID: accountID
                )
                identityMetaFallbackDoneThisLaunch.insert(accountID)
            case .missed:
                recordIdentitySourceFailure(
                    .metaFallback, accountID: accountID
                ) { [self] in
                    identityMetaFallbackDoneThisLaunch.insert(accountID)
                }
            case .skipped(_), .cancelled(_):
                identityMetaFallbackDoneThisLaunch.remove(accountID)
            }
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"]
            as? String ?? "?"
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("Muse Launcher identity diagnostics")
        lines.append("App: \(version) (\(build))  Date: \(formatter.string(from: Date()))")
        // Host + path from the live URL (never query), so the
        // report names the exact page even when no script ran.
        let currentURL = webViews[accountID]?.url
        let host = currentURL?.host ?? diagString(page, "host") ?? "muse.ai"
        let livePath = currentURL?.path ?? ""
        let path = livePath.isEmpty
            ? (diagString(page, "path") ?? "(unknown)")
            : livePath
        lines.append("Page: \(host)\(path)  (\(pageNote))")
        let isAccountCenter = (page["isMetaAccountCenter"] as? Bool) == true
            || URLPolicy.isMetaIdentityHost(currentURL?.host)
        lines.append(
            "Current: \(host)\(path)"
                + " accountCenter=\(isAccountCenter ? "yes" : "no")"
        )
        lines.append("Login state: \(login)")
        lines.append(
            "Cookies (muse.ai, names only): "
                + (cookieNames.isEmpty ? "(none)" : cookieNames.joined(separator: ", "))
        )
        lines.append("Cookie route: \(cookieIdentity.map { "hit \($0)" } ?? "miss")")

        // Endpoints: status + top-level field names, never values.
        var apiIdentity: String?
        lines.append("Endpoints:")
        let endpoints = diagArray(page, "endpoints")
        if endpoints.isEmpty {
            lines.append("  (not run)")
        }
        for entry in endpoints {
            guard let item = entry as? [String: Any] else { continue }
            let endpointPath = diagString(item, "path") ?? "?"
            let status = diagInt(item, "status") ?? 0
            let type = diagString(item, "type") ?? "none"
            let keys = diagStringArray(item, "keys")
            let identity = diagString(item, "identity")
            if apiIdentity == nil { apiIdentity = identity }
            lines.append(
                "  \(endpointPath) -> \(status) type=\(type)"
                    + " keys=[\(keys.joined(separator: ","))]"
                    + " identity=\(identity ?? "-")"
            )
        }

        // Settings/account pages fetched in page context.
        let settingsIdentity = diagString(page, "settingsIdentity")
        var settingsCandidateCount = 0
        lines.append("Settings pages:")
        let settingsPages = diagArray(page, "settingsPages")
        if settingsPages.isEmpty {
            lines.append("  (not run)")
        }
        for entry in settingsPages {
            guard let item = entry as? [String: Any] else { continue }
            let pagePath = diagString(item, "path") ?? "?"
            let status = diagInt(item, "status") ?? 0
            let type = diagString(item, "type") ?? "none"
            let candidates = diagCandidates(item)
            settingsCandidateCount += candidates.count
            var line = "  \(pagePath) -> \(status) type=\(type)"
                + " size=\(diagInt(item, "size") ?? 0)B"
                + " emailHits=\(diagInt(item, "emailHits") ?? 0)"
                + " phoneHits=\(diagInt(item, "phoneHits") ?? 0)"
                + " hints=[\(diagStringArray(item, "hints").joined(separator: ","))]"
                + " candidates=\(formatCandidates(candidates))"
            if let finalPath = diagString(item, "finalPath"),
               finalPath != pagePath {
                line += " final=\(finalPath)"
            }
            if let skipped = diagString(item, "skipped") {
                line += " skipped=\(skipped)"
            }
            lines.append(line)
        }

        // Script tags / RSC flight payload.
        let scripts = diagDict(page, "scripts")
        let scriptCandidates = diagCandidates(scripts)
        lines.append(
            "Scripts: count=\(diagInt(scripts, "count") ?? 0)"
                + " total=\(diagInt(scripts, "total") ?? 0)B"
                + " __next_f=\((scripts["hasNextF"] as? Bool) == true ? "yes" : "no")"
                + " emailHits=\(diagInt(scripts, "emailHits") ?? 0)"
                + " phoneHits=\(diagInt(scripts, "phoneHits") ?? 0)"
                + " hints=[\(diagStringArray(scripts, "hints").joined(separator: ","))]"
        )
        lines.append("Script candidates: \(formatCandidates(scriptCandidates))")

        let html = diagDict(page, "html")
        let htmlCandidates = diagCandidates(html)
        lines.append(
            "HTML: size=\(diagInt(html, "size") ?? 0)B"
                + " emailHits=\(diagInt(html, "emailHits") ?? 0)"
                + " phoneHits=\(diagInt(html, "phoneHits") ?? 0)"
        )
        lines.append("HTML candidates: \(formatCandidates(htmlCandidates))")

        let embeddedIdentity = diagString(page, "embeddedIdentity")
        lines.append("Embedded JSON: \(embeddedIdentity.map { "hit \($0)" } ?? "miss")")

        lines.append("Storage local keys: \(formatStorageKeys(diagArray(page, "storageLocal")))")
        lines.append("Storage session keys: \(formatStorageKeys(diagArray(page, "storageSession")))")
        let storageIdentity = diagString(page, "storageIdentity")
        let storageCandidates = diagStringArray(page, "storageCandidates")
        lines.append(
            "Storage identity: \(storageIdentity.map { "hit \($0)" } ?? "miss")"
                + " candidates=[\(storageCandidates.joined(separator: ", "))]"
        )

        // IndexedDB structure + sampled identity.
        let indexedDB = diagDict(page, "indexedDB")
        let idbIdentity = diagString(indexedDB, "identity")
        lines.append(
            "IndexedDB: available=\((indexedDB["available"] as? Bool) == true ? "yes" : "no")"
                + " sampled=\(diagInt(indexedDB, "sampled") ?? 0)"
                + " identity=\(idbIdentity ?? "-")"
        )
        let idbDatabases = diagArray(indexedDB, "databases")
        if idbDatabases.isEmpty {
            lines.append("  (no databases)")
        }
        for entry in idbDatabases {
            guard let item = entry as? [String: Any] else { continue }
            let name = diagString(item, "name") ?? "?"
            let stores = diagStringArray(item, "stores")
            let skippedStores = diagStringArray(item, "skippedStores")
            var line = "  \(name) stores=[\(stores.joined(separator: ","))]"
                + " sampled=\(diagInt(item, "sampled") ?? 0)"
                + " identity=\(diagString(item, "identity") ?? "-")"
            if !skippedStores.isEmpty {
                line += " skipped=[\(skippedStores.joined(separator: ","))]"
            }
            lines.append(line)
        }

        let dom = diagDict(page, "dom")
        var domDescriptions: [String] = []
        for entry in diagArray(dom, "candidates") {
            guard let item = entry as? [String: Any],
                  let value = diagString(item, "v") else { continue }
            let area = diagString(item, "area") ?? "?"
            domDescriptions.append("\(value) @\(area)")
        }
        lines.append(
            "DOM candidates: "
                + (domDescriptions.isEmpty
                    ? "(none)" : domDescriptions.joined(separator: ", "))
        )

        if currentDeepRan {
            lines.append(
                "Current page deep scan: emailHits=\(currentDeepEmailHits)"
                    + " candidates=[\(currentDeepCandidates.joined(separator: ", "))]"
                    + " identity=\(currentDeepIdentity ?? "-")"
            )
        }

        lines.append(
            "Meta fallback (hidden web view): "
                + (identityMetaFallbackResults[accountID] ?? "not-run")
        )

        lines.append(
            "Assistant avatar: "
                + (assistantAvatarSummaries[accountID] ?? "not-run")
        )

        let rscHit = (scriptCandidates + htmlCandidates)
            .contains { $0.hint || $0.strong }
        let metaHit = metaFallbackIdentity != nil
            || currentDeepIdentity != nil
            || !currentDeepCandidates.isEmpty
            || (identityMetaFallbackResults[accountID]?.contains(":hit ") == true)
            || (isAccountCenter && !domDescriptions.isEmpty)
        lines.append(
            "Routes: cookie=\(cookieIdentity != nil ? "hit" : "miss")"
                + " api=\(apiIdentity != nil ? "hit" : "miss")"
                + " settings=\(settingsIdentity != nil ? "hit" : (settingsCandidateCount > 0 ? "candidate" : "miss"))"
                + " rsc=\(rscHit ? "candidate" : "miss")"
                + " idb=\(idbIdentity != nil ? "hit" : "miss")"
                + " embedded=\(embeddedIdentity != nil ? "hit" : "miss")"
                + " storage=\(storageIdentity != nil ? "hit" : "miss")"
                + " dom=\(domDescriptions.isEmpty ? "miss" : "candidate")"
                + " meta=\(metaHit ? "hit/candidate" : "miss")"
        )
        return lines.joined(separator: "\n")
    }

    private struct DiagCandidate {
        var value: String
        var hint: Bool
        var strong: Bool
    }

    private func diagCandidates(_ dict: [String: Any]) -> [DiagCandidate] {
        diagArray(dict, "candidates").compactMap { entry in
            guard let item = entry as? [String: Any],
                  let value = diagString(item, "v") else { return nil }
            return DiagCandidate(
                value: value,
                hint: (item["hint"] as? Bool) == true,
                strong: (item["strong"] as? Bool) == true
            )
        }
    }

    private func formatCandidates(_ candidates: [DiagCandidate]) -> String {
        if candidates.isEmpty { return "(none)" }
        return candidates.map { candidate in
            var flags: [String] = []
            if candidate.hint { flags.append("hint") }
            if candidate.strong { flags.append("strong-key") }
            return flags.isEmpty
                ? candidate.value
                : "\(candidate.value) (\(flags.joined(separator: ",")))"
        }.joined(separator: ", ")
    }

    private func formatStorageKeys(_ entries: [Any]) -> String {
        let parts: [String] = entries.compactMap { entry in
            guard let item = entry as? [String: Any],
                  let key = diagString(item, "k") else { return nil }
            return "\(key)(\(diagInt(item, "len") ?? 0))"
        }
        return parts.isEmpty ? "(none)" : parts.joined(separator: ", ")
    }

    private func diagString(_ dict: [String: Any], _ key: String) -> String? {
        guard let value = dict[key] as? String, !value.isEmpty else {
            return nil
        }
        return value
    }

    private func diagInt(_ dict: [String: Any], _ key: String) -> Int? {
        (dict[key] as? NSNumber)?.intValue
    }

    private func diagArray(_ dict: [String: Any], _ key: String) -> [Any] {
        dict[key] as? [Any] ?? []
    }

    private func diagDict(_ dict: [String: Any], _ key: String) -> [String: Any] {
        dict[key] as? [String: Any] ?? [:]
    }

    private func diagStringArray(_ dict: [String: Any], _ key: String) -> [String] {
        diagArray(dict, key).compactMap { $0 as? String }
    }
}
