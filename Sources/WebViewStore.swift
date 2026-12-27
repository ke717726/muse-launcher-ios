import Combine
import CryptoKit
import Foundation
import ImageIO
import UIKit
import WebKit

/// Load progress for the selected account, isolated in its own
/// observable: progress ticks arrive up to ~10x/sec while loading,
/// and publishing them through WebViewStore redrew the whole
/// ContentView (toolbar, account bar, every BrowserWebView
/// representable) per tick. Only the thin progress-bar view
/// observes this; nil hides the bar.
@MainActor
final class NavigationProgressModel: ObservableObject {
    @Published private(set) var value: Double?
    func update(_ newValue: Double?) {
        if value != newValue { value = newValue }
    }
}

struct BrowserNavigationState: Equatable {
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress = 0.0
    var currentURL: URL?
    /// "domain/code" of the last main-frame navigation
    /// failure, nil after a successful finish. Surfaced in
    /// the UI overlay: a silent blank page is undiagnosable.
    var loadError: String?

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
    /// Selected account's navigation state WITHOUT live progress:
    /// `progress` in the published copy is pinned to 0 and the
    /// real value flows through `progressModel`, so a progress-only
    /// tick never republishes this (and never redraws ContentView).
    @Published private(set) var selectedNavigationState = BrowserNavigationState()
    let progressModel = NavigationProgressModel()
    @Published private(set) var terminatedAccountIDs: Set<UUID> = []
    /// Why an account's first load was withheld (fail-closed
    /// proxy / pending-cookie cleanup / store migration). Set
    /// in makeWebView, cleared once a load is actually issued;
    /// the UI overlays the reason with retry / edit-proxy
    /// actions instead of leaving a silent blank page.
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
    /// Serializes the legacy data-store cookie migration per
    /// account across web-view rebuilds: two migrations from
    /// the same source store must not race (the first deletes
    /// it, the second would copy emptiness over the session).
    private var storeMigrationTasks: [UUID: Task<Void, Never>] = [:]
    /// Identity of the task currently registered in
    /// storeMigrationTasks per account. A finishing migration
    /// only clears the registration when its token still
    /// matches, so a superseded task completing late cannot
    /// unregister the newer task that replaced it.
    private var storeMigrationTokens: [UUID: UUID] = [:]
    /// Migration generation per account, bumped on account
    /// deletion. A migration task captures its generation and
    /// re-checks it (plus its token) after every await: a task
    /// whose generation moved on must not touch the store
    /// mapping, delete a store, apply pending cookies, or
    /// record the cache purge for a deleted account.
    private var storeMigrationGenerations: [UUID: Int] = [:]
    /// Last explicit use per account (persisted), feeding the
    /// adaptive prewarm order across launches.
    private var lastUsedAt: [UUID: Date] = [:]
    private static let lastUsedDefaultsKey = "ml.accountLastUsed.v1"
    /// Live web-view cap, adaptive to physical memory: <=3 GiB
    /// devices keep only the foreground page (a second WebContent
    /// process is what gets the app jetsammed there), larger
    /// devices keep current + most recent.
    static var maxLiveWebViews: Int {
        // Low Power Mode also drops to one live page: a second
        // WebContent process is pure background burn there
        // (idea: NX VideoPrewarmManager low-power gating).
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return 1 }
        return ProcessInfo.processInfo.physicalMemory <= 3 * 1024 * 1024 * 1024 ? 1 : 2
    }

    enum LoadBlockedReason: Equatable {
        case proxyUnusable
        case cookieCleanupFailed
        case cookieMigrationFailed
        case initialLoadTimedOut

        var localizationKey: String {
            switch self {
            case .proxyUnusable: return "load_blocked_proxy"
            case .cookieCleanupFailed: return "load_blocked_cookie"
            case .cookieMigrationFailed, .initialLoadTimedOut:
                return "load_blocked_migration"
            }
        }
    }

    /// Hash of the proxy settings+password each live web view
    /// was built with; a mismatch forces a rebuild so the new
    /// proxy takes effect on a fresh store/connection pool.
    private var appliedProxyFingerprints: [UUID: String] = [:]
    /// Latest proxy fingerprint this store has been told about
    /// per account (via invalidateStaleProxyWebViews / webView /
    /// makeWebView), as opposed to the fingerprint a live page
    /// was built with. The hidden Meta probe checks both
    /// against the fingerprint it started under, so a proxy
    /// edit that has not rebuilt the visible page yet still
    /// aborts the probe instead of loading under the old route.
    private var latestKnownProxyFingerprints: [UUID: String] = [:]

    private var webViews: [UUID: WKWebView] = [:]
    private var delegates: [UUID: BrowserWebViewDelegate] = [:]
    /// Incremented by explicit loads so a pending initial navigation
    /// cannot overwrite a conversation the user just opened.
    private var loadGenerations: [UUID: Int] = [:]
    private var taskProbeDeferred = false
    private var autoApproveDeferred = false
    private var autoApprovePendingRestartID: UUID?
    private var keyboardVisibilityCancellable: AnyCancellable?
    /// Account whose page currently has auto-approve / task probe
    /// started by applyAutoApprove/applyTaskProbe, so applying
    /// only ever touches the selected account plus the previously
    /// applied one instead of evaluating JS in every web view.
    private var autoApproveAppliedAccountID: UUID?
    private var taskProbeAppliedAccountID: UUID?
    /// Page-finished account whose probe restart was deferred for
    /// the keyboard; replayed when the deferred apply runs.
    private var taskProbePendingRestartID: UUID?
    /// nonisolated(unsafe): written once on the MainActor in
    /// makeWebView and read only in deinit, where no live
    /// reference to self remains, so unregistering there
    /// needs no isolation hop.
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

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
                // A hidden page must not keep playing media (the
                // second live web view otherwise decodes audio/
                // video invisibly). JS is deliberately NOT paused:
                // task-board/workflow probes run on the background
                // account by design.
                previous.pauseAllMediaPlayback(completionHandler: nil)
            }
            publishSelectedNavigationState()
            applyAutoApprove(); applyTaskProbe()
        }
    }

    init() {
        // B3/C4: compile enabled rule lists now so the first
        // web view can install them synchronously (applyCached)
        // instead of navigating before the async compile lands.
        ContentRuleLists.prewarm()
        // Stop an already-injected auto-approve scanner the
        // moment the keyboard comes up (its interval/mutation
        // scans otherwise keep running under typing, only
        // throttled), and restart it once the keyboard is gone.
        // KeyboardActivityCenter is MainActor-isolated and emits
        // synchronously from setVisible on the main thread, so
        // the stop lands in the same turn as willShow. The
        // emitted value is passed through explicitly: @Published
        // subscribers run before the stored value flips.
        keyboardVisibilityCancellable = KeyboardActivityCenter.shared
            .$isVisible
            .dropFirst()
            .sink { [weak self] visible in
                MainActor.assumeIsolated {
                    self?.handleKeyboardVisibilityChange(visible)
                }
            }
    }

    deinit {
        // The block observer otherwise outlives the store in
        // NotificationCenter's registry (its closure holds
        // self weakly, so it would only ever no-op, but the
        // registration itself must not leak).
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(
                memoryWarningObserver
            )
        }
    }

    /// Republishes the selected account's stored navigation state
    /// (empty when nothing is selected / it has no state yet).
    private func publishSelectedNavigationState() {
        var state = selectedAccountID.flatMap { navigationStates[$0] }
            ?? BrowserNavigationState()
        // Progress goes to the isolated model; the published
        // state only changes on back/forward/loading/URL flips.
        let progress = state.progress
        state.progress = 0
        if selectedNavigationState != state {
            selectedNavigationState = state
        }
        progressModel.update(
            state.isLoading && progress < 1
                ? min(1, max(0, progress.isFinite ? progress : 0))
                : nil
        )
    }

    /// Pauses media in every live page (app backgrounding). JS
    /// timers are left alone; iOS suspends the process anyway.
    func pauseAllMedia() {
        for webView in webViews.values {
            webView.pauseAllMediaPlayback(completionHandler: nil)
        }
        hiddenMetaReservation?.webView
            .pauseAllMediaPlayback(completionHandler: nil)
    }

    private func setLoadBlockedReason(_ reason: LoadBlockedReason?, for accountID: UUID) {
        if loadBlockedReasons[accountID] != reason {
            loadBlockedReasons[accountID] = reason
        }
        // Mirror onto the delegate so its termination/refresh
        // recovery paths fail closed too, not just load().
        delegates[accountID]?.loadBlocked = reason != nil
        // A newly blocked account must not keep a hidden Meta
        // probe loading around the block: its data store proxy
        // configuration is being torn down (or was never
        // usable), so continuing could go direct. The probe's own
        // re-checks are the backstop; this stops the in-flight
        // load now.
        if reason != nil {
            cancelHiddenMeta(accountID: accountID, reason: "load-blocked")
        }
    }
    var taskBoardEnabled: Bool = false {
        didSet { if oldValue != taskBoardEnabled { applyTaskProbe() } }
    }
    /// App language, mirrored onto delegates for download alerts.
    var languageMode: LanguageMode = .system {
        didSet {
            guard oldValue != languageMode else { return }
            for delegate in delegates.values {
                delegate.languageMode = languageMode
            }
        }
    }
    /// Called after a page finishes loading (login-state refresh etc.).
    var onPageFinished: ((UUID) -> Void)?

    static let homeURL = URLPolicy.homeURL

    func webView(
        for account: Account, recordUse: Bool = true
    ) -> WKWebView {
        touch(account.id, recordUse: recordUse)
        let currentFingerprint = proxyFingerprint(for: account)
        latestKnownProxyFingerprints[account.id] = currentFingerprint
        if let existingWebView = webViews[account.id] {
            if appliedProxyFingerprints[account.id]
                == currentFingerprint {
                return existingWebView
            }
            // Proxy changed: rebuild so the new configuration
            // is set on the (possibly new) data store before the
            // replacement web view loads. removeWebView cancels
            // a running hidden Meta probe for this account
            // first: it shares the source data store, so it must
            // not keep loading (old proxy, new proxy, or direct
            // while blocked) across the change.
            let resumeURL = existingWebView.url
                ?? queuedLoadURLs[account.id] ?? resumeURLs[account.id]
                ?? LastChatURLStore.load(accountID: account.id)
            removeWebView(
                for: account.id, hiddenMetaCancelReason: "proxy-changed"
            )
            return makeWebView(
                for: account, initialURL: resumeURL ?? Self.homeURL
            )
        }
        // A9: seed from the persisted last chat URL when this
        // launch has no in-memory resume URL yet (validated
        // https muse.ai chat URLs only; see LastChatURLStore).
        return makeWebView(
            for: account,
            initialURL: resumeURLs[account.id]
                ?? LastChatURLStore.load(accountID: account.id)
                ?? Self.homeURL
        )
    }

    /// Tears down every non-selected live web view whose
    /// applied proxy fingerprint no longer matches its
    /// account's current configuration (endpoint, password or
    /// forceProxy). The selected account is left for
    /// `webView(for:)` to rebuild in place; a background page
    /// must not keep loading under the old configuration (e.g.
    /// direct after forceProxy was just switched on) until the
    /// user happens to select it. The resume URL is kept, so
    /// selecting it later rebuilds with the new configuration
    /// on the same page. Evicted accounts have no live view
    /// and need nothing.
    func invalidateStaleProxyWebViews(accounts: [Account]) {
        // Record every account's current fingerprint and cancel
        // a running hidden Meta probe whose account's proxy
        // configuration changed (or whose account is gone),
        // including the selected account: its visible page is
        // rebuilt by webView(for:) right after this, but the
        // hidden probe shares the data store and must stop
        // before that rebuild rewrites its proxy configuration,
        // not whenever its next poll happens to notice.
        for account in accounts {
            latestKnownProxyFingerprints[account.id] =
                proxyFingerprint(for: account)
        }
        if let reservation = hiddenMetaReservation {
            if let account = accounts.first(where: {
                $0.id == reservation.accountID
            }) {
                if reservation.proxyFingerprint
                    != latestKnownProxyFingerprints[account.id] {
                    cancelHiddenMeta(reason: "proxy-changed")
                }
            } else {
                cancelHiddenMeta(reason: "account-removed")
            }
        }
        for account in accounts where account.id != selectedAccountID {
            guard let webView = webViews[account.id],
                  appliedProxyFingerprints[account.id]
                    != proxyFingerprint(for: account) else {
                continue
            }
            if let url = webView.url { resumeURLs[account.id] = url }
            removeWebView(
                for: account.id, hiddenMetaCancelReason: "proxy-changed"
            )
            recentAccountIDs.removeAll { $0 == account.id }
        }
    }

    private func touch(_ id: UUID, recordUse: Bool = true) {
        recentAccountIDs.removeAll { $0 == id }
        recentAccountIDs.append(id)
        // Prewarm must not count as use, or the ranking would
        // reinforce its own pick forever.
        guard recordUse else { return }
        lastUsedAt[id] = Date()
        // Persisted for prewarm ranking; small dict, written on
        // explicit account use only (never on page ticks).
        let keyed = Dictionary(
            lastUsedAt.map {
                ($0.key.uuidString, $0.value.timeIntervalSince1970)
            },
            uniquingKeysWith: { first, _ in first }
        )
        UserDefaults.standard.set(
            keyed, forKey: Self.lastUsedDefaultsKey
        )
    }

    private func loadLastUsedAt() {
        guard lastUsedAt.isEmpty,
              let keyed = UserDefaults.standard.dictionary(
                  forKey: Self.lastUsedDefaultsKey
              ) else { return }
        for (key, value) in keyed {
            if let id = UUID(uuidString: key),
               let stamp = (value as? NSNumber)?.doubleValue {
                lastUsedAt[id] = Date(timeIntervalSince1970: stamp)
            }
        }
    }

    /// Adaptive prewarm order (innovation): accounts ranked by
    /// recent use decayed over 7 days, weighted by recorded
    /// proxy health (direct accounts are neutral-healthy, a
    /// repeatedly failing proxy sinks). Low Power Mode or a
    /// single-live-web-view device prewarms nothing -- the
    /// second WebContent process is exactly the burn those
    /// modes exist to avoid. Returns at most the number of
    /// spare live slots, best first, excluding the selected
    /// account and any account already live or load-blocked.
    func prewarmCandidates(accounts: [Account]) -> [Account] {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            return []
        }
        let spare = Self.maxLiveWebViews - liveWebViewCount
        guard spare > 0 else { return [] }
        loadLastUsedAt()
        let now = Date()
        func score(_ account: Account) -> Double {
            let recency: Double
            if let used = lastUsedAt[account.id] {
                let ageDays = max(
                    0, now.timeIntervalSince(used) / 86400
                )
                recency = exp(-ageDays / 7)
            } else if let index = recentAccountIDs.firstIndex(
                of: account.id
            ) {
                recency = Double(index + 1)
                    / Double(max(1, recentAccountIDs.count))
            } else {
                recency = 0.1
            }
            let health = ProxyHealthStore.record(for: account)?
                .score ?? 0.75
            // A proxy in repeated failure is not worth a live
            // page: it would only sit on the blocked overlay.
            if let record = ProxyHealthStore.record(for: account),
               record.consecutiveFailures >= 3 {
                return -1
            }
            return recency * 0.65 + health * 0.35
        }
        return accounts
            .filter {
                $0.id != selectedAccountID
                    && webViews[$0.id] == nil
                    && loadBlockedReasons[$0.id] == nil
                    && !CookieService.isAccountDeleted($0.id)
            }
            .sorted { score($0) > score($1) }
            .prefix(spare)
            .filter { score($0) >= 0 }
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

    /// Forces a rebuild (e.g. blocked retry) preserving the page.
    @discardableResult
    func rebuildWebView(for account: Account) -> WKWebView {
        // A blocked page never loaded, so its web view URL is nil:
        // fall back to the queued/resume target (the initial URL
        // saved when the block was set, or a load requested while
        // blocked) instead of dropping the user back home.
        let resumeURL = webViews[account.id]?.url
            ?? queuedLoadURLs[account.id] ?? resumeURLs[account.id]
        // A rebuild rewrites the shared data store's proxy
        // configuration; a hidden probe running under the old
        // one is cancelled by removeWebView/makeWebView rather
        // than carried across.
        latestKnownProxyFingerprints[account.id] =
            proxyFingerprint(for: account)
        removeWebView(
            for: account.id, hiddenMetaCancelReason: "proxy-changed"
        )
        return makeWebView(for: account, initialURL: resumeURL ?? Self.homeURL)
    }

    /// Stable data-store identifier for a proxied account:
    /// derived only from account + proxy fingerprint, with no
    /// per-launch salt, so the same persistent store (cookies,
    /// localStorage, IndexedDB) is reused across launches -- no
    /// re-login per launch. Only a fingerprint change yields a
    /// new identifier, and makeWebView's initial-load task
    /// migrates cookies from the previous store then. A direct
    /// account (no proxy settings) uses its own id. Note the
    /// fingerprint includes forceProxy: toggling it alone with
    /// settings present also rotates the store, which is
    /// harmless (cookies migrate) and keeps one derivation.
    private func dataStoreIdentifier(
        for account: Account, fingerprint: String
    ) -> UUID {
        guard account.proxySettings != nil else { return account.id }
        let material = account.id.uuidString + "|" + fingerprint
        var bytes = Array(
            SHA256.hash(data: Data(material.utf8)).prefix(16)
        )
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func proxyFingerprint(for account: Account) -> String {
        // forceProxy is part of the fingerprint: toggling it
        // with no proxy settings must still rebuild, or the
        // existing direct web view would keep loading fail-open.
        let material = (account.proxySettings?.fingerprintMaterial(
            password: ProxyCredentialStore.password(for: account.id)
        ) ?? "direct") + "|force=\(account.forceProxy)"
        // HMAC under a Keychain random key, never a plain hash:
        // the fingerprint is persisted (cache-purge record) and
        // derives the data-store identifier, so a plain SHA-256
        // of endpoint+username+password would be an offline
        // password-guessing oracle.
        return ProxyFingerprint.hex(material: material)
    }

    private func makeWebView(for account: Account, initialURL: URL) -> WKWebView {
        // Final guard before this account's data-store proxy
        // configuration is rewritten below: a hidden Meta probe
        // shares that store, so one running under a different
        // fingerprint is cancelled here even if a rebuild path
        // forgot to cancel it first. (Same-fingerprint rebuilds
        // still cancel via removeWebView's source-removed path.)
        let currentFingerprint = proxyFingerprint(for: account)
        latestKnownProxyFingerprints[account.id] = currentFingerprint
        if let reservation = hiddenMetaReservation,
           reservation.accountID == account.id,
           reservation.proxyFingerprint != currentFingerprint {
            cancelHiddenMeta(reason: "proxy-changed")
        }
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
        // iOS 17+ persistent, per-account website data store.
        // Cookies, local storage, IndexedDB and cache are
        // isolated per account; a proxied account's store
        // identifier is derived from account + proxy
        // fingerprint (see dataStoreIdentifier). MainActor
        // only: creating a data store off-main traps in WebKit.
        // proxyConfigurations is written here, before the web
        // view exists and before any navigation, so the store
        // is never first used under a stale/direct route.
        // A previous store (proxy fingerprint changed, or a
        // legacy rotated mapping from an older build) is
        // migrated from by the initial-load task below, before
        // the first navigation.
        let storeIdentifier = dataStoreIdentifier(
            for: account, fingerprint: currentFingerprint
        )
        let dataStore = WKWebsiteDataStore(
            forIdentifier: storeIdentifier
        )
        var proxyUsable = true
        if let settings = account.proxySettings {
            if let proxy = settings.makeConfiguration(
                password: ProxyCredentialStore.password(for: account.id)
            ) {
                dataStore.proxyConfigurations = [proxy]
            } else {
                // Configured but unusable proxy: fail closed by
                // not navigating at all rather than silently
                // going direct.
                proxyUsable = false
                dataStore.proxyConfigurations = []
                setLoadBlockedReason(.proxyUnusable, for: account.id)
                // Persist where this page was headed so fixing
                // the proxy and retrying returns there, not
                // home. A queued explicit load is newer and wins.
                resumeURLs[account.id] =
                    queuedLoadURLs[account.id] ?? initialURL
            }
        } else if account.forceProxy {
            // forceProxy with no proxy configured: fail closed
            // exactly like an unusable proxy. Loading direct
            // here would silently expose the real IP the user
            // asked to hide; block with the same reason/overlay.
            proxyUsable = false
            dataStore.proxyConfigurations = []
            setLoadBlockedReason(.proxyUnusable, for: account.id)
            resumeURLs[account.id] =
                queuedLoadURLs[account.id] ?? initialURL
        } else {
            dataStore.proxyConfigurations = []
        }
        appliedProxyFingerprints[account.id] = currentFingerprint
        configuration.websiteDataStore = dataStore
        configuration.allowsInlineMediaPlayback = true
        // No autoplay: [] let any page start audio/video (and its
        // decoder) unprompted, including in the hidden second web
        // view. A tap on the page's own play control still counts
        // as the required user action.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        installUserScripts(on: configuration.userContentController)
        // B3/C4: install already-compiled rule lists now; if
        // prewarm has not landed yet, compile+install async
        // (the first navigation is still gated on the pending-
        // cookie task below, so this normally lands first).
        ContentRuleLists.applyCached(
            to: configuration.userContentController
        )
        let ruleListsPending =
            (FeatureFlags.domainLockEnabled
                && ContentRuleListCache.shared.cached(
                    identifier: ContentRuleLists.domainLockIdentifier
                ) == nil)
            || (FeatureFlags.trackerBlockingEnabled
                && ContentRuleListCache.shared.cached(
                    identifier: ContentRuleLists.trackerBlockingIdentifier
                ) == nil)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        // A1 + C1: desktop-UA preference (default off = mobile
        // Safari UA, the previous hard-coded value) and native
        // find-in-page. reload: false -- nothing loaded yet.
        FeatureWeb.configure(webView: webView, reloadForUA: false)
        webView.allowsBackForwardNavigationGestures = true
        if ruleListsPending {
            Task { @MainActor [weak webView] in
                guard let webView else { return }
                await ContentRuleLists.apply(
                    to: webView.configuration.userContentController
                )
            }
        }
        webView.overrideUserInterfaceStyle = themeDark ? .dark : .light
        webView.backgroundColor = themeBackgroundColor
        webView.isOpaque = true

        let delegate = BrowserWebViewDelegate(
            accountID: account.id,
            onStateChange: { [weak self] accountID, state in
                Task { @MainActor in
                    guard let self else { return }
                    // A9: persist the last chat URL on real URL
                    // changes only (progress ticks carry the
                    // same URL; validated + deduped in the store
                    // helper, so this is not a defaults write
                    // per tick).
                    if self.navigationStates[accountID]?.currentURL
                        != state.currentURL {
                        self.saveLastChatURL(
                            state.currentURL, accountID: accountID
                        )
                    }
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
        delegate.languageMode = languageMode
        // blob:/data: download hook posts here; registered before
        // the initial-load task navigates, removed in
        // removeWebView. The user script itself is (re)installed
        // by installUserScripts, including on theme changes.
        webView.configuration.userContentController.add(
            delegate,
            name: BrowserWebViewDelegate.downloadMessageHandlerName
        )
        // A block may already be set before the delegate
        // exists; later changes sync via the setter.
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
        // 8s timeout: pending-cookie replay must never hang first load.
        var initialLoadFinished = false
        // Weak webView: this closure is retained by the
        // migration task registered in storeMigrationTasks, so
        // a strong capture would keep a removed page (and its
        // WebContent process) alive for as long as the
        // registration lingers. A deallocated page is a
        // superseded page; the identity guard below already
        // treats it as such.
        let finishInitialLoad: @MainActor (
            Bool, LoadBlockedReason
        ) -> Void = { [weak self, weak webView] cleared, blockedReason in
            guard let self, !initialLoadFinished else { return }
            initialLoadFinished = true
            // A newer web view superseded this one; it owns the
            // pending/blocked state now. (Explicit loads during
            // the pending window queue instead of bumping the
            // generation, so they never supersede this task.)
            guard let webView,
                  (self.loadGenerations[accountID] ?? 0) == generation,
                  self.webViews[accountID] === webView else { return }
            self.initialLoadPending.remove(accountID)
            if !cleared {
                // Fail-closed: pending cookies not cleared, store
                // migration failed, or the gate timed out.
                // Navigating now would fork the session away
                // from the previous store (or replay pending
                // cookies). Stay blocked with a retry overlay;
                // save the target for the rebuild. The proxy
                // reason, if any, takes precedence: it is the
                // one the user must fix first.
                self.setLoadBlockedReason(
                    proxyUsable ? blockedReason : .proxyUnusable,
                    for: accountID
                )
                self.resumeURLs[accountID] =
                    self.queuedLoadURLs[accountID] ?? initialURL
                return
            }
            guard proxyUsable else {
                // Migration/pending gates passed but the proxy
                // is unusable (or forceProxy with none): the
                // block set in makeWebView stands; never load
                // direct. Save the target for the fixing rebuild.
                self.setLoadBlockedReason(.proxyUnusable, for: accountID)
                self.resumeURLs[accountID] =
                    self.queuedLoadURLs[accountID] ?? initialURL
                return
            }
            self.setLoadBlockedReason(nil, for: accountID)
            // A load queued while pending/blocked (including one
            // requested in the window after a fixing rebuild but
            // before this task cleared the old reason) wins over
            // the initial URL and is not swallowed.
            let requested = self.queuedLoadURLs.removeValue(
                forKey: accountID
            ) ?? initialURL
            let target = Self.validatedLoadURL(requested) ?? Self.homeURL
            self.resumeURLs[accountID] = target
            webView.load(URLRequest(url: target))
        }
        // Store migration: when the proxy fingerprint changed
        // (or an older build left a rotated-store mapping), the
        // previous store's cookies are copied into this web
        // view's store and verified by read-back before the
        // first navigation, so the session survives the
        // identifier change. Only after a verified copy is the
        // mapping rewritten to the new identifier (or cleared
        // when the new store is account.id) and the old store
        // deleted. A failed copy keeps the mapping pointing at
        // the old store for the next attempt and blocks
        // navigation (fail-closed) instead of forking the
        // session between stores.
        //
        // Stale-route purge: WebKit can keep hosts it has
        // already reached on their old route after
        // proxyConfigurations changes, so a store whose pages
        // (or service worker) were fetched direct can keep
        // sending API hosts direct. Once per proxy fingerprint
        // (first proxy enable, any fingerprint change, and the
        // first launch after this purge shipped, when no record
        // exists yet) the network-cache data types are cleared
        // before the first navigation; cookies/localStorage/
        // IndexedDB are kept, so the login survives. The
        // cleared fingerprint is recorded only after the purge
        // completes, so a hang/crash retries next launch
        // instead of skipping it forever.
        let clearedFingerprintKey =
            "ml.networkCacheClearedFingerprint.\(accountID.uuidString)"
        let needsNetworkCacheClear = account.proxySettings != nil
            && UserDefaults.standard.string(
                forKey: clearedFingerprintKey
            ) != currentFingerprint
        // True only once migration, purge AND pending-cookie
        // apply have all finished; the timeout below keys off
        // this, so it can never load ahead of any gate.
        var gateFinished = false
        let previousMigration = storeMigrationTasks[accountID]
        let migrationToken = UUID()
        let migrationGeneration =
            storeMigrationGenerations[accountID] ?? 0
        let expectSourceCookies = account.identity != nil
        // Weak self/webView: the task is registered in
        // storeMigrationTasks, so strong captures would retain
        // the page (via the identity check and, transitively,
        // finishInitialLoad) until a later rebuild happened to
        // replace the registration. The page is owned by
        // webViews while it is current; once removed, this
        // task has nothing left to load into -- but its cookie
        // migration may still be the one that preserves the
        // session, so removal cancels advisorially only and
        // the registration stays until the task finishes,
        // serializing any rebuild's migration behind it.
        let migrationTask = Task { @MainActor [weak self, weak webView] in
            await previousMigration?.value
            @MainActor func unregister() {
                if let self,
                   self.storeMigrationTokens[accountID]
                       == migrationToken {
                    self.storeMigrationTokens.removeValue(
                        forKey: accountID
                    )
                    self.storeMigrationTasks.removeValue(
                        forKey: accountID
                    )
                }
            }
            // Current = this task is still the registered one,
            // its generation was not bumped by account
            // deletion, and the account is not tombstoned.
            // Re-checked after every await before any mutation
            // (mapping write, store deletion, purge record,
            // pending-cookie apply).
            @MainActor func isCurrent() -> Bool {
                guard let self else { return false }
                return self.storeMigrationTokens[accountID]
                        == migrationToken
                    && (self.storeMigrationGenerations[accountID] ?? 0)
                        == migrationGeneration
                    && !CookieService.isAccountDeleted(accountID)
            }
            @MainActor func isLivePage() -> Bool {
                guard let self, let webView else { return false }
                return self.webViews[accountID] === webView
            }
            // Superseded/deleted before migrating: the newer
            // task (serialized behind this one) owns migration
            // from the persisted mapping; copying here could
            // delete its source, and a deleted account must
            // not be resurrected.
            var migrationOK = true
            if isCurrent() {
                // Re-read the mapping: a serialized earlier
                // migration may have moved the session to an
                // intermediate store since makeWebView ran.
                let sourceIdentifier =
                    CookieService.currentIdentifier(for: accountID)
                if sourceIdentifier != storeIdentifier {
                    migrationOK = await CookieService.copyCookies(
                        from: sourceIdentifier, to: storeIdentifier,
                        forAccount: accountID,
                        // A rotated mapping or a known identity
                        // means a session is expected in the
                        // source; reading it empty is a lost
                        // session, not a successful migration.
                        expectSourceCookies: expectSourceCookies
                            || sourceIdentifier != accountID
                    )
                    if migrationOK, isCurrent() {
                        // Mapping first, deletion second: a
                        // crash between them leaves an orphan
                        // store, never a lost session.
                        CookieService.setCurrentIdentifier(
                            storeIdentifier, for: accountID
                        )
                        await CookieService.removeStore(
                            identifier: sourceIdentifier
                        )
                    } else if migrationOK {
                        // Superseded/deleted mid-copy: the copy
                        // landed in this task's target, but the
                        // mapping must not move (the newer task
                        // re-copies from the untouched source;
                        // a deleted account stays deleted).
                        migrationOK = isCurrent()
                    }
                }
            }
            guard migrationOK else {
                gateFinished = true
                if isCurrent() {
                    finishInitialLoad(false, .cookieMigrationFailed)
                }
                unregister()
                return
            }
            // Purge after cookie migration, before first load:
            // the store being loaded from is the one whose
            // stale routes must go. A superseded web view
            // leaves the record unwritten; its replacement
            // recomputes needsNetworkCacheClear and purges.
            if needsNetworkCacheClear, isCurrent(), isLivePage() {
                await Self.clearNetworkCache(of: dataStore)
                // Record only if this purge actually gated the
                // first load: if the ~32s timeout already fired
                // it (purge/migration chain ran long) or the
                // account was deleted mid-purge, leave the
                // record unwritten so the next launch purges
                // again instead of skipping it forever.
                if !initialLoadFinished, isCurrent(), isLivePage() {
                    UserDefaults.standard.set(
                        currentFingerprint,
                        forKey: clearedFingerprintKey
                    )
                }
            }
            // Pending cookies only from the current task: a
            // superseded task applying them would race the
            // newer migration's store choice, and a deleted
            // account's pending cookies were already cleared.
            var cleared = true
            if isCurrent() {
                cleared = await CredentialService
                    .applyPendingCookies(for: accountID)
            }
            gateFinished = true
            if isCurrent() {
                finishInitialLoad(cleared, .cookieCleanupFailed)
            }
            // Self-clear the registration so a completed task
            // (and the previous task it captured for
            // serialization) is released instead of lingering
            // until the next rebuild. The token check keeps a
            // superseded task finishing late from unregistering
            // the newer task that replaced it.
            unregister()
        }
        storeMigrationTokens[accountID] = migrationToken
        storeMigrationTasks[accountID] = migrationTask
        // Timeout must not load ahead of the migration/pending
        // gate (logged-out flash, session fork, pending replay):
        // extend while the gate runs, up to ~32s total, then go
        // blocked with a retry instead of loading anyway. The
        // delegate stays loadBlocked and load() queues meanwhile,
        // so nothing navigates before the gate completes.
        var timeoutAttempts = 0
        func scheduleInitialLoadTimeout() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                MainActor.assumeIsolated {
                    if gateFinished {
                        return
                    } else if timeoutAttempts < 3 {
                        timeoutAttempts += 1
                        scheduleInitialLoadTimeout()
                    } else {
                        finishInitialLoad(
                            false, .initialLoadTimedOut
                        )
                    }
                }
            }
        }
        scheduleInitialLoadTimeout()
        return webView
    }

    /// Clears only the network-cache data types (disk/memory/
    /// fetch cache + service-worker registrations) that can pin
    /// already-reached hosts to a stale direct route. Cookies,
    /// localStorage and IndexedDB are untouched.
    private static func clearNetworkCache(
        of dataStore: WKWebsiteDataStore
    ) async {
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeServiceWorkerRegistrations
        ]
        await withCheckedContinuation { continuation in
            dataStore.removeData(
                ofTypes: types, modifiedSince: .distantPast
            ) {
                continuation.resume()
            }
        }
    }

    func existingWebView(for accountID: UUID) -> WKWebView? {
        webViews[accountID]
    }

    /// A9 dedupe cache: last URL actually written per account,
    /// so SPA route churn to the same conversation does not
    /// rewrite UserDefaults.
    private var lastSavedChatURLs: [UUID: URL] = [:]

    private func saveLastChatURL(_ url: URL?, accountID: UUID) {
        guard let validated = LastChatURLStore.validatedURL(url),
              lastSavedChatURLs[accountID] != validated else {
            return
        }
        if LastChatURLStore.save(validated, accountID: accountID) {
            lastSavedChatURLs[accountID] = validated
        }
    }

    /// A1 settings toggle: apply the new UA to every live web
    /// view (reloads only pages whose UA actually changed).
    func applyDesktopUserAgent(enabled: Bool) {
        for webView in webViews.values {
            DesktopUserAgent.apply(
                to: webView, enabled: enabled, reload: true
            )
        }
    }

    /// B3/C4 settings toggles: re-apply rule lists to every
    /// live web view, then reload the selected page so the
    /// change takes effect immediately (background pages pick
    /// it up on their next navigation; reloading them too
    /// would burn WebContent CPU for invisible pages).
    func applyContentRuleListsToLiveWebViews() {
        let controllers = webViews.values.map {
            $0.configuration.userContentController
        }
        let selected = selectedAccountID.flatMap { webViews[$0] }
        Task { @MainActor in
            for controller in controllers {
                await ContentRuleLists.apply(to: controller)
            }
            selected?.reload()
        }
    }

    /// Toolbar back. Muse is an SPA: tapping a message opens
    /// an in-page menu/dialog/detail that never enters the
    /// WKBackForwardList, so canGoBack stays false (button
    /// disabled) or goBack() leaves the conversation instead
    /// of closing the overlay -- the user could only escape
    /// by tapping the composer, whose focus change dismisses
    /// it. Back therefore means, in order:
    /// 1. close a visible in-page overlay (Escape, the same
    ///    dismissal Radix-style menus/dialogs listen for);
    /// 2. real history back, judged on the live web view,
    ///    not the published snapshot (which can lag SPA
    ///    pushState and wrongly disable the button);
    /// 3. JS history.back() for SPA entries WebKit did not
    ///    surface in canGoBack.
    private static let overlayStillOpenScript = """
        (function(){
          var sels=['[role="dialog"]','[role="alertdialog"]',
            '[role="menu"]','[role="listbox"]',
            '[data-radix-popper-content-wrapper]'];
          for(var i=0;i<sels.length;i++){
            var els=document.querySelectorAll(sels[i]);
            for(var j=0;j<els.length;j++){
              var r=els[j].getBoundingClientRect();
              if(r.width>0&&r.height>0)return true;
            }
          }
          return false;
        })()
        """

    func navigateBack(accountID: UUID) {
        guard let webView = webViews[accountID] else { return }
        let closeOverlay = """
        (function(){
          var sels=['[role="dialog"]','[role="alertdialog"]',
            '[role="menu"]','[role="listbox"]',
            '[data-radix-popper-content-wrapper]'];
          var open=null;
          for(var i=0;i<sels.length&&!open;i++){
            var els=document.querySelectorAll(sels[i]);
            for(var j=0;j<els.length;j++){
              var r=els[j].getBoundingClientRect();
              var cs=getComputedStyle(els[j]);
              if(r.width>0&&r.height>0&&cs.visibility!=='hidden'
                 &&cs.display!=='none'&&cs.opacity!=='0'){
                open=els[j];break;
              }
            }
          }
          if(!open)return false;
          var target=document.activeElement||document.body;
          ['keydown','keyup'].forEach(function(type){
            var e=new KeyboardEvent(type,{key:'Escape',code:'Escape',
              keyCode:27,which:27,bubbles:true,cancelable:true});
            target.dispatchEvent(e);
            document.dispatchEvent(e);
          });
          if(document.activeElement&&document.activeElement!==document.body
             &&open.contains(document.activeElement)){
            document.activeElement.blur();
          }
          return true;
        })()
        """
        webView.evaluateJavaScript(closeOverlay) { [weak self, weak webView] result, _ in
            guard let self, let webView,
                  self.webViews[accountID] === webView else { return }
            if (result as? Bool) == true {
                // Overlay dismissal is async in React; verify it
                // actually closed. If Escape was ignored, fall
                // through to history instead of trapping the user.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak webView] in
                    guard let self, let webView,
                          self.webViews[accountID] === webView else { return }
                    webView.evaluateJavaScript(Self.overlayStillOpenScript) { [weak self, weak webView] again, _ in
                        guard let self, let webView,
                              self.webViews[accountID] === webView else { return }
                        // Still open after Escape: do not trap
                        // the user; history is the last resort.
                        // Closed: this press is fully consumed.
                        if (again as? Bool) == true {
                            self.historyBack(webView)
                        }
                    }
                }
            } else {
                self.historyBack(webView)
            }
        }
    }

    private func historyBack(_ webView: WKWebView) {
        if webView.canGoBack {
            webView.goBack()
        } else {
            webView.evaluateJavaScript(
                "if(window.history.length>1){window.history.back();}",
                completionHandler: nil
            )
        }
    }

    func navigationState(for accountID: UUID) -> BrowserNavigationState {
        navigationStates[accountID] ?? BrowserNavigationState()
    }

    func removeWebView(
        for accountID: UUID,
        hiddenMetaCancelReason: String = "source-removed"
    ) {
        // The hidden Meta probe is bound to this account's live
        // page and data store: tearing the source down (rebuild,
        // eviction, deletion) abandons the probe now instead of
        // leaving it loading from a replaced page. Its poll
        // loops observe the cancellation and tear it down.
        cancelHiddenMeta(
            accountID: accountID, reason: hiddenMetaCancelReason
        )
        // Cancel the initial-load migration advisorially but
        // KEEP its registration: a rebuild right after this
        // must serialize its migration behind the old task
        // (await previousMigration), or the two copies race --
        // the old task deletes the source store while the new
        // one is still reading it, and the new copy reads
        // emptiness over the session. The old task re-checks
        // token/generation/tombstone after every await and
        // unregisters itself when done; its finishInitialLoad
        // is fenced by the generation bump below.
        storeMigrationTasks[accountID]?.cancel()
        // Detach before stopLoading so the resulting KVO
        // ticks cannot publish state for the dying page, and
        // so no trailing publish or recovery reload can fire
        // after teardown. No auto-approve/task-probe stop
        // scripts are evaluated into the page being destroyed:
        // its JS context dies with it.
        delegates[accountID]?.detach()
        if let webView = webViews.removeValue(forKey: accountID) {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            // The controller retains the message handler; drop it
            // so the delegate dies with this web view and a dying
            // page cannot start a download transfer.
            webView.configuration.userContentController
                .removeScriptMessageHandler(
                    forName: BrowserWebViewDelegate.downloadMessageHandlerName
                )
            webView.removeFromSuperview()
        }
        delegates.removeValue(forKey: accountID)
        appliedProxyFingerprints.removeValue(forKey: accountID)
        terminatedAccountIDs.remove(accountID)
        navigationStates.removeValue(forKey: accountID)
        if accountID == selectedAccountID {
            publishSelectedNavigationState()
        }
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
        if autoApprovePendingRestartID == accountID {
            autoApprovePendingRestartID = nil
        }
        // The pending initial-load task for the removed view
        // aborts on its generation/identity guard; a queued load
        // survives as the resume target for the next creation.
        initialLoadPending.remove(accountID)
        loadGenerations[accountID] = (loadGenerations[accountID] ?? 0) + 1
    }

    /// Full per-account teardown for account deletion: the live
    /// web view plus every resume/recent/terminated/navigation/
    /// load-generation/avatar/identity trace, so a
    /// deleted account leaves nothing behind (and a re-created
    /// account with a recycled UUID inherits no stale gating).
    /// Plain eviction/rebuild must use removeWebView instead:
    /// those keep resume URL, identity gating and blocked reason.
    func forgetAccount(id accountID: UUID) {
        if hiddenMetaReservation?.accountID == accountID {
            cancelHiddenMeta(reason: "account-removed")
        }
        // Bump the migration generation and tombstone BEFORE
        // teardown: an in-flight migration re-checking after
        // its current await now aborts without touching the
        // mapping, deleting stores, or applying pending
        // cookies for the deleted account.
        storeMigrationGenerations[accountID] =
            (storeMigrationGenerations[accountID] ?? 0) + 1
        CookieService.markAccountDeleted(accountID)
        ProxyHealthStore.purge(accountID: accountID)
        lastUsedAt.removeValue(forKey: accountID)
        removeWebView(
            for: accountID, hiddenMetaCancelReason: "account-removed"
        )
        // The migration registration intentionally stays until
        // the task finishes and unregisters itself (token
        // check): dropping it here is what let a rebuild's
        // migration run concurrently with the old one. The
        // account UUID is never reused, so no new task will
        // ever register under it.
        resumeURLs.removeValue(forKey: accountID)
        queuedLoadURLs.removeValue(forKey: accountID)
        latestKnownProxyFingerprints.removeValue(forKey: accountID)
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
        UserDefaults.standard.removeObject(
            forKey: "ml.networkCacheClearedFingerprint.\(accountID.uuidString)"
        )
        // A9: a deleted account leaves no conversation URL.
        LastChatURLStore.clear(accountID: accountID)
        lastSavedChatURLs.removeValue(forKey: accountID)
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
        // A9: page-finish is the other reliable save point
        // (covers loads whose state-change URL was transient).
        saveLastChatURL(webViews[accountID]?.url, accountID: accountID)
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
        // blob:/data: a[download] hook; must be reinstalled here
        // because removeAllUserScripts above wipes it on every
        // theme change. Click-only, no input observers.
        controller.addUserScript(WKUserScript(
            source: InjectedScripts.downloadHookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // Apply the current theme as early as possible on each document.
        controller.addUserScript(WKUserScript(
            source: InjectedScripts.themeScript(dark: themeDark),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        // Blank header-avatar repair; must be reinstalled here
        // because removeAllUserScripts above wipes it on every
        // theme change. Muse-host only, debounced scans, no
        // input observers (see InjectedScripts).
        controller.addUserScript(WKUserScript(
            source: InjectedScripts.headerAvatarRepairScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        // B2 reading-position restore; installed here (not
        // one-off) because removeAllUserScripts above wipes
        // everything on every theme change. Muse-host gated
        // inside the script; per-account localStorage keeps
        // positions isolated by the data store.
        controller.addUserScript(ReadingPosition.userScript())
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

    /// Keyboard show stops the injected auto-approve scanner
    /// (see applyAutoApprove); keyboard hide schedules its
    /// restart through the idle wait instead of re-injecting
    /// the large start script inside the hide animation. A
    /// switch/off/remove in between clears the pending restart,
    /// so nothing restarts for an account no longer desired.
    private var keyboardStopDeferred = false

    private func handleKeyboardVisibilityChange(_ visible: Bool) {
        if visible {
            // Defer the stop-script evaluation past the keyboard
            // animation: it used to run in the willShow turn,
            // competing with the safe-area resize. The scanner's
            // own input pause covers the gap; if the keyboard
            // hides again first, nothing was stopped and no
            // restart is owed.
            if keyboardStopDeferred { return }
            keyboardStopDeferred = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let self else { return }
                self.keyboardStopDeferred = false
                if KeyboardActivityCenter.shared.isVisible {
                    self.applyAutoApprove(keyboardVisible: true)
                }
            }
        } else if autoApprovePendingRestartID != nil {
            scheduleAutoApproveDeferred()
        }
    }

    /// One deferred auto-approve replay at a time: waits for
    /// the keyboard to go idle (30s cap, then re-defers via
    /// applyAutoApprove if it is still up) and re-derives the
    /// desired account, so a switch/off in between wins.
    private func scheduleAutoApproveDeferred() {
        if autoApproveDeferred { return }
        autoApproveDeferred = true
        Task { @MainActor [weak self] in
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 30)
            // K2 stagger: autoApprove restarts last, after the
            // hide animation + grace, cancellable by re-show.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self else { return }
            self.autoApproveDeferred = false
            if KeyboardActivityCenter.shared.isBusyForPageWork {
                self.scheduleAutoApproveDeferred()
                return
            }
            let pending = self.autoApprovePendingRestartID
            self.autoApprovePendingRestartID = nil
            self.applyAutoApprove(restarting: pending)
        }
    }

    /// L1 runs only on the currently selected (foreground)
    /// account. Touches at most two web views: stops the
    /// previously applied account when it is no longer desired,
    /// starts the selected one when newly desired or when its
    /// page just finished (restarting: navigation wiped the
    /// injected script). All other web views are left alone.
    ///
    /// While the keyboard is visible the scanner does not run
    /// at all: an already-injected instance is stopped with
    /// the (small) stop script -- the start script's own
    /// input pause only throttles its interval/mutation scans,
    /// which still competed with typing on iOS 17 -- and a
    /// restart is pending until the keyboard hides. Trade-off
    /// of stopping instead of pausing in-page (which would
    /// need Scripts cooperation): the restart re-injects the
    /// start script, resetting its per-element attempt counts
    /// and menu state, and an approval card that appears while
    /// typing is only tapped after the keyboard goes away.
    /// `keyboardVisible` is the value emitted by
    /// KeyboardActivityCenter's publisher, whose subscribers
    /// run before the stored flag flips; nil reads the flag.
    private func applyAutoApprove(
        restarting restartedID: UUID? = nil,
        keyboardVisible: Bool? = nil
    ) {
        let desiredID = autoApproveLevel >= 1 ? selectedAccountID : nil
        // Stopping is never deferred (turning L1 off / switching
        // away must take effect at once); only STARTING is, below.
        if let appliedID = autoApproveAppliedAccountID, appliedID != desiredID {
            webViews[appliedID]?.evaluateJavaScript(
                InjectedScripts.autoApproveStopScript,
                completionHandler: nil
            )
            autoApproveAppliedAccountID = nil
        }
        guard let desiredID, let webView = webViews[desiredID] else {
            if desiredID == nil {
                autoApproveAppliedAccountID = nil
                autoApprovePendingRestartID = nil
            }
            return
        }
        if keyboardVisible ?? KeyboardActivityCenter.shared.isBusyForPageWork {
            // Stop the running instance now (also covers a
            // page-finish restart landing mid-typing: the stop
            // is a no-op on the fresh document) and remember
            // to restart once the keyboard hides. Evaluating
            // the large start script is deferred, mirroring
            // applyTaskProbe.
            if autoApproveAppliedAccountID == desiredID
                || restartedID == desiredID {
                webView.evaluateJavaScript(
                    InjectedScripts.autoApproveStopScript,
                    completionHandler: nil
                )
                autoApproveAppliedAccountID = nil
            }
            autoApprovePendingRestartID = desiredID
            scheduleAutoApproveDeferred()
            return
        }
        guard autoApproveAppliedAccountID != desiredID
                || restartedID == desiredID
                || autoApprovePendingRestartID == desiredID else {
            return
        }
        autoApprovePendingRestartID = nil
        webView.evaluateJavaScript(
            InjectedScripts.autoApproveStartScript,
            completionHandler: nil
        )
        autoApproveAppliedAccountID = desiredID
    }

    /// Same targeted shape as applyAutoApprove: probe runs on
    /// the selected account only, stopping just the previously
    /// applied account instead of evaluating JS everywhere.
    /// (TaskBoard/workflow snapshot probes start the probe on
    /// their own accounts directly and are unaffected.)
    private func applyTaskProbe(restarting restartedID: UUID? = nil) {
        // K4: no taskBoardEnabled condition on the deferral.
        // With it, toggling the board OFF (or a page finish /
        // account switch) while typing fell through and
        // evaluated the stop script in every live page under
        // the input session; deferring unconditionally lets
        // the wake-up re-derive the then-current enabled state
        // and desired account, so an off-toggle still stops
        // every copy -- just after the keyboard goes idle
        // (30s cap, re-deferred while it stays up) instead of
        // mid-keystroke. The already-running probe wrappers
        // stay in place during that wait; they were running
        // before the toggle either way.
        if KeyboardActivityCenter.shared.isBusyForPageWork {
            if let restartedID { taskProbePendingRestartID = restartedID }
            if taskProbeDeferred { return }
            taskProbeDeferred = true
            Task { @MainActor [weak self] in
                await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 30)
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self else { return }
                self.taskProbeDeferred = false
                if KeyboardActivityCenter.shared.isBusyForPageWork {
                    self.applyTaskProbe(
                        restarting: self.taskProbePendingRestartID
                    )
                    return
                }
                let pending = self.taskProbePendingRestartID
                self.taskProbePendingRestartID = nil
                self.applyTaskProbe(restarting: pending)
            }
            return
        }
        taskProbeDeferred = false
        taskProbePendingRestartID = nil
        let desiredID = taskBoardEnabled ? selectedAccountID : nil
        if !taskBoardEnabled {
            // Board off: recycle the probe everywhere, not just on
            // the selected account. TaskBoard.refresh installs it
            // on non-selected live pages too, and those copies
            // (fetch/EventSource wrappers) otherwise lived on
            // indefinitely after the feature was turned off.
            // At most maxLiveWebViews pages, and only on toggle.
            for webView in webViews.values {
                webView.evaluateJavaScript(
                    InjectedScripts.taskProbeStopScript,
                    completionHandler: nil
                )
            }
            taskProbeAppliedAccountID = nil
            return
        }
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
        guard let webView = webViews[accountID],
              URLPolicy.isMuseHost(webView.url?.host) else {
            return ConversationScan()
        }
        let current = webView.url?.absoluteString
        guard let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.conversationScanScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              webViews[accountID] === webView,
              URLPolicy.isMuseHost(webView.url?.host)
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
            // Never inject text into an external page the user
            // navigated to while this was retrying.
            guard webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return false
            }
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
        // Bound to the exact page the transfer starts on: any
        // navigation (especially to an external site) aborts
        // instead of streaming file chunks into that page.
        func stillBoundPage(_ boundURL: URL?) -> Bool {
            webViews[accountID] === webView
                && URLPolicy.isMuseHost(webView.url?.host)
                && webView.url == boundURL
        }
        for round in 0..<3 {
            if round > 0 {
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
            guard webViews[accountID] === webView,
                  let host = webView.url?.host,
                  URLPolicy.isMuseHost(host) else {
                continue
            }
            let boundURL = webView.url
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
                guard stillBoundPage(boundURL) else {
                    sent = false
                    break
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
                guard stillBoundPage(boundURL) else { break }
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
        if webViews[accountID] === webView,
           URLPolicy.isMuseHost(webView.url?.host) {
            _ = try? await webView.evaluateJavaScript(
                InjectedScripts.feedCleanupScript
            )
        }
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
        /// True only when the page script actually read the
        /// page (`ok: true`, no error marker, well-typed core
        /// fields, still on a Muse host). A failed JS read,
        /// unparseable result or non-Muse page yields an
        /// invalid snapshot whose evidence fields stay at
        /// their empty defaults: composerLength 0 / count 0 /
        /// empty text there mean "could not read", never
        /// "composer cleared / nothing sent / no reply".
        /// Callers must check this before treating any field
        /// as evidence (WorkflowEngine's isUsableSnapshot
        /// heuristic remains as a second guard).
        var isValid: Bool = false
    }

    /// Per-field cap for the two snapshot text fields. The
    /// page script returns up to 80k chars of each; keeping
    /// all of it meant every ~3s workflow poll retained,
    /// compared (baseline / last-text stability) and finally
    /// handed the engine up to 160k chars. 20k per field is
    /// far beyond a normal reply while bounding that cost.
    /// The TAIL is kept: streaming appends at the end, so
    /// change/stability detection and the latest verdict text
    /// survive truncation. Trade-offs: the head of a >20k
    /// reply/code block is lost (a leading PASS/REWORK keyword
    /// or the opening of a >20k JSON block may be cut, making
    /// it unparseable), edits confined to the dropped head
    /// are invisible to the comparison, and a baseline
    /// persisted by an older build (80k prefix) compares
    /// unequal once after upgrade. Note this bounds only the
    /// native side: the script still returns 80k per field
    /// across the JS bridge, and its own cap keeps the head,
    /// so for a >80k message this tail is not the message's
    /// true end -- fixing that needs the script to slice
    /// before returning (Scripts.swift, not changed here).
    private static let workflowSnapshotTextLimit = 20_000

    private static func workflowSnapshotTail(_ text: String) -> String {
        text.count <= workflowSnapshotTextLimit
            ? text
            : String(text.suffix(workflowSnapshotTextLimit))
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
    /// snapshot. Returns nil when the account has no live web view,
    /// and never runs the snapshot script while the keyboard is
    /// up -- on ANY account, selected included: the script scans
    /// message candidates and reads the last assistant node's
    /// innerText (forced layout), and running that on every ~3s
    /// workflow poll stalls the input session, worst of all on
    /// the selected page the user is actually typing in. Nil is
    /// the deferral signal, never an empty page: every caller
    /// already treats nil as "could not read" -- the reply/recovery
    /// polls skip the round and retry on the next one, baseline
    /// capture stops for the user instead of baselining against a
    /// fabricated empty page, send verification keeps polling and
    /// otherwise reports sendNotConfirmed, and a nil baseline in
    /// `workflowSend` only disables count-growth evidence.
    ///
    /// Selected visible page + keyboard up is the one case that
    /// waits instead of returning nil at once (bounded, 30s --
    /// the same keyboard budget as `workflowSend`'s fill/click
    /// and the probe deferrals): `waitForPageReady`'s settle
    /// deadline and the baseline capture that follows it would
    /// otherwise both read nil while the user is mid-message on
    /// the workflow's own page and stop the step as not-ready,
    /// even though the page is live. Waiting here gives those
    /// callers the real snapshot the moment typing ends; if the
    /// keyboard is still up at the cap (or the task is
    /// cancelled, or the page was replaced during the wait) the
    /// result is nil and the callers' existing nil handling
    /// decides. Non-selected / hidden pages return nil
    /// immediately, so a background workflow poll never parks
    /// behind typing on another account. Note the wait does not
    /// extend WorkflowEngine's wall-clock step deadline -- a
    /// reply wait that spends the cap typing still counts that
    /// time; it only stops the heavy read and the false
    /// not-ready stop. A live page that could not be read
    /// (non-Muse host, JS failure marker, unparseable/malformed
    /// result) returns an invalid snapshot (`isValid == false`,
    /// empty evidence fields, URL only) instead of masquerading
    /// as an empty page.
    func workflowSnapshot(accountID: UUID) async -> WorkflowPageSnapshot? {
        guard let webView = webViews[accountID] else { return nil }
        if KeyboardActivityCenter.shared.isVisible {
            guard accountID == selectedAccountID, !webView.isHidden
            else { return nil }
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 30)
            // Still typing at the cap, cancelled, or the page
            // was rebuilt/evicted during the wait: defer (nil),
            // never read the stale page or run under typing.
            guard !KeyboardActivityCenter.shared.isVisible,
                  !Task.isCancelled,
                  webViews[accountID] === webView else {
                return nil
            }
        }
        // An external page's text/status must never be read as
        // a workflow reply; report only its URL so the engine's
        // conversation binding rejects it.
        guard URLPolicy.isMuseHost(webView.url?.host) else {
            return WorkflowPageSnapshot(
                urlString: webView.url?.absoluteString ?? ""
            )
        }
        // Snapshot first; install the task probe only when the
        // page does not have it yet (probeInstalled == false).
        // The old order re-evaluated the full probe start script
        // -- parse included -- on every ~3s workflow poll even
        // though it early-returns when already running.
        func readSnapshot() async -> [String: Any]? {
            guard webViews[accountID] === webView,
                  let raw = try? await webView.evaluateJavaScript(
                      InjectedScripts.workflowSnapshotScript
                  ),
                  let json = raw as? String,
                  let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(
                      with: data
                  ) as? [String: Any]
            else { return nil }
            return object
        }
        var object = await readSnapshot()
        // Keyboard rose during the read: return the snapshot
        // as-is (status may stay unknown without the probe)
        // rather than evaluating the large probe start script
        // under typing; the next poll installs it.
        if let current = object,
           (current["probeInstalled"] as? Bool) != true,
           !KeyboardActivityCenter.shared.isVisible {
            _ = try? await webView.evaluateJavaScript(
                InjectedScripts.taskProbeStartScript
            )
            if let refreshed = await readSnapshot() {
                object = refreshed
            }
        }
        // Validity gate: the script's ok/error marker, the
        // core fields' presence and types, and the page still
        // being this account's live Muse page after the
        // awaits. Anything else is an invalid snapshot with
        // empty evidence fields (URL only, for conversation
        // binding) -- never a fabricated empty page whose
        // composerLength 0 could pass as "send confirmed".
        let hasErrorMarker: Bool = {
            guard let error = object?["error"], !(error is NSNull) else {
                return false
            }
            return (error as? String)?.isEmpty != true
        }()
        guard let object,
              (object["ok"] as? Bool) == true,
              !hasErrorMarker,
              let statusRaw = object["status"] as? String,
              let assistantTextRaw = object["assistantText"] as? String,
              let assistantCountRaw = object["assistantCount"] as? NSNumber,
              let lastCodeTextRaw = object["lastCodeText"] as? String,
              let composerLengthRaw = object["composerLength"] as? NSNumber,
              let urlRaw = object["url"] as? String,
              URLPolicy.isMuseHost(URL(string: urlRaw)?.host),
              webViews[accountID] === webView,
              URLPolicy.isMuseHost(webView.url?.host) else {
            return WorkflowPageSnapshot(
                urlString: String(
                    (webView.url?.absoluteString ?? "").prefix(2_048)
                )
            )
        }
        var snapshot = WorkflowPageSnapshot()
        snapshot.isValid = true
        snapshot.status = AccountTaskStatus(rawValue: statusRaw)
            ?? .unknown
        snapshot.assistantText = Self.workflowSnapshotTail(assistantTextRaw)
        snapshot.assistantCount = max(0, assistantCountRaw.intValue)
        snapshot.lastCodeText = Self.workflowSnapshotTail(lastCodeTextRaw)
        snapshot.composerLength = max(0, composerLengthRaw.intValue)
        snapshot.urlString = String(urlRaw.prefix(2_048))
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
    /// passes, for callers with no run to cancel. Fill and click
    /// attempts additionally wait for the keyboard to go down
    /// under one shared 30s budget; on timeout they fail as
    /// `.composerNotFound` (fill phase, nothing clicked yet) or
    /// `.sendNotConfirmed` (click phase) instead of running JS
    /// under typing or waiting indefinitely.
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
        // The whole fill->click sequence is bound to this page;
        // a navigation mid-send aborts instead of filling or
        // submitting whatever composer replaced it.
        let boundURL = webView.url
        func stillBoundPage() -> Bool {
            webViews[accountID] === webView
                && URLPolicy.isMuseHost(webView.url?.host)
                && webView.url == boundURL
        }
        let baseline = await workflowSnapshot(accountID: accountID)
        // Count-growth evidence needs a real baseline: an
        // invalid baseline's count 0 would let any pre-existing
        // message pass as proof this send landed.
        let baselineCount = baseline.flatMap {
            $0.isValid ? $0.assistantCount : nil
        }
        // Fill/click JS must not run under an active input
        // session (same rule as fillComposer and the verify loop
        // below), but the wait is bounded by one budget shared
        // across both loops: a keyboard that stays up -- user
        // composing a draft, or a stale-visible state the
        // centre's self-heal somehow misses -- must fail this
        // send for retry instead of parking it forever. On
        // timeout the caller reports the phase's failure outcome
        // without running the fill/click script under typing.
        let keyboardWaitDeadline = Date().addingTimeInterval(30)
        func waitForKeyboard() async -> Bool {
            while KeyboardActivityCenter.shared.isVisible,
                  !Task.isCancelled {
                let remaining = keyboardWaitDeadline
                    .timeIntervalSinceNow
                guard remaining > 0 else { return false }
                await KeyboardActivityCenter.shared.waitUntilIdle(
                    timeout: min(5, remaining)
                )
            }
            return !KeyboardActivityCenter.shared.isVisible
        }
        var filled = false
        for attempt in 0..<14 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            // Gate after the baseline/sleep await, immediately
            // before this fill attempt touches the composer.
            guard await sendGate() else { return .cancelled }
            // No click has happened yet in this phase, so a
            // keyboard timeout is definitively not-sent:
            // composerNotFound makes the engine clear the
            // attempt and stop for retry, like a composer that
            // never became fillable.
            guard await waitForKeyboard() else {
                return .composerNotFound
            }
            // Gate again after the keyboard wait: a cancel/pause
            // landing during it must still win over the fill.
            guard await sendGate() else { return .cancelled }
            guard stillBoundPage() else { return .notMusePage }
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
            // Unlike the fill phase, an earlier click attempt may
            // already have landed without reporting "clicked", so
            // a keyboard timeout here is sendNotConfirmed: the
            // engine keeps the attempt marker and evidence-checks
            // the page before any re-send.
            guard await waitForKeyboard() else {
                return .sendNotConfirmed
            }
            guard await sendGate() else { return .cancelled }
            guard stillBoundPage() else { return .notMusePage }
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
            let snapshot = await workflowSnapshot(accountID: accountID)
            // Gate after the snapshot await before reporting
            // `.sent`. A pause waited out here cannot unsend a
            // click the snapshot already confirmed.
            guard await sendGate() else { return .cancelled }
            // Only a valid snapshot is evidence: an invalid
            // one's composerLength is always 0, which used to
            // confirm sends that never landed. Keep polling;
            // exhausting the loop reports sendNotConfirmed.
            guard let snapshot, snapshot.isValid else { continue }
            if snapshot.composerLength == 0
                || snapshot.status == .running
                || snapshot.status == .waitingApproval
                || (baselineCount.map {
                    snapshot.assistantCount > $0
                } ?? false) {
                return .sent
            }
        }
        return .sendNotConfirmed
    }

    /// Only http(s) URLs with a real host may be loaded through
    /// the store (http is upgraded, matching the navigation
    /// delegate). javascript:/data:/file:/blob: and credentialed
    /// URLs from bookmarks, threads or queued requests are
    /// refused instead of reaching webView.load.
    static func validatedLoadURL(_ url: URL) -> URL? {
        let candidate = URLPolicy.upgradedHTTPSURL(url) ?? url
        guard candidate.scheme?.lowercased() == "https",
              let host = candidate.host, !host.isEmpty,
              candidate.user == nil, candidate.password == nil,
              candidate.absoluteString.count <= 8192 else {
            return nil
        }
        return candidate
    }

    func load(accountID: UUID, url: URL) {
        guard let url = Self.validatedLoadURL(url) else { return }
        // Cannot navigate yet — fail-closed block (cookie
        // cleanup), pending-cookie cleanup still in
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
            // 20s of page loads/scans): never start it under the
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
                    scheduleIdentityRetry(accountID: accountID, delay: 25)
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
    /// `proxyFingerprint` is the configuration the probe
    /// started under; any later mismatch (applied or latest
    /// known) aborts it, because the hidden page shares the
    /// source account's data store and its proxy settings.
    private var hiddenMetaReservation: (
        accountID: UUID, generation: Int, webView: WKWebView,
        proxyFingerprint: String
    )?
    private var hiddenMetaNextGeneration = 0
    private var hiddenMetaCancelReasons: [Int: String] = [:]

    /// Abandons the running hidden probe: stops its load now;
    /// its poll loops observe the cancellation and tear down
    /// (the reservation clears when the probe function exits).
    /// The first reason wins, so an early cancellation is not
    /// overwritten by the source teardown that follows.
    private func cancelHiddenMeta(reason: String) {
        guard let reservation = hiddenMetaReservation else { return }
        if hiddenMetaCancelReasons[reservation.generation] == nil {
            hiddenMetaCancelReasons[reservation.generation] = reason
        }
        reservation.webView.stopLoading()
    }

    /// Cancels the running hidden probe only if it belongs to
    /// this account (rebuild / block / removal paths).
    private func cancelHiddenMeta(accountID: UUID, reason: String) {
        guard hiddenMetaReservation?.accountID == accountID else {
            return
        }
        cancelHiddenMeta(reason: reason)
    }

    /// Why the running hidden probe must abort, or nil while
    /// it may continue. Re-checked at every candidate, load
    /// wait, poll, scan adoption and entry click, and by the
    /// navigation delegate before any (redirect/click)
    /// navigation is allowed: proactive cancellation is the
    /// fast path, this is the backstop for a change that
    /// landed during an await. Fail-closed on every axis: a
    /// set cancel reason, a load block, the pending-cookie
    /// gate, or a replaced/removed source page.
    private func hiddenMetaAbortReason(
        accountID: UUID, sourceWebView: WKWebView,
        generation: Int, proxyFingerprint: String
    ) -> String? {
        if let reason = hiddenMetaCancelReason(generation: generation) {
            return reason
        }
        guard hiddenMetaReservation?.generation == generation,
              hiddenMetaReservation?.accountID == accountID else {
            return "source-removed"
        }
        if loadBlockedReasons[accountID] != nil
            || initialLoadPending.contains(accountID) {
            return "load-blocked"
        }
        if webViews[accountID] !== sourceWebView {
            return "source-removed"
        }
        if appliedProxyFingerprints[accountID] != proxyFingerprint
            || (latestKnownProxyFingerprints[accountID]
                .map { $0 != proxyFingerprint } ?? false) {
            return "proxy-changed"
        }
        return nil
    }

    private func hiddenMetaCancelReason(generation: Int) -> String? {
        hiddenMetaCancelReasons[generation]
    }

    /// Loads Meta Accounts Center candidates in a hidden web view
    /// sharing the account's exact data store (so it carries the
    /// same sign-in state) and deep-scans
    /// each for the account email/phone: visible DOM plus script
    /// text and whole HTML, polled every 1.5s for up to 5s per
    /// candidate because hydration can lag the load event well
    /// past a brief rescan (verified on device: the plain DOM
    /// scan missed on the locale-redirected accounts-center page
    /// where the email is displayed). If a landing page shows
    /// only entry cards, one cautious account-entry click is
    /// attempted mid-poll. MainActor throughout, overall
    /// time-boxed to 20s, silent on failure; the hidden web view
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
        // Fail closed exactly like the visible page: while the
        // account's load is blocked (cookie cleanup), while the
        // first navigation is still behind the pending-cookie
        // gate, and if the source page was already replaced, a
        // hidden load must not run around the gate.
        guard loadBlockedReasons[accountID] == nil,
              !initialLoadPending.contains(accountID),
              webViews[accountID] === sourceWebView else {
            identityMetaFallbackResults[accountID] =
                "skipped:load-blocked"
            return .skipped("load-blocked")
        }
        // Bind the probe to the proxy fingerprint the source
        // page was built with. Unknown fingerprint, or a newer
        // configuration already known to this store that the
        // source page has not been rebuilt with yet, means the
        // hidden page would load under a stale configuration:
        // skip (not a failure) and let the rebuild's probe run.
        guard let startProxyFingerprint =
                appliedProxyFingerprints[accountID],
              latestKnownProxyFingerprints[accountID]
                .map({ $0 == startProxyFingerprint }) ?? true else {
            identityMetaFallbackResults[accountID] =
                "skipped:proxy-changed"
            return .skipped("proxy-changed")
        }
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
        configuration.allowsInlineMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // Phone width (responsive layout / entry cards match the
        // visible page) but a shorter viewport: less layout and
        // paint for a page nobody sees. The deep scan reads DOM/
        // HTML, not pixels, so height does not affect detection.
        let hidden = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            configuration: configuration
        )
        hidden.customUserAgent = DesktopUserAgent.userAgent(
            enabled: DesktopUserAgent.isEnabled
        )
        hidden.isHidden = true
        // Restrict every navigation (redirects, window.open,
        // entry clicks) to Meta identity hosts over https;
        // without a delegate an off-host redirect would load
        // unchecked in this hidden page. The gate additionally
        // re-checks load-blocked / source identity at
        // navigation-decision time, so a redirect or entry
        // click landing after a teardown is refused even if it
        // was triggered before it.
        hiddenMetaNextGeneration += 1
        let generation = hiddenMetaNextGeneration
        let hiddenDelegate = HiddenMetaNavigationDelegate()
        hiddenDelegate.navigationGate = { [weak self, weak sourceWebView] in
            guard let self, let sourceWebView else { return false }
            return self.hiddenMetaAbortReason(
                accountID: accountID, sourceWebView: sourceWebView,
                generation: generation,
                proxyFingerprint: startProxyFingerprint
            ) == nil
        }
        hidden.navigationDelegate = hiddenDelegate
        hidden.uiDelegate = hiddenDelegate
        // Register before the first await: from here until the
        // defer runs, account switches count this process
        // against the cap and evict/cancel instead of exceeding
        // it. No await between the single-flight guard above and
        // this registration, so it cannot race another probe.
        hiddenMetaReservation = (
            accountID: accountID, generation: generation,
            webView: hidden, proxyFingerprint: startProxyFingerprint
        )
        defer {
            hidden.stopLoading()
            hidden.navigationDelegate = nil
            hidden.uiDelegate = nil
            _ = hiddenDelegate
            hidden.removeFromSuperview()
            if hiddenMetaReservation?.generation == generation {
                hiddenMetaReservation = nil
            }
            hiddenMetaCancelReasons[generation] = nil
        }

        let deadline = Date().addingTimeInterval(20)
        var attempts: [String] = []
        // Single abort path for every re-check below: records
        // the reason (stopping the hidden load) and returns
        // the cancelled outcome to propagate, or nil to go on.
        func abortIfNeeded() -> HiddenMetaOutcome? {
            guard let reason = hiddenMetaAbortReason(
                accountID: accountID, sourceWebView: sourceWebView,
                generation: generation,
                proxyFingerprint: startProxyFingerprint
            ) else { return nil }
            cancelHiddenMeta(reason: reason)
            attempts.append("cancelled:\(reason)")
            identityMetaFallbackResults[accountID] =
                attempts.joined(separator: "; ")
            return .cancelled(reason)
        }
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
            // Per-candidate load-blocked / source re-check,
            // immediately before this candidate loads.
            if let outcome = abortIfNeeded() { return outcome }
            if Date() > deadline {
                attempts.append("\(label):timeout")
                break
            }
            hidden.load(URLRequest(url: candidate))
            // Wait for the load (and any redirect chain) to settle,
            // then poll anyway: a still-loading page may already
            // hold the email in source, and polling covers the rest.
            let loadDeadline = min(
                Date().addingTimeInterval(4), deadline
            )
            while Date() < loadDeadline {
                if let outcome = abortIfNeeded() { return outcome }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if let outcome = abortIfNeeded() { return outcome }
                if !hidden.isLoading, hidden.url != nil {
                    break
                }
            }
            if let outcome = abortIfNeeded() { return outcome }
            guard URLPolicy.isMetaIdentityHost(hidden.url?.host) else {
                let finalHost = hidden.url?.host ?? "?"
                let finalPath = hidden.url?.path ?? ""
                attempts.append(
                    "\(label):miss polls=0 html=0B emailHits=0 "
                        + "clicked=no final=\(finalHost)\(finalPath)"
                )
                continue
            }
            // Poll the deep scan every 1.5s for up to 5s. A miss
            // is not fatal: the source gate backs off and a later
            // probe retries, so the hidden page should not burn
            // a full 20s of WebContent CPU per round.
            let pollDeadline = min(
                Date().addingTimeInterval(5), deadline
            )
            var polls = 0
            var htmlSize = 0
            var emailHits = 0
            var clicked = false
            var identity: String?
            while true {
                // Per-poll load-blocked / source re-check
                // before each deep scan.
                if let outcome = abortIfNeeded() { return outcome }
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
                // The scan awaited: a teardown / load block
                // landing during it discards the result instead
                // of adopting an identity read from a page that
                // is being replaced.
                if let outcome = abortIfNeeded() { return outcome }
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
                    // Re-check immediately before the click: it
                    // can navigate the hidden page, so it must
                    // not fire after a teardown / load block.
                    // (The navigation delegate re-checks again
                    // when that navigation is decided.)
                    if let outcome = abortIfNeeded() { return outcome }
                    clicked = await runMetaEntryClick(webView: hidden)
                    if let outcome = abortIfNeeded() { return outcome }
                    if clicked {
                        let settleDeadline = min(
                            Date().addingTimeInterval(2), pollDeadline
                        )
                        while Date() < settleDeadline, hidden.isLoading {
                            if let outcome = abortIfNeeded() {
                                return outcome
                            }
                            try? await Task.sleep(
                                nanoseconds: 300_000_000
                            )
                            if let outcome = abortIfNeeded() {
                                return outcome
                            }
                        }
                        if Date() >= pollDeadline { break }
                        continue
                    }
                }
                let remaining = pollDeadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                try? await Task.sleep(
                    nanoseconds: UInt64(min(1.5, remaining) * 1_000_000_000)
                )
            }
            // Final re-check before adopting a hit or recording
            // a miss: a change landing during the last poll /
            // click settle cancels instead of either.
            if let outcome = abortIfNeeded() { return outcome }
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
        guard URLPolicy.isMetaIdentityHost(webView.url?.host) else {
            return (nil, 0, 0, [])
        }
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.identityMetaAccountDeepProbeScript
        )
        guard URLPolicy.isMetaIdentityHost(webView.url?.host),
              let json = raw as? String,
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
        guard URLPolicy.isMetaIdentityHost(webView.url?.host) else {
            return false
        }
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
        // Host re-check before and after: identity scripts must
        // only run on muse.ai / Meta identity pages, never on
        // wherever the page navigated while queued.
        func hostOK() -> Bool {
            URLPolicy.isMuseHost(webView.url?.host)
                || URLPolicy.isMetaIdentityHost(webView.url?.host)
        }
        guard hostOK() else { return nil }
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
        guard hostOK(),
              !requireLiveWebView || webViews[accountID] === webView,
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

    private struct AssistantAvatarCandidate: Sendable {
        var src: String
        var score: Int
        var reasons: String
    }

    /// Output of the off-main avatar normalisation (see
    /// normalizedAvatarImage): encoded bytes plus their
    /// SHA-256, computed in the same detached task so the
    /// MainActor never hashes image data either.
    private struct NormalizedAvatarImage: Sendable {
        var data: Data
        var fileExtension: String
        var sha256Hex: String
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
    /// hydrate after navigation finishes. For an https source a
    /// native download is tried first (never carrying cookies,
    /// so session cookies never leave through it); blob:/data:
    /// sources and native failures fall back to the page-context
    /// fetch. Returns nil when nothing trustworthy was found or
    /// the source is unchanged; the caller applies the result
    /// through AccountStore, which re-checks custom priority.
    /// Re-validates an in-flight probe against the account's
    /// *latest* record, not the snapshot it started with: the
    /// live web view must still be the same instance on a Muse
    /// host. Any teardown during the probe's awaits therefore
    /// aborts the round instead of adopting a result read from
    /// a replaced page. Returns the latest account.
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
        // The keyboard wait is an await: a teardown in between
        // invalidates the entry checks above.
        guard avatarProbeCurrentAccount(
            accountID: accountID, webView: webView,
            currentAccount: currentAccount
        ) != nil else {
            return nil
        }
        assistantAvatarLastProbeAt[accountID] = Date()
        assistantAvatarInFlight.insert(accountID)
        defer { assistantAvatarInFlight.remove(accountID) }

        // First round deferred (non-force): page finish /
        // account switch / foreground are exactly when the
        // page is hydrating and the user may start typing, so
        // the first DOM scan waits 1.5s instead of competing
        // with that. In-flight is already claimed above, so
        // duplicate triggers cannot stack behind the delay.
        // Manual re-detect (force) scans at once -- the user
        // is watching for the result. An abort here clears
        // the rate-limit stamp: no scan ran, so the next
        // trigger must not wait out the 20s/30min interval.
        if !force {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled,
                  !KeyboardActivityCenter.shared.isVisible,
                  avatarProbeCurrentAccount(
                      accountID: accountID, webView: webView,
                      currentAccount: currentAccount
                  ) != nil else {
                assistantAvatarLastProbeAt.removeValue(forKey: accountID)
                return nil
            }
        }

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
        // account/page state before adopting anything from the
        // page or starting any download route below.
        guard avatarProbeCurrentAccount(
            accountID: accountID, webView: webView,
            currentAccount: currentAccount
        ) != nil else {
            return nil
        }
        let label = Self.avatarSourceLabel(candidate.src)

        // data: source: decode in place (size-capped by the script
        // and re-checked in the detached task). Base64 decoding
        // of a multi-MB string plus image decode/redraw/encode
        // all run off the MainActor (normalizedAvatarImage).
        if candidate.src.hasPrefix("data:image/") {
            guard let normalized = await Self.normalizedAvatarImage(
                      dataURLString: candidate.src
                  ) else {
                assistantAvatarSummaries[accountID] =
                    "miss data-decode score=\(candidate.score)"
                return nil
            }
            // Background decode awaited: re-validate latest
            // account/page state before adopting, as below.
            guard avatarProbeCurrentAccount(
                accountID: accountID, webView: webView,
                currentAccount: currentAccount
            ) != nil else {
                return nil
            }
            assistantAvatarSummaries[accountID] =
                "hit data score=\(candidate.score) reasons=\(candidate.reasons)"
            return AssistantAvatarFetch(
                imageData: normalized.data,
                imageExtension: normalized.fileExtension,
                sourceURLHash: normalized.sha256Hex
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
        // Native download is a direct connection: forbidden
        // when the account has a proxy (it would bypass it and
        // expose the real IP), and it never carries cookies
        // either way. The decision uses the latest account
        // record re-checked immediately before the download,
        // never the snapshot from probe entry: a proxy/
        // forceProxy edit during the probe awaits must not let
        // this go direct. Proxied accounts fall through to the
        // page fetch below, which rides the account's proxy.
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
        // live one.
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
        // A teardown during the download itself cannot be
        // undone, but its result is discarded rather than
        // applied to a replaced page.
        if downloaded != nil,
           avatarProbeCurrentAccount(
               accountID: accountID, webView: webView,
               currentAccount: currentAccount
           ) == nil {
            return nil
        }
        guard let downloaded else {
            // Keyboard skipped the page fetch: not a download
            // failure — clear the stamp so a later trigger retries.
            if KeyboardActivityCenter.shared.isVisible {
                assistantAvatarLastProbeAt.removeValue(forKey: accountID)
                return nil
            }
            assistantAvatarSummaries[accountID] =
                "miss download-failed \(label) score=\(candidate.score)"
                    + " reasons=\(candidate.reasons)"
            return nil
        }
        // Decode/redraw/encode off the MainActor; that await
        // is a new suspension point, so re-validate the
        // latest account/page state before adopting the
        // result, exactly like after the download itself.
        guard let normalized = await Self.normalizedAvatarImage(downloaded)
        else {
            assistantAvatarSummaries[accountID] =
                "miss download-failed \(label) score=\(candidate.score)"
                    + " reasons=\(candidate.reasons)"
            return nil
        }
        guard avatarProbeCurrentAccount(
            accountID: accountID, webView: webView,
            currentAccount: currentAccount
        ) != nil else {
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
                ? urlHash : normalized.sha256Hex
        )
    }

    private func runAssistantAvatarProbe(
        webView: WKWebView
    ) async -> [AssistantAvatarCandidate] {
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.assistantAvatarProbeScript
        )
        guard let json = raw as? String else { return [] }
        // Parse off the MainActor: a data: candidate makes
        // this JSON multi-MB, and parsing/copying it on the
        // main thread was a typing-visible stall.
        return await Task.detached(priority: .utility) {
            Self.parseAssistantAvatarCandidates(json)
        }.value
    }

    nonisolated private static func parseAssistantAvatarCandidates(
        _ json: String
    ) -> [AssistantAvatarCandidate] {
        guard let data = json.data(using: .utf8),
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

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Native download is only for public https image URLs:
    /// no credentials, no non-standard port, no localhost /
    /// private-IP literal hosts (the source string comes from
    /// page DOM and must not become a LAN probe).
    nonisolated static func isDownloadableAvatarURL(_ url: URL) -> Bool {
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

    /// Direct native download; never sends cookies. Streamed
    /// with a hard 5MB cap (declared length checked first, then
    /// byte-by-byte accumulation aborts past the cap) so a huge
    /// or lying response is never materialised whole. Redirects
    /// are re-validated against the same URL policy.
    private func downloadAvatar(url: URL) async -> Data? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let redirectGuard = AvatarRedirectGuard()
        let session = URLSession(
            configuration: configuration,
            delegate: redirectGuard, delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 10
        )
        // No User-Agent header: URLSession's default is honest
        // for this OS version; a pinned Safari UA goes stale.
        request.setValue(
            "image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        let maxBytes = 5 * 1024 * 1024
        let governed: (Data, URLResponse)? = try? await
            RequestGovernor.sharedAvatarFetch.runWithRetry(
                key: "avatar:\(url.host?.lowercased() ?? "unknown")",
                maxAttempts: 3, baseDelay: 0.5, maxDelay: 8,
                retryAfter: { error in
                    (error as? GovernedHTTPError)?.retryAfterSeconds
                }
            ) {
                let (bytes, response) = try await session.bytes(
                    for: request
                )
                if let http = response as? HTTPURLResponse,
                   http.statusCode != 200 {
                    throw GovernedHTTPError(
                        statusCode: http.statusCode,
                        retryAfterSeconds: RequestGovernor
                            .retryAfterSeconds(
                                headerValue: http.value(
                                    forHTTPHeaderField: "Retry-After"
                                )
                            )
                    )
                }
                if response.expectedContentLength > Int64(maxBytes) {
                    throw GovernedHTTPError(
                        statusCode: 413, retryAfterSeconds: nil
                    )
                }
                var data = Data()
                data.reserveCapacity(
                    min(maxBytes, max(0, Int(
                        response.expectedContentLength
                    )))
                )
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > maxBytes {
                        throw GovernedHTTPError(
                            statusCode: 413, retryAfterSeconds: nil
                        )
                    }
                }
                return (data, response)
            }
        guard let (data, response) = governed,
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count >= 100, data.count <= maxBytes else {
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
        guard let json = raw as? String else { return nil }
        // JSON parse + base64 decode off the MainActor: the
        // payload is up to ~7M characters.
        return await Task.detached(priority: .utility) {
            Self.decodeAvatarFetchJSON(json)
        }.value
    }

    nonisolated private static func decodeAvatarFetchJSON(
        _ json: String
    ) -> Data? {
        guard let data = json.data(using: .utf8),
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
    /// PNG (JPEG when PNG would be oversized). NONISOLATED and
    /// detached: decode + redraw + encode of a multi-MB image
    /// on the MainActor was a typing-visible stall (P1-6), so
    /// the whole pipeline -- including the result hash --
    /// runs at utility priority off-main and only the small
    /// encoded bytes come back. Callers must re-validate
    /// account/page state after the await, like after any
    /// other suspension in the probe. The PNG cap is 512KB
    /// (was 2MB): the caller (AccountStore.applyAutoAvatar,
    /// MainActor) still re-validates, hashes and atomically
    /// writes these bytes on the main thread, so handing it
    /// a multi-MB PNG just moved the stall there; a 512px
    /// avatar that PNGs larger than that JPEGs at 0.88 with
    /// no visible tile difference.
    nonisolated private static func normalizedAvatarImage(
        _ data: Data
    ) async -> NormalizedAvatarImage? {
        await Task.detached(priority: .utility) {
            Self.normalizedAvatarImageSync(data)
        }.value
    }

    /// data:-URL variant: base64 decode joins the same
    /// detached task instead of running on the MainActor.
    nonisolated private static func normalizedAvatarImage(
        dataURLString: String
    ) async -> NormalizedAvatarImage? {
        await Task.detached(priority: .utility) {
            guard let comma = dataURLString.firstIndex(of: ","),
                  dataURLString[..<comma].contains(";base64"),
                  let data = Data(base64Encoded: String(
                      dataURLString[dataURLString.index(after: comma)...]
                  )) else {
                return nil
            }
            return Self.normalizedAvatarImageSync(data)
        }.value
    }

    nonisolated private static func normalizedAvatarImageSync(
        _ data: Data
    ) -> NormalizedAvatarImage? {
        autoreleasepool {
            // ImageIO header check BEFORE any bitmap decode: a
            // small file can declare enormous dimensions (decode
            // bomb), and UIImage(data:) would allocate for them
            // before the size guard below ever ran.
            guard data.count <= 5 * 1024 * 1024,
                  let source = CGImageSourceCreateWithData(
                      data as CFData, nil
                  ),
                  CGImageSourceGetCount(source) >= 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(
                      source, 0, nil
                  ) as? [String: Any],
                  let pixelWidth = (properties[
                      kCGImagePropertyPixelWidth as String
                  ] as? NSNumber)?.intValue,
                  let pixelHeight = (properties[
                      kCGImagePropertyPixelHeight as String
                  ] as? NSNumber)?.intValue,
                  pixelWidth >= 16, pixelHeight >= 16,
                  pixelWidth <= 4096, pixelHeight <= 4096,
                  pixelWidth * pixelHeight <= 16_777_216,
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
            if let png = square.pngData(), png.count <= 512 * 1024 {
                return NormalizedAvatarImage(
                    data: png, fileExtension: "png",
                    sha256Hex: Self.sha256Hex(png)
                )
            }
            guard let jpeg = square.jpegData(compressionQuality: 0.88)
            else {
                return nil
            }
            return NormalizedAvatarImage(
                data: jpeg, fileExtension: "jpg",
                sha256Hex: Self.sha256Hex(jpeg)
            )
        }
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
        // Whole-report masking: identities, candidates, storage
        // keys and paths may embed email/phone/long ids anywhere.
        return Self.maskDiagnosticText(
            lines.joined(separator: "\n")
        )
    }

    /// Masks emails (first char + domain), phone-like digit
    /// runs (last 2 digits), and long id path segments.
    nonisolated static func maskDiagnosticText(
        _ text: String
    ) -> String {
        var result = text
        let patterns: [(String, (String) -> String)] = [
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
             { match in
                 guard let at = match.firstIndex(of: "@") else {
                     return "***"
                 }
                 let first = match.first.map(String.init) ?? "*"
                 return "\(first)***\(match[at...])"
             }),
            (#"\+?\d[\d \-]{6,}\d"#,
             { match in
                 let digits = match.filter(\.isNumber)
                 return "***\(digits.suffix(2))"
             }),
            ("/[A-Za-z0-9_-]{16,}",
             { _ in "/***" }),
        ]
        for (pattern, mask) in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: pattern
            ) else { continue }
            var output = ""
            var lastEnd = result.startIndex
            for match in regex.matches(
                in: result,
                range: NSRange(result.startIndex..., in: result)
            ) {
                guard let range = Range(match.range, in: result)
                else { continue }
                output += result[lastEnd..<range.lowerBound]
                output += mask(String(result[range]))
                lastEnd = range.upperBound
            }
            output += result[lastEnd...]
            result = output
        }
        return result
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


/// Navigation policy for the hidden Meta identity probe: https
/// Meta identity hosts only, no downloads, no external-app
/// schemes, no popups loading elsewhere. `navigationGate`
/// additionally refuses every navigation once the probe must
/// abort (load blocked / source removed), so a redirect or
/// entry click triggered before the change cannot load after
/// it. Delegate callbacks arrive
/// on the main thread, hence the assumeIsolated gate call.
private final class HiddenMetaNavigationDelegate: NSObject,
    WKNavigationDelegate, WKUIDelegate {
    var navigationGate: (@MainActor () -> Bool)?

    private var gateAllowsNavigation: Bool {
        MainActor.assumeIsolated { navigationGate?() ?? false }
    }
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard gateAllowsNavigation,
              let url = navigationAction.request.url,
              url.scheme?.lowercased() == "https",
              URLPolicy.isMetaIdentityHost(url.host),
              !navigationAction.shouldPerformDownload else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard gateAllowsNavigation,
              let url = navigationResponse.response.url,
              url.scheme?.lowercased() == "https",
              URLPolicy.isMetaIdentityHost(url.host),
              navigationResponse.canShowMIMEType else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if gateAllowsNavigation,
           let url = navigationAction.request.url,
           url.scheme?.lowercased() == "https",
           URLPolicy.isMetaIdentityHost(url.host),
           !navigationAction.shouldPerformDownload {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

/// Redirect policy for native avatar downloads: every redirect
/// target must pass the same downloadable-URL policy as the
/// original (https, public host name, no credentials/port), so
/// a public URL cannot bounce the fetcher onto a LAN address.
private final class AvatarRedirectGuard: NSObject,
    URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              WebViewStore.isDownloadableAvatarURL(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
