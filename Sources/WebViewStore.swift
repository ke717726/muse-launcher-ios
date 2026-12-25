import Combine
import CryptoKit
import Foundation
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

    var isExternalPage: Bool {
        URLPolicy.isExternalPage(currentURL)
    }
}

/// An ordinary (non-load-blocked, non-recovery) main-frame
/// navigation failure, surfaced as a dismissible banner with a
/// retry instead of a silent blank page. `message` is the
/// system error description (never the failing URL, which may
/// carry auth tokens in its query); `retryURL` is the https
/// target retry reloads, nil when the failed navigation has
/// no replayable https target (blob:/data:/about:) and retry
/// falls back to the account's resume/home URL.
struct PageLoadFailure: Equatable {
    var message: String
    var retryURL: URL?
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
    /// Accounts whose page is reloading after a WebContent
    /// termination (or manual recovery) and has not finished
    /// or failed yet. Drives the recovering indicator; the
    /// delegate's watchdog adds the account to
    /// terminatedAccountIDs as well if the reload hangs, so
    /// the manual entry appears next to the indicator.
    @Published private(set) var recoveringAccountIDs: Set<UUID> = []
    /// Why an account's first load was withheld (fail-closed proxy
    /// / pending-cookie cleanup failure). Set in makeWebView,
    /// cleared once a load is actually issued; the UI overlays
    /// the reason with retry / edit-proxy actions instead of
    /// leaving a silent blank page.
    @Published private(set) var loadBlockedReasons: [UUID: LoadBlockedReason] = [:]
    /// Bumped on every web-view creation/removal so SwiftUI
    /// remounts slots even when navigation state dedupes to
    /// its default (fixed8: late-created page never mounted).
    @Published private(set) var webViewRevision = 0
    /// Accounts whose stuck pending-cookie record the user
    /// explicitly chose to ignore this launch (fixed9 escape
    /// hatch); makeWebView skips the replay gate for them.
    private var pendingCookieBypassedAccountIDs: Set<UUID> = []
    /// Ordinary navigation failures per account (offline, DNS,
    /// TLS, timeout, ...). The UI shows the selected account's
    /// as a bottom banner with retry/dismiss; cleared when a
    /// new navigation starts or finishes, on retry/dismiss, and
    /// whenever the load-blocked or terminated overlay takes
    /// over, so banners never stack over those states.
    @Published private(set) var pageLoadFailures: [UUID: PageLoadFailure] = [:]
    /// Accounts whose WebContent terminated while inactive or
    /// backgrounded; the reload is deferred (not started in
    /// the background) and resumed on selection/foreground.
    private var deferredTerminatedAccountIDs: Set<UUID> = []
    /// Authoritative account list as last reconciled from the
    /// UI layer. Pages/state for IDs outside it are orphans
    /// (add/import rolled back, account deleted) and are
    /// forgotten, never left loading under a configuration
    /// whose password may already have been cleared.
    private var knownAccountIDs: Set<UUID> = []
    private var hasKnownAccountList = false
    /// A sheet/alert covers the page: injected scanners
    /// (auto-approve menu window, task probe) pause instead
    /// of tapping/reading behind the modal. Two sources feed
    /// it: SwiftUI modals (setPageInteractionSuspended) and
    /// native WKWebView context menus (counted, since a menu
    /// on one page must not be cancelled by another ending).
    private var modalInteractionSuspended = false
    private var contextMenuPresentationCount = 0
    private var pageInteractionSuspended: Bool {
        modalInteractionSuspended
            || contextMenuPresentationCount > 0
    }

    /// Read-only view of the suspension for poll owners
    /// outside this store (ContentView's task-board poll):
    /// native modals the delegate presents itself (JS
    /// panels, download notices, certificate prompt,
    /// picker/preview) and native context menus suspend
    /// through this counted path without ever flipping
    /// SwiftUI modal state, so a poll gated only on SwiftUI
    /// state re-installed the task probe behind them.
    var isPageInteractionSuspended: Bool {
        pageInteractionSuspended
    }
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
    /// Latest proxy fingerprint this store has been told about
    /// per account (via invalidateStaleProxyWebViews / webView /
    /// makeWebView), as opposed to the fingerprint a live page
    /// was built with above. The hidden Meta probe re-checks
    /// both against the fingerprint it started under, so a
    /// configuration change that has not rebuilt the source page
    /// yet still aborts the probe instead of letting it keep
    /// loading under the old configuration.
    private var latestKnownProxyFingerprints: [UUID: String] = [:]
    /// Incremented by explicit loads so a pending initial navigation
    /// cannot overwrite a conversation the user just opened.
    private var loadGenerations: [UUID: Int] = [:]
    /// One shared-space feed at a time, across all accounts:
    /// concurrent feeds fought over selection, the keyboard
    /// budget and (before transaction IDs) the page chunk
    /// state. feedFile queues on this slot, bounded.
    private var feedInFlight = false
    private var taskProbeDeferred = false
    private var autoApproveDeferred = false
    /// Total 30s wall-clock deadlines for the current
    /// keyboard deferral of each scanner. Set on the first
    /// deferral, never extended by re-applies: the old
    /// shape re-waited a fresh 30s after every timeout, so
    /// a keyboard left up parked the restart forever in
    /// 30s hops. On expiry the pending restart is kept but
    /// no new wait is armed; keyboard-hide / foreground /
    /// modal-dismissal re-apply with a fresh deadline.
    private var autoApproveWaitDeadline: Date?
    private var taskProbeWaitDeadline: Date?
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
                // A hidden page must not keep playing media (the
                // second live web view otherwise decodes audio/
                // video invisibly). JS is deliberately NOT paused:
                // task-board/workflow probes run on the background
                // account by design.
                previous.pauseAllMediaPlayback(completionHandler: nil)
            }
            publishSelectedNavigationState()
            applyAutoApprove(); applyTaskProbe()
            if let selectedAccountID {
                resumeDeferredRecoveryIfNeeded(
                    accountID: selectedAccountID
                )
            }
        }
    }

    /// Resigns the selected page's text input (opening a
    /// sheet/menu over a typing session must not leave the
    /// keyboard up over it).
    func dismissKeyboard() {
        if let selectedAccountID {
            webViews[selectedAccountID]?.resignTextInputIfNeeded()
        }
    }

    /// Modal presentation suspends injected page scanners;
    /// dismissal resumes them for the still-selected account
    /// (keyboard/foreground gates inside the apply functions
    /// still decide whether anything actually restarts).
    func setPageInteractionSuspended(_ suspended: Bool) {
        guard modalInteractionSuspended != suspended else { return }
        let wasSuspended = pageInteractionSuspended
        modalInteractionSuspended = suspended
        pageInteractionSuspensionChanged(wasSuspended: wasSuspended)
    }

    /// Native page context menu (long-press link/image) up or
    /// down. Scanners pause behind it exactly like a modal:
    /// the auto-approve menu window must not tap through a
    /// menu the user is reading. The keyboard is left alone
    /// (the menu may be over a text selection mid-edit).
    func noteContextMenuPresented(_ presented: Bool) {
        let wasSuspended = pageInteractionSuspended
        contextMenuPresentationCount = presented
            ? contextMenuPresentationCount + 1
            : max(0, contextMenuPresentationCount - 1)
        pageInteractionSuspensionChanged(
            wasSuspended: wasSuspended, dismissKeyboard: false
        )
    }

    private func pageInteractionSuspensionChanged(
        wasSuspended: Bool, dismissKeyboard: Bool = true
    ) {
        guard wasSuspended != pageInteractionSuspended else {
            return
        }
        if pageInteractionSuspended {
            if dismissKeyboard { self.dismissKeyboard() }
            applyAutoApprove()
            applyTaskProbe()
        } else {
            autoApproveWaitDeadline = nil
            taskProbeWaitDeadline = nil
            applyAutoApprove(
                restarting: autoApprovePendingRestartID
            )
            applyTaskProbe(restarting: taskProbePendingRestartID)
            // A WebContent termination deferred behind the
            // modal/menu has no other wake-up: selection and
            // foreground never change when a sheet dismisses,
            // so without this the selected page stayed black
            // with no recovery entry. The resume path keeps
            // its loadBlocked / selected / foreground gates,
            // and the delegate keeps the termination-burst
            // count, so an exhausted crash loop still lands
            // on the manual overlay instead of reloading.
            if let selectedAccountID {
                resumeDeferredRecoveryIfNeeded(
                    accountID: selectedAccountID
                )
            }
        }
    }

    /// Foreground return: resume a deferred termination
    /// recovery for the selected account.
    func noteForeground() {
        if let selectedAccountID {
            resumeDeferredRecoveryIfNeeded(
                accountID: selectedAccountID
            )
        }
        // A keyboard wait that expired while backgrounded
        // left its restart pending with no armed wait;
        // foreground return is its wake-up.
        if autoApprovePendingRestartID != nil {
            autoApproveWaitDeadline = nil
            scheduleAutoApproveDeferred()
        }
        if taskProbePendingRestartID != nil {
            taskProbeWaitDeadline = nil
            applyTaskProbe(restarting: taskProbePendingRestartID)
        }
    }

    private func resumeDeferredRecoveryIfNeeded(accountID: UUID) {
        guard deferredTerminatedAccountIDs.contains(accountID),
              accountID == selectedAccountID,
              !pageInteractionSuspended,
              KeyboardActivityCenter.shared.isForeground,
              loadBlockedReasons[accountID] == nil,
              let delegate = delegates[accountID] else {
            return
        }
        if delegate.resumeDeferredRecovery(
            fallbackURL: resumeURLs[accountID] ?? Self.homeURL
        ) {
            deferredTerminatedAccountIDs.remove(accountID)
            if terminatedAccountIDs.contains(accountID) { terminatedAccountIDs.remove(accountID) }
            pageLoadFailures.removeValue(forKey: accountID)
        } else if !delegate.hasDeferredRecovery {
            // Store/delegate disagreement (delegate already
            // exhausted or was reset): never leave a black
            // page with no entry -- show manual recovery.
            deferredTerminatedAccountIDs.remove(accountID)
            if !terminatedAccountIDs.contains(accountID) { terminatedAccountIDs.insert(accountID) }
        }
    }

    /// Reconciles the authoritative account list: any live
    /// page or per-account state whose ID is no longer in
    /// the list is an orphan (add/import commit rolled back
    /// after its page was built optimistically, or a delete)
    /// and is fully forgotten. Without this, invalidate only
    /// ever visited accounts still present, so the orphan
    /// page kept loading -- under a proxy configuration
    /// whose password rollback had just cleared -- and kept
    /// occupying a live WebContent slot.
    func reconcileKnownAccounts(_ accounts: [Account]) {
        knownAccountIDs = Set(accounts.map(\.id))
        hasKnownAccountList = true
        var knownStateIDs = Set(webViews.keys)
        knownStateIDs.formUnion(delegates.keys)
        knownStateIDs.formUnion(resumeURLs.keys)
        knownStateIDs.formUnion(queuedLoadURLs.keys)
        knownStateIDs.formUnion(navigationStates.keys)
        knownStateIDs.formUnion(loadBlockedReasons.keys)
        knownStateIDs.formUnion(terminatedAccountIDs)
        knownStateIDs.formUnion(recoveringAccountIDs)
        knownStateIDs.formUnion(pageLoadFailures.keys)
        knownStateIDs.formUnion(appliedProxyFingerprints.keys)
        knownStateIDs.formUnion(latestKnownProxyFingerprints.keys)
        knownStateIDs.formUnion(deferredTerminatedAccountIDs)
        knownStateIDs.formUnion(recentAccountIDs)
        // Probe/avatar/identity-only orphans: an account
        // whose page was already evicted could still hold
        // in-flight claims, retry tasks, summaries and a
        // native avatar download; without these keys it was
        // never forgotten and the download kept running
        // direct for a deleted/rolled-back account.
        knownStateIDs.formUnion(initialLoadPending)
        knownStateIDs.formUnion(loadGenerations.keys)
        knownStateIDs.formUnion(assistantAvatarLastProbeAt.keys)
        knownStateIDs.formUnion(assistantAvatarInFlight.keys)
        knownStateIDs.formUnion(assistantAvatarSummaries.keys)
        knownStateIDs.formUnion(avatarDownloadsInFlight.keys)
        knownStateIDs.formUnion(identityLastProbeAt.keys)
        knownStateIDs.formUnion(identityProbedThisLaunch)
        knownStateIDs.formUnion(identityProbeInFlight.keys)
        knownStateIDs.formUnion(identityRetryTasks.keys)
        knownStateIDs.formUnion(identitySourceFailures.keys)
        if let autoApproveAppliedAccountID {
            knownStateIDs.insert(autoApproveAppliedAccountID)
        }
        if let taskProbeAppliedAccountID {
            knownStateIDs.insert(taskProbeAppliedAccountID)
        }
        for orphanID in knownStateIDs
        where !knownAccountIDs.contains(orphanID) {
            forgetAccount(id: orphanID)
        }
        if let reservation = hiddenMetaReservation,
           !knownAccountIDs.contains(reservation.accountID) {
            cancelHiddenMeta(reason: "account-removed")
        }
    }

    private func isKnownAccount(_ accountID: UUID) -> Bool {
        !hasKnownAccountList || knownAccountIDs.contains(accountID)
    }

    init() {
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
        // Installed here, not lazily on first makeWebView:
        // a memory warning before any page exists still has
        // expendable state to shed, and the lazy install
        // meant the handler's existence depended on call
        // order. Queue .main + assumeIsolated: the callback
        // lands on the main thread in the same turn.
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMemoryWarning()
            }
        }
    }

    private func handleMemoryWarning() {
        // The hidden identity probe is expendable: abandon
        // it first under memory pressure. Retire, not just
        // cancel: the slot frees now instead of when the
        // probe's next poll notices.
        retireHiddenMeta(reason: "memory-warning")
        // Native avatar downloads hold up to 5 MiB each and
        // are re-triggerable; diagnostic summaries are
        // expendable strings. Shed both.
        cancelAllAvatarDownloads()
        assistantAvatarSummaries.removeAll()
        // Shed every non-selected web view under pressure.
        for id in Array(webViews.keys) where id != selectedAccountID {
            if let url = webViews[id]?.url { resumeURLs[id] = url }
            removeWebView(for: id)
            recentAccountIDs.removeAll { $0 == id }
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
    /// The hidden Meta probe is retired outright: it is
    /// expendable background work, and letting it keep loading
    /// across a backgrounding wasted a WebContent slot the
    /// returning user may need for an account switch. Its
    /// outcome is "cancelled", so the identity gate stays open
    /// and a later foreground probe retries.
    func pauseAllMedia() {
        for webView in webViews.values {
            webView.pauseAllMediaPlayback(completionHandler: nil)
        }
        retireHiddenMeta(reason: "backgrounded")
        // A direct avatar download must not keep running
        // into the background (and across a proxy edit made
        // while backgrounded): cancel it; the foreground
        // probe re-triggers and re-derives the route.
        cancelAllAvatarDownloads()
    }

    private func setLoadBlockedReason(_ reason: LoadBlockedReason?, for accountID: UUID) {
        if loadBlockedReasons[accountID] != reason {
            loadBlockedReasons[accountID] = reason
        }
        if reason != nil {
            // The blocked overlay supersedes any ordinary
            // failure banner for this account.
            pageLoadFailures.removeValue(forKey: accountID)
        }
        // Mirror onto the delegate so its termination/refresh
        // recovery paths fail closed too, not just load().
        delegates[accountID]?.loadBlocked = reason != nil
        // A newly blocked account must not keep a hidden Meta
        // probe loading: its data store proxy configuration is
        // being torn down (or was never usable), so continuing
        // could go direct. The probe's own re-checks are the
        // backstop; this stops the in-flight load now.
        if reason != nil {
            cancelHiddenMeta(accountID: accountID, reason: "load-blocked")
            // In-flight downloads were started under the
            // configuration that just became unusable;
            // letting them finish could ride a direct
            // connection the block exists to prevent.
            BrowserWebViewDelegate.cancelInFlightDownloads(
                accountID: accountID
            )
            cancelAvatarDownload(accountID: accountID)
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
    static let safariUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"

    func webView(for account: Account) -> WKWebView {
        touch(account.id)
        let currentFingerprint = proxyFingerprint(for: account)
        latestKnownProxyFingerprints[account.id] = currentFingerprint
        if let existingWebView = webViews[account.id] {
            if appliedProxyFingerprints[account.id] == currentFingerprint {
                return existingWebView
            }
            // Proxy changed: rebuild so the new configuration is set on
            // the data store before the replacement web view loads.
            // removeWebView cancels a running hidden Meta probe for
            // this account first: it shares the source data store,
            // so it must not keep loading (old proxy, new proxy, or
            // direct while blocked) across the change.
            let resumeURL = existingWebView.url
                ?? queuedLoadURLs[account.id] ?? resumeURLs[account.id]
            removeWebView(
                for: account.id, hiddenMetaCancelReason: "proxy-changed"
            )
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
        // Orphans first: a rolled-back add/import account is
        // absent from this list, so the loops below would
        // never visit (or tear down) its page.
        reconcileKnownAccounts(accounts)
        // Record every account's current fingerprint and cancel
        // a running hidden Meta probe whose account's proxy
        // configuration changed (or whose account is gone),
        // including the selected account: its visible page is
        // rebuilt by webView(for:) right after this, but the
        // hidden probe shares the data store and must stop
        // before that rebuild rewrites its proxy configuration,
        // not whenever its next poll happens to notice.
        // Fresh (uncached) password reads for accounts with a
        // live page or the selected account: this pass is the
        // page-rebuild decision after an edit/rollback, and a
        // password-only rollback changes nothing in the
        // endpoint -- only the Keychain value. Deciding from
        // a stale cache entry would leave the page running
        // with the rolled-back password. Non-live accounts
        // keep the cached read (no Keychain hit per account).
        var currentFingerprints: [UUID: String] = [:]
        for account in accounts {
            let fingerprint = proxyFingerprint(
                for: account,
                freshPassword: webViews[account.id] != nil
                    || account.id == selectedAccountID
            )
            currentFingerprints[account.id] = fingerprint
            // A native avatar download in flight for this
            // account started direct under the previous
            // configuration. The selected account's page is
            // only rebuilt by webView(for:) after this pass,
            // so cancel here -- at the moment the change is
            // learned -- rather than letting it finish direct
            // after forceProxy/proxy was just switched on.
            if latestKnownProxyFingerprints[account.id] != fingerprint
                || (appliedProxyFingerprints[account.id] != nil
                    && appliedProxyFingerprints[account.id] != fingerprint) {
                cancelAvatarDownload(accountID: account.id)
            }
            latestKnownProxyFingerprints[account.id] = fingerprint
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
                    != currentFingerprints[account.id] else {
                continue
            }
            if let url = webView.url { resumeURLs[account.id] = url }
            removeWebView(
                for: account.id, hiddenMetaCancelReason: "proxy-changed"
            )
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
                    retireHiddenMeta(reason: "live-webview-cap")
                }
                break
            }
            if let url = webViews[victim]?.url { resumeURLs[victim] = url }
            removeWebView(for: victim)
            recentAccountIDs.removeAll { $0 == victim }
        }
    }

    /// Frees a live slot BEFORE a new web view is created, so
    /// the live count never transiently exceeds the cap.
    /// Creating first and evicting after (the old order) put
    /// three WebContent processes on the device during every
    /// account switch at cap 2 -- exactly the memory spike the
    /// cap exists to prevent, and a jetsam risk on the switch
    /// itself. Order: retire the expendable hidden Meta probe
    /// first (preserving the previous account's page as the
    /// second live slot), then evict the least-recent
    /// non-selected page. The selected page and the account
    /// being created are never victims; if only those remain
    /// (creating a non-selected page beside the selected one
    /// at cap 1) creation proceeds and evictExcessWebViews
    /// remains the backstop.
    private func makeRoomForNewWebView(keeping keepID: UUID) {
        while liveWebViewCount >= Self.maxLiveWebViews {
            if hiddenMetaReservation != nil {
                retireHiddenMeta(reason: "live-webview-cap")
                continue
            }
            guard let victim = recentAccountIDs.first(where: {
                $0 != keepID && $0 != selectedAccountID
                    && webViews[$0] != nil
            }) else { break }
            if let url = webViews[victim]?.url {
                resumeURLs[victim] = url
            }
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
        if terminatedAccountIDs.contains(account.id) { terminatedAccountIDs.remove(account.id) }
        deferredTerminatedAccountIDs.remove(account.id)
        pageLoadFailures.removeValue(forKey: account.id)
        delegates[account.id]?.beginManualRecovery()
        if let webView = webViews[account.id] {
            if webView.url != nil { webView.reload() }
            else { webView.load(URLRequest(url: resumeURLs[account.id] ?? Self.homeURL)) }
        } else {
            _ = webView(for: account)
            delegates[account.id]?.beginManualRecovery()
        }
    }

    /// Retry from the load-failure banner: reload the failed
    /// https target (a plain webView.reload() is a no-op on the
    /// blank page a failed first load leaves behind), falling
    /// back to the resume/home URL when the failed navigation
    /// had no replayable target. Goes through load() so a
    /// pending-cookie gate still queues instead of navigating
    /// around it; a load-blocked account keeps its blocked
    /// overlay (and its banner stays hidden) instead.
    func retryPageLoad(for account: Account) {
        guard loadBlockedReasons[account.id] == nil else { return }
        let target = pageLoadFailures[account.id]?.retryURL
            ?? resumeURLs[account.id] ?? Self.homeURL
        pageLoadFailures.removeValue(forKey: account.id)
        load(accountID: account.id, url: target)
    }

    /// Toolbar refresh: reload() is a no-op on a url==nil
    /// blank page, so resend the target navigation instead
    /// (fixed8). Blocked accounts keep their overlay;
    /// initial-load-pending queues via load().
    func reloadPage(for account: Account) {
        guard loadBlockedReasons[account.id] == nil else { return }
        if let webView = webViews[account.id], webView.url != nil {
            webView.reload()
            return
        }
        load(
            accountID: account.id,
            url: resumeURLs[account.id] ?? Self.homeURL
        )
    }

    /// Fixed9 escape hatch: user confirmed ignoring a stuck
    /// pending-cookie record (e.g. left by build 22 crashing
    /// inside replay). Invalidate in-flight replay, best-
    /// effort delete the Keychain item, skip the gate for
    /// this launch, and rebuild so the page loads.
    func bypassPendingCookieCleanup(for account: Account) {
        pendingCookieBypassedAccountIDs.insert(account.id)
        _ = CredentialService.clearPendingCookies(for: account.id)
        setLoadBlockedReason(nil, for: account.id)
        _ = rebuildWebView(for: account)
    }

    func dismissPageLoadFailure(accountID: UUID) {
        pageLoadFailures.removeValue(forKey: accountID)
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

    private func proxyFingerprint(
        for account: Account, freshPassword: Bool = false
    ) -> String {
        proxyFingerprint(
            for: account,
            passwordState: account.proxySettings == nil
                ? .noPassword
                : ProxyCredentialStore.passwordState(
                    for: account.id, useCache: !freshPassword
                )
        )
    }

    private func proxyFingerprint(
        for account: Account,
        passwordState: ProxyCredentialStore.PasswordState
    ) -> String {
        // forceProxy is part of the fingerprint: toggling it with
        // no proxy settings must still rebuild, or the existing
        // direct web view would keep loading fail-open.
        // No proxy settings: never touch the Keychain. With
        // settings, an unreadable password must fingerprint
        // differently from "no password": collapsing the two
        // (the old password(for:) "" fallback) meant a page
        // built blocked/unavailable would not rebuild once
        // the Keychain recovered, and vice versa.
        let baseMaterial: String
        if let settings = account.proxySettings {
            switch passwordState {
            case .noPassword:
                baseMaterial = settings.fingerprintMaterial(password: "")
                    + "|pw=none"
            case .password(let password):
                baseMaterial = settings.fingerprintMaterial(password: password)
                    + "|pw=set"
            case .unavailable, .corrupt:
                baseMaterial = settings.fingerprintMaterial(password: "")
                    + "|pw=unavailable"
            }
        } else {
            baseMaterial = "direct"
        }
        let material = baseMaterial + "|force=\(account.forceProxy)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func makeWebView(for account: Account, initialURL: URL) -> WKWebView {
        // Final guard before this account's data-store proxy
        // configuration is rewritten below: a hidden Meta probe
        // shares that store, so one running under a different
        // fingerprint is cancelled here even if a rebuild path
        // forgot to cancel it first. (Same-fingerprint rebuilds
        // still cancel via removeWebView's source-removed path.)
        // One fresh password read drives both the fingerprint
        // and the data-store configuration below, so the two
        // can never disagree (a cached fingerprint matching
        // while the configuration was built from a different
        // password, or vice versa, after a rollback).
        let passwordState: ProxyCredentialStore.PasswordState =
            account.proxySettings == nil
            ? .noPassword
            : ProxyCredentialStore.passwordState(
                for: account.id, useCache: false
            )
        let currentFingerprint = proxyFingerprint(
            for: account, passwordState: passwordState
        )
        if latestKnownProxyFingerprints[account.id] != nil,
           latestKnownProxyFingerprints[account.id] != currentFingerprint {
            cancelAvatarDownload(accountID: account.id)
        }
        latestKnownProxyFingerprints[account.id] = currentFingerprint
        if let reservation = hiddenMetaReservation,
           reservation.accountID == account.id,
           reservation.proxyFingerprint != currentFingerprint {
            cancelHiddenMeta(reason: "proxy-changed")
        }
        // Free a slot before allocating the new WebContent
        // process (see makeRoomForNewWebView): account switches
        // must not transiently exceed the live cap.
        makeRoomForNewWebView(keeping: account.id)
        let configuration = WKWebViewConfiguration()
        // iOS 17+ persistent, per-account website data store. Cookies,
        // local storage, IndexedDB and cache are isolated by account UUID.
        // MainActor only: creating a data store off-main traps in WebKit.
        let dataStore = WKWebsiteDataStore(forIdentifier: account.id)
        var proxyUsable = true
        if let settings = account.proxySettings {
            // passwordState, not the "" fallback: a Keychain
            // read failure is .failure(.passwordUnavailable)
            // and blocks below, never an unauthenticated (or
            // direct) page.
            if case .success(let proxy) = settings.makeConfiguration(
                passwordState: passwordState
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

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.safariUserAgent
        webView.allowsBackForwardNavigationGestures = true
        // Dragging the page dismisses the keyboard (standard
        // chat behaviour); .onDrag, not .interactive, so the
        // keyboard does not track every scroll frame.
        webView.scrollView.keyboardDismissMode = .onDrag
        webView.overrideUserInterfaceStyle = themeDark ? .dark : .light
        webView.backgroundColor = themeBackgroundColor
        webView.isOpaque = true

        let delegate = BrowserWebViewDelegate(
            accountID: account.id,
            onStateChange: { [weak self, weak webView] accountID, state in
                DispatchQueue.main.async { [weak self, weak webView] in
                    MainActor.assumeIsolated {
                    // A trailing KVO publish from a removed /
                    // replaced page must not resurrect its
                    // navigation state in the store.
                    guard let self, let webView,
                          self.webViews[accountID] === webView else {
                        return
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
                }
            },
            onFinish: { [weak self, weak webView] accountID, _ in
                Task { @MainActor in
                    guard let self, let webView,
                          self.webViews[accountID] === webView else {
                        return
                    }
                    self.handlePageFinished(accountID: accountID)
                }
            }
        )
        delegate.recoveryGate = { [weak self] in
            self?.selectedAccountID == account.id
                && KeyboardActivityCenter.shared.isForeground
                && self?.pageInteractionSuspended != true
        }
        // Forwarded unconditionally: the delegate only fires
        // on its own flag flips, so presentations and endings
        // stay balanced even if the page is removed while its
        // menu is up (dropping the ending would suspend the
        // scanners for the rest of the launch).
        delegate.onContextMenuPresentedChanged = {
            [weak self] presented in
            Task { @MainActor in
                self?.noteContextMenuPresented(presented)
            }
        }
        // Native modals the delegate presents itself (JS
        // panels, download notices, certificate prompt,
        // picker/preview) suspend scanners through the same
        // counted path as context menus.
        delegate.onModalPresentedChanged = {
            [weak self] presented in
            Task { @MainActor in
                self?.noteContextMenuPresented(presented)
            }
        }
        delegate.onDeferredTermination = { [weak self, weak webView] id in
            Task { @MainActor in
                guard let self, let webView,
                      self.webViews[id] === webView else { return }
                self.deferredTerminatedAccountIDs.insert(id)
                if self.recoveringAccountIDs.contains(id) { self.recoveringAccountIDs.remove(id) }
            }
        }
        delegate.onURLChanged = { [weak self, weak webView] id, url in
            Task { @MainActor in
                guard let self, let webView,
                      self.webViews[id] === webView,
                      let failure = self.pageLoadFailures[id],
                      let url, url != failure.retryURL else {
                    return
                }
                // SPA navigation away from the failed target:
                // the banner describes a page the user has
                // already left, so it must not linger.
                self.pageLoadFailures.removeValue(forKey: id)
            }
        }
        delegate.onTerminated = { [weak self, weak webView] id in
            DispatchQueue.main.async { [weak self, weak webView] in
                MainActor.assumeIsolated {
                guard let self, let webView,
                      self.webViews[id] === webView else { return }
                if !self.terminatedAccountIDs.contains(id) { self.terminatedAccountIDs.insert(id) }
                // The terminated overlay supersedes any ordinary
                // failure banner for this account.
                self.pageLoadFailures.removeValue(forKey: id)
                }
            }
        }
        delegate.onRecoveryChanged = { [weak self, weak webView] id, recovering in
            DispatchQueue.main.async { [weak self, weak webView] in
                MainActor.assumeIsolated {
                guard let self, let webView,
                      self.webViews[id] === webView else { return }
                if recovering {
                    if !self.recoveringAccountIDs.contains(id) { self.recoveringAccountIDs.insert(id) }
                } else {
                    if self.recoveringAccountIDs.contains(id) { self.recoveringAccountIDs.remove(id) }
                }
                }
            }
        }
        delegate.onLoadFailed = { [weak self, weak webView] id, failure in
            DispatchQueue.main.async { [weak self, weak webView] in
                MainActor.assumeIsolated {
                guard let self, let webView,
                      self.webViews[id] === webView,
                      self.loadBlockedReasons[id] == nil,
                      !self.terminatedAccountIDs.contains(id)
                else { return }
                self.pageLoadFailures[id] = failure
                }
            }
        }
        delegate.onLoadStarted = { [weak self, weak webView] id in
            DispatchQueue.main.async { [weak self, weak webView] in
                MainActor.assumeIsolated {
                    guard let self, let webView,
                          self.webViews[id] === webView else { return }
                    self.pageLoadFailures.removeValue(forKey: id)
                }
            }
        }
        delegate.languageMode = languageMode
        // blob:/data: download hook posts here; registered before
        // the initial-load task navigates, removed in
        // removeWebView. The user script itself is (re)installed
        // by installUserScripts, including on theme changes.
        webView.configuration.userContentController.add(
            delegate,
            name: BrowserWebViewDelegate.downloadMessageHandlerName
        )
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
        webViewRevision += 1
        evictExcessWebViews(keeping: account.id)
        delegate.attach(to: webView)

        // Re-inject pending imported session cookies before first
        // navigation; if they cannot be cleared afterwards, do not
        // navigate (replay protection from the reference design).
        let accountID = account.id
        let generation = loadGenerations[accountID] ?? 0
        initialLoadPending.insert(accountID)
        // GCD + completion, no Swift Task frame: this is
        // the exact cold-launch stack of the build 22
        // crash (makeWebView -> applyPendingCookies).
        // The pending gate above already queues explicit
        // loads, and the generation/identity guard drops
        // the result if a rebuild superseded the web view.
        DispatchQueue.main.async { [weak self, weak webView] in
            MainActor.assumeIsolated {
                guard let self, let webView else { return }
                let finishInitialLoad: (Bool) -> Void = {
                    [weak self, weak webView] cleared in
                    guard let self, let webView,
                          (self.loadGenerations[accountID] ?? 0)
                              == generation,
                          self.webViews[accountID] === webView
                    else { return }
                    self.initialLoadPending.remove(accountID)
                    if !cleared {
                        if proxyUsable {
                            self.setLoadBlockedReason(
                                .cookieCleanupFailed, for: accountID
                            )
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
                    let target = self.queuedLoadURLs
                        .removeValue(forKey: accountID) ?? initialURL
                    self.resumeURLs[accountID] = target
                    webView.load(URLRequest(url: target))
                    // Blank-page watchdog: a first navigation
                    // that never starts (url still nil, not
                    // loading) is retried once, then surfaced
                    // as a failure banner instead of silent
                    // white. GCD only, no Swift Task frame.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 8
                    ) { [weak self, weak webView] in
                        MainActor.assumeIsolated {
                            guard let self, let webView,
                                  self.webViews[accountID] === webView,
                                  webView.url == nil,
                                  !webView.isLoading else { return }
                            webView.load(URLRequest(url: target))
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 8
                            ) { [weak self, weak webView] in
                                MainActor.assumeIsolated {
                                    guard let self, let webView,
                                          self.webViews[accountID]
                                              === webView,
                                          webView.url == nil,
                                          !webView.isLoading
                                    else { return }
                                    self.pageLoadFailures[accountID] =
                                        PageLoadFailure(
                                            message: "timeout",
                                            retryURL: target
                                        )
                                }
                            }
                        }
                    }
                }
                // No pending record (daily cold launch) or user
                // bypass: navigate directly without the lock,
                // exactly like 1.5.4. Only a real pending
                // record enters the serialized replay gate.
                if self.pendingCookieBypassedAccountIDs
                    .contains(accountID)
                    || CredentialService.hasNoPendingCookies(
                        for: accountID
                    ) {
                    finishInitialLoad(true)
                } else {
                    CredentialService.applyPendingCookies(
                        for: accountID,
                        completion: finishInitialLoad
                    )
                }
            }
        }
        // Pending-gate watchdog: if cookie replay never
        // completes, surface the blocked overlay (retry)
        // instead of a silent blank page forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            [weak self, weak webView] in
            MainActor.assumeIsolated {
                guard let self, let webView,
                      self.initialLoadPending.contains(accountID),
                      (self.loadGenerations[accountID] ?? 0)
                          == generation,
                      self.webViews[accountID] === webView
                else { return }
                self.loadGenerations[accountID] = generation + 1
                self.initialLoadPending.remove(accountID)
                self.resumeURLs[accountID] =
                    self.queuedLoadURLs[accountID] ?? initialURL
                if proxyUsable {
                    self.setLoadBlockedReason(
                        .cookieCleanupFailed, for: accountID
                    )
                }
            }
        }
        return webView
    }

    func existingWebView(for accountID: UUID) -> WKWebView? {
        webViews[accountID]
    }

    func navigationState(for accountID: UUID) -> BrowserNavigationState {
        navigationStates[accountID] ?? BrowserNavigationState()
    }

    func removeWebView(
        for accountID: UUID,
        hiddenMetaCancelReason: String = "source-removed"
    ) {
        // The hidden Meta probe is bound to this account's live
        // page and data store: tearing the source down (proxy
        // rebuild, eviction, deletion) abandons the probe now
        // instead of leaving it loading under a configuration
        // that is being replaced. Its poll loops observe the
        // cancellation and tear the hidden page down.
        cancelHiddenMeta(
            accountID: accountID, reason: hiddenMetaCancelReason
        )
        // Proxy change / forceProxy toggle / deletion:
        // in-flight downloads run under the old
        // configuration and must not finish under it (a
        // direct transfer after forceProxy was switched on
        // is exactly the leak the toggle prevents). Plain
        // eviction/rebuild-for-recovery keeps downloads.
        if hiddenMetaCancelReason == "proxy-changed"
            || hiddenMetaCancelReason == "account-removed" {
            BrowserWebViewDelegate.cancelInFlightDownloads(
                accountID: accountID
            )
            // Same for the native avatar download: it is a
            // direct connection started under the old
            // configuration, so cancel the transfer itself,
            // not just discard its result on completion.
            cancelAvatarDownload(accountID: accountID)
        }
        if webViews[accountID] != nil { webViewRevision += 1 }
        if let webView = webViews.removeValue(forKey: accountID) {
            webView.stopLoading()
            webView.evaluateJavaScript(InjectedScripts.autoApproveStopScript, completionHandler: nil)
            webView.evaluateJavaScript(InjectedScripts.taskProbeStopScript, completionHandler: nil)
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
        delegates[accountID]?.detach()
        delegates.removeValue(forKey: accountID)
        if terminatedAccountIDs.contains(accountID) { terminatedAccountIDs.remove(accountID) }
        deferredTerminatedAccountIDs.remove(accountID)
        if recoveringAccountIDs.contains(accountID) { recoveringAccountIDs.remove(accountID) }
        pageLoadFailures.removeValue(forKey: accountID)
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
    /// fingerprint/load-generation/avatar/identity trace, so a
    /// deleted account leaves nothing behind (and a re-created
    /// account with a recycled UUID inherits no stale gating).
    /// Plain eviction/rebuild must use removeWebView instead:
    /// those keep resume URL, identity gating and blocked reason.
    func forgetAccount(id accountID: UUID) {
        if hiddenMetaReservation?.accountID == accountID {
            cancelHiddenMeta(reason: "account-removed")
        }
        removeWebView(
            for: accountID, hiddenMetaCancelReason: "account-removed"
        )
        latestKnownProxyFingerprints.removeValue(forKey: accountID)
        resumeURLs.removeValue(forKey: accountID)
        queuedLoadURLs.removeValue(forKey: accountID)
        initialLoadPending.remove(accountID)
        pendingCookieBypassedAccountIDs.remove(accountID)
        recentAccountIDs.removeAll { $0 == accountID }
        setLoadBlockedReason(nil, for: accountID)
        loadGenerations.removeValue(forKey: accountID)
        assistantAvatarLastProbeAt.removeValue(forKey: accountID)
        assistantAvatarInFlight.removeValue(forKey: accountID)
        assistantAvatarSummaries.removeValue(forKey: accountID)
        cancelAvatarDownload(accountID: accountID)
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
        identityProbeInFlight.removeValue(forKey: accountID)
        identitySourceFailures.removeValue(forKey: accountID)
        identitySourceNextRetryAt.removeValue(forKey: accountID)
        identityLastLoginState.removeValue(forKey: accountID)
        identityPageNotReadyRetries.removeValue(forKey: accountID)
        identityRetryTasks.removeValue(forKey: accountID)?.cancel()
        identityRetryFireAt.removeValue(forKey: accountID)
        UserDefaults.standard.removeObject(
            forKey: metaIdentityLocationKey(accountID)
        )
        ProxyOutcomeStore.remove(for: accountID)
        ProxyCredentialStore.invalidateCache(for: accountID)
        if selectedAccountID == accountID {
            selectedAccountID = nil
        }
    }

    // MARK: - Theme / auto-approve application

    private func handlePageFinished(accountID: UUID) {
        if terminatedAccountIDs.contains(accountID) { terminatedAccountIDs.remove(accountID) }
        pageLoadFailures.removeValue(forKey: accountID)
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
    private func handleKeyboardVisibilityChange(_ visible: Bool) {
        if visible {
            applyAutoApprove(keyboardVisible: true)
        } else {
            // Hide is the wake-up for a wait that expired
            // with the keyboard still up: fresh deadline,
            // replay both pending restarts.
            if autoApprovePendingRestartID != nil {
                autoApproveWaitDeadline = nil
                scheduleAutoApproveDeferred()
            }
            if taskProbePendingRestartID != nil {
                taskProbeWaitDeadline = nil
                applyTaskProbe(
                    restarting: taskProbePendingRestartID
                )
            }
        }
    }

    /// One deferred auto-approve replay at a time: waits for
    /// the keyboard to go idle (30s cap, then re-defers via
    /// applyAutoApprove if it is still up) and re-derives the
    /// desired account, so a switch/off in between wins.
    private func scheduleAutoApproveDeferred() {
        if autoApproveDeferred { return }
        let deadline = autoApproveWaitDeadline
            ?? Date().addingTimeInterval(30)
        autoApproveWaitDeadline = deadline
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            // Budget exhausted with the keyboard still up:
            // keep the pending restart AND the expired
            // deadline (clearing it would let the next
            // re-apply mint a fresh 30s -- the infinite
            // re-extension this fixes). Only hide /
            // foreground / modal-dismissal clear it.
            return
        }
        autoApproveDeferred = true
        Task { @MainActor [weak self] in
            await KeyboardActivityCenter.shared
                .waitUntilIdle(timeout: remaining)
            guard let self else { return }
            self.autoApproveDeferred = false
            if KeyboardActivityCenter.shared.shouldDeferPageWork
                || self.pageInteractionSuspended {
                // Still deferred at the total deadline: do
                // NOT re-apply (that re-armed a fresh 30s
                // forever). Pending restart stays for the
                // hide/foreground wake-up. The expired
                // deadline stays until a wake-up clears it.
                return
            }
            self.autoApproveWaitDeadline = nil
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
        // Defer starting while the keyboard is up OR the app
        // is not foreground: the background keyboard reset
        // used to release the deferred restart into the
        // background. waitUntilIdle now parks until foreground
        // + keyboard-idle, and this re-check catches applies
        // that arrive while already backgrounded.
        let keyboardUp = keyboardVisible
            ?? KeyboardActivityCenter.shared.isVisible
        if keyboardUp || pageInteractionSuspended
            || !KeyboardActivityCenter.shared.isForeground {
            // Stop the running instance now (also covers a
            // page-finish restart landing mid-typing: the stop
            // is a no-op on the fresh document) and remember
            // to restart once the keyboard hides. Evaluating
            // the large start script is deferred, mirroring
            // applyTaskProbe. In the background the stop script
            // itself is skipped (no JS there at all; the
            // scanner's document.hidden check pauses it, and
            // the deferred replay re-derives state on return).
            if keyboardUp || pageInteractionSuspended,
               autoApproveAppliedAccountID == desiredID
                || restartedID == desiredID {
                webView.evaluateJavaScript(
                    InjectedScripts.autoApproveStopScript,
                    completionHandler: nil
                )
                autoApproveAppliedAccountID = nil
            }
            autoApprovePendingRestartID = desiredID
            // Suspended behind a modal: no deferred replay
            // (it would spin on an already-idle keyboard);
            // dismissal re-applies explicitly. The stop above
            // also clears any armed menu window in-page, so
            // a menu opened before the sheet cannot be tapped
            // behind it.
            if !pageInteractionSuspended {
                scheduleAutoApproveDeferred()
            }
            return
        }
        guard autoApproveAppliedAccountID != desiredID
                || restartedID == desiredID
                || autoApprovePendingRestartID == desiredID else {
            return
        }
        autoApprovePendingRestartID = nil
        autoApproveWaitDeadline = nil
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
        if pageInteractionSuspended {
            // Behind a modal the probe pauses like the
            // auto-approve scanner; dismissal re-applies.
            // Board-off still recycles every copy now.
            if !taskBoardEnabled {
                for webView in webViews.values {
                    webView.evaluateJavaScript(
                        InjectedScripts.taskProbeStopScript,
                        completionHandler: nil
                    )
                }
                taskProbeAppliedAccountID = nil
                taskProbePendingRestartID = nil
            } else {
                if let appliedID = taskProbeAppliedAccountID {
                    webViews[appliedID]?.evaluateJavaScript(
                        InjectedScripts.taskProbeStopScript,
                        completionHandler: nil
                    )
                    taskProbeAppliedAccountID = nil
                }
                taskProbePendingRestartID = selectedAccountID
            }
            return
        }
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
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            // Stopping the previously applied account is not
            // deferred (mirroring applyAutoApprove): switching
            // accounts with the keyboard up otherwise left the
            // probe wrappers running on the inactive account
            // until the keyboard idled -- and forever if the
            // deferral budget expired with it still up. The
            // stop script is small and runs in that account's
            // own WebContent process, not the typing page's.
            if let appliedID = taskProbeAppliedAccountID,
               appliedID != selectedAccountID {
                webViews[appliedID]?.evaluateJavaScript(
                    InjectedScripts.taskProbeStopScript,
                    completionHandler: nil
                )
                taskProbeAppliedAccountID = nil
            }
            if let restartedID { taskProbePendingRestartID = restartedID }
            if taskProbePendingRestartID == nil {
                // Wake-up marker even for an off-toggle
                // deferral with no restart target: the
                // hide/foreground replay re-derives the
                // enabled state and recycles every copy.
                taskProbePendingRestartID = selectedAccountID
            }
            if taskProbeDeferred { return }
            let deadline = taskProbeWaitDeadline
                ?? Date().addingTimeInterval(30)
            taskProbeWaitDeadline = deadline
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                // Total budget exhausted, keyboard still up:
                // keep pending + expired deadline, arm no
                // new wait (see autoApproveWaitDeadline).
                return
            }
            taskProbeDeferred = true
            Task { @MainActor [weak self] in
                await KeyboardActivityCenter.shared
                    .waitUntilIdle(timeout: remaining)
                guard let self else { return }
                self.taskProbeDeferred = false
                if KeyboardActivityCenter.shared
                    .shouldDeferPageWork
                    || self.pageInteractionSuspended {
                    return
                }
                self.taskProbeWaitDeadline = nil
                let pending = self.taskProbePendingRestartID
                self.taskProbePendingRestartID = nil
                self.applyTaskProbe(restarting: pending)
            }
            return
        }
        taskProbeDeferred = false
        taskProbeWaitDeadline = nil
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

    /// Resume-once callback box for the JS timeout races
    /// below (P1-6: no continuation in the probe chain).
    /// A result arriving before the completion registers
    /// is stored, not lost; the async shells poll
    /// `finishedValue()` instead of registering one.
    private final class JSResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((Any?) -> Void)?
        private var earlyResult: Any??
        private var finished = false

        func setCompletion(
            _ completion: @escaping (Any?) -> Void
        ) {
            lock.lock()
            if finished {
                let result = earlyResult ?? nil
                earlyResult = nil
                lock.unlock()
                completion(result)
                return
            }
            self.completion = completion
            lock.unlock()
        }

        func resume(_ value: Any?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let pending = completion
            completion = nil
            if pending == nil { earlyResult = value }
            lock.unlock()
            pending?(value)
        }

        /// Outer nil while unfinished; `.some(value)`
        /// (value itself possibly nil) once resumed.
        func finishedValue() -> Any?? {
            lock.lock()
            defer { lock.unlock() }
            return finished ? .some(earlyResult ?? nil) : nil
        }
    }

    /// evaluateJavaScript with a hard timeout. A hung page
    /// script (huge DOM scan, wedged WebContent) otherwise
    /// parked the caller forever: identity/avatar probes
    /// stayed in-flight for the launch, the hidden Meta
    /// reservation never released, and cancellation could
    /// not interrupt the await. The abandoned JS may still
    /// finish later; its result is discarded.
    /// Callback core: completion runs exactly once, on
    /// the main queue (synchronously only for an invalid
    /// timeout, before any JS is started). The GCD
    /// timeout is the bound; a late JS result after the
    /// timeout is discarded by the resume-once box.
    private func evaluateJavaScript(
        _ script: String, in webView: WKWebView,
        timeout: TimeInterval,
        completion: @escaping (Any?) -> Void
    ) {
        guard timeout > 0, timeout <= 120 else {
            completion(nil)
            return
        }
        let box = JSResumeBox()
        box.setCompletion(completion)
        let work = DispatchWorkItem { box.resume(nil) }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + timeout, execute: work
        )
        webView.evaluateJavaScript(script) { value, _ in
            work.cancel()
            box.resume(value)
        }
    }

    private func callAsyncJavaScript(
        _ script: String, in webView: WKWebView,
        timeout: TimeInterval,
        completion: @escaping (Any?) -> Void
    ) {
        guard timeout > 0, timeout <= 120 else {
            completion(nil)
            return
        }
        let box = JSResumeBox()
        box.setCompletion(completion)
        let work = DispatchWorkItem { box.resume(nil) }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + timeout, execute: work
        )
        Task { do { let value = try await webView.callAsyncJavaScript(
            script, arguments: [:], in: nil,
            contentWorld: .page
        ); work.cancel(); box.resume(value) } catch { work.cancel(); box.resume(nil) } }; if false { let result: Result<Any, Error> = .failure(NSError(domain: "x", code: 0))
            work.cancel()
            switch result {
            case .success(let value): box.resume(value)
            case .failure: box.resume(nil)
            }
        }
    }

    /// Async shells over the callback cores for the
    /// existing await callers. They poll the resume-once
    /// box instead of bridging with a continuation, so
    /// the probe chain carries no Swift-concurrency
    /// continuation at all. A cancelled caller returns
    /// nil early (callers discard cancelled results);
    /// the GCD timeout still bounds the abandoned JS.
    private func evaluateJavaScript(
        _ script: String, in webView: WKWebView,
        timeout: TimeInterval
    ) async -> Any? {
        guard timeout > 0, timeout <= 120, !Task.isCancelled else {
            return nil
        }
        let box = JSResumeBox()
        evaluateJavaScript(
            script, in: webView, timeout: timeout
        ) { box.resume($0) }
        return await pollJSResult(box)
    }

    private func callAsyncJavaScript(
        _ script: String, in webView: WKWebView,
        timeout: TimeInterval
    ) async -> Any? {
        guard timeout > 0, timeout <= 120, !Task.isCancelled else {
            return nil
        }
        let box = JSResumeBox()
        callAsyncJavaScript(
            script, in: webView, timeout: timeout
        ) { box.resume($0) }
        return await pollJSResult(box)
    }

    private func pollJSResult(_ box: JSResumeBox) async -> Any? {
        while true {
            if let value = box.finishedValue() { return value }
            if Task.isCancelled { return nil }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - Page queries (all MainActor; web views never leave it)

    struct ConversationScan {
        var threads: [ScannedThread] = []
        var pageNotFound = false
        var currentURLString: String?
    }

    func scanConversations(accountID: UUID) async -> ConversationScan {
        guard isKnownAccount(accountID),
              let webView = webViews[accountID],
              URLPolicy.isMuseHost(webView.url?.host) else {
            return ConversationScan(
                currentURLString: webViews[accountID]?.url?.absoluteString
            )
        }
        // Heavy DOM scan: never under typing/background, and
        // a still-deferred exit records nothing (empty scan
        // is not evidence threads vanished).
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            guard !KeyboardActivityCenter.shared.shouldDeferPageWork,
                  !Task.isCancelled,
                  webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return ConversationScan(
                    currentURLString: webView.url?.absoluteString
                )
            }
        }
        let current = webView.url?.absoluteString
        guard let raw = await evaluateJavaScript(
                  InjectedScripts.conversationScanScript,
                  in: webView, timeout: 6
              ),
              let json = raw as? String, json.utf8.count <= 64 * 1024,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ConversationScan(currentURLString: current)
        }
        // The page may have navigated during the scan: its
        // harvested threads must not be recorded against a
        // page (or account state) that no longer exists.
        guard webViews[accountID] === webView,
              URLPolicy.isMuseHost(webView.url?.host) else {
            return ConversationScan(
                currentURLString: webView.url?.absoluteString
            )
        }
        var scan = ConversationScan(
            currentURLString: webView.url?.absoluteString
        )
        scan.pageNotFound = object["pageNotFound"] as? Bool ?? false
        if let items = object["threads"] as? [[String: Any]] {
            // Native re-validation of page-supplied URLs
            // (the script already filters, but its output is
            // page-controlled): https Muse host only, no
            // userinfo/port, bounded count and length.
            scan.threads = items.prefix(25).compactMap { item in
                guard let url = item["url"] as? String,
                      url.count <= 2048,
                      let parsed = URL(string: url),
                      parsed.scheme?.lowercased() == "https",
                      URLPolicy.isMuseHost(parsed.host),
                      parsed.user == nil, parsed.password == nil,
                      parsed.port == nil else { return nil }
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
        guard isKnownAccount(accountID),
              let webView = webViews[accountID] else {
            return CurrentPageInfo()
        }
        var info = CurrentPageInfo(
            title: String((webView.title ?? "").prefix(200)),
            urlString: String(
                (webView.url?.absoluteString ?? "").prefix(2048)
            ),
            selectedText: ""
        )
        // Selected-text read is page JS: skip it under
        // typing/background and return the native info only.
        // The JS result is adopted only if this is still the
        // same live page on the same URL it was read from --
        // a navigation during the evaluate must not pair the
        // old page's selected text with the new page's URL.
        let boundURL = webView.url
        if !KeyboardActivityCenter.shared.shouldDeferPageWork,
           let raw = await evaluateJavaScript(
               InjectedScripts.currentPageInfoScript,
               in: webView, timeout: 6
           ),
           webViews[accountID] === webView,
           webView.url == boundURL,
           let json = raw as? String, json.utf8.count <= 64 * 1024,
           let data = json.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            info.title = String((object["title"] as? String ?? info.title).prefix(200))
            info.selectedText = String((object["selectedText"] as? String ?? "").prefix(8000))
        }
        return info
    }

    /// Fills the account page composer without sending. Retries briefly
    /// while the page is still loading/hydrating.
    func fillComposer(accountID: UUID, text: String) async -> Bool {
        guard isKnownAccount(accountID),
              let webView = webViews[accountID] else { return false }
        // Bounded wait: a keyboard that stays up (the user
        // composing in any account, or a stale-visible state)
        // must fail the fill instead of retrying forever with
        // the button stuck spinning.
        let keyboardWaitDeadline = Date().addingTimeInterval(30)
        for attempt in 0..<12 {
            // Never inject text into an external page the user
            // navigated to while this was retrying, or into a
            // deleted/rolled-back account's orphan page.
            guard isKnownAccount(accountID),
                  webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return false
            }
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            while KeyboardActivityCenter.shared.shouldDeferPageWork, !Task.isCancelled {
                let remaining = keyboardWaitDeadline.timeIntervalSinceNow
                guard remaining > 0 else { return false }
                await KeyboardActivityCenter.shared.waitUntilIdle(
                    timeout: min(5, remaining)
                )
            }
            // Cancellation during the keyboard wait must not
            // fall through into filling the composer.
            guard !Task.isCancelled,
                  webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return false
            }
            let raw = await evaluateJavaScript(
                InjectedScripts.fillComposerScript(text: text),
                in: webView, timeout: 5
            )
            if (raw as? String) == "filled" {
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
    /// verified success, nil when the page would not take the file.
    ///
    /// Authorised-target re-checks (the caller's binding check
    /// is not enough on its own): the account must still be a
    /// known account and still the selected one -- performFeed
    /// selects the target before feeding, so a switch away, a
    /// deletion or a rollback mid-feed aborts instead of
    /// attaching into a background/wrong account -- on the
    /// exact bound Muse URL, re-checked before every chunk,
    /// assemble and verify, with the page-side scripts bound
    /// to the same URL and this call's transaction ID.
    /// Feeds are serialised process-wide (bounded queue): two
    /// concurrent feeds can never interleave chunks, assemble
    /// each other's bytes under the wrong name, or clear each
    /// other's page state.
    func feedFile(
        accountID: UUID,
        fileName: String,
        mimeType: String,
        data: Data
    ) async -> String? {
        guard isKnownAccount(accountID),
              accountID == selectedAccountID,
              let webView = webViews[accountID],
              Int64(data.count) <= SharedSpaceStore.maxFeedSize else {
            return nil
        }
        // Serialise: queue behind an in-flight feed for up to
        // 3 minutes (its keyboard budget alone is 30s), then
        // fail explicitly instead of stacking chunk transfers.
        let queueDeadline = Date().addingTimeInterval(180)
        while feedInFlight {
            guard !Task.isCancelled, Date() < queueDeadline else {
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard !Task.isCancelled,
              isKnownAccount(accountID),
              accountID == selectedAccountID,
              webViews[accountID] === webView else {
            return nil
        }
        feedInFlight = true
        defer { feedInFlight = false }
        let transactionID = UUID().uuidString
        // Raw chunk size is a multiple of 3 so base64 chunks join
        // without padding in the middle.
        let chunkSize = 384 * 1024
        // Bound to the exact page the transfer starts on: any
        // navigation (especially to an external site or another
        // conversation) aborts instead of streaming file chunks
        // into that page.
        func stillBoundPage(_ boundURL: URL?) -> Bool {
            isKnownAccount(accountID)
                && accountID == selectedAccountID
                && webViews[accountID] === webView
                && URLPolicy.isMuseHost(webView.url?.host)
                && webView.url == boundURL
        }
        func cleanupOwnState() async {
            // Tail keyboard gate is in-page (the cleanup script
            // defers its clear while composing, identity- and
            // phase-checked); only ever this transaction's
            // state, and only in this web view on a Muse host.
            guard webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return
            }
            _ = await evaluateJavaScript(
                InjectedScripts.feedCleanupScript(
                    transactionID: transactionID
                ),
                in: webView, timeout: 5
            )
        }
        // One keyboard-wait budget for the whole feed: chunk and
        // assemble retries must not wait for an idle keyboard
        // forever. Once it runs out, finish up (clean the page
        // chunks below) and report the file as not accepted.
        let keyboardWaitDeadline = Date().addingTimeInterval(30)
        var keyboardWaitTimedOut = false
        func waitForKeyboardBudget() async -> Bool {
            while KeyboardActivityCenter.shared.shouldDeferPageWork,
                  !Task.isCancelled {
                let remaining = keyboardWaitDeadline.timeIntervalSinceNow
                guard remaining > 0 else {
                    keyboardWaitTimedOut = true
                    return false
                }
                await KeyboardActivityCenter.shared.waitUntilIdle(
                    timeout: min(5, remaining)
                )
            }
            return !keyboardWaitTimedOut
        }
        for round in 0..<3 {
            guard !keyboardWaitTimedOut, !Task.isCancelled else { break }
            if round > 0 {
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
            // Head keyboard gate: begin itself is page JS and
            // must not run under typing; it also refuses as
            // "busy" in-page if composition starts in the gap.
            guard await waitForKeyboardBudget() else { break }
            guard isKnownAccount(accountID),
                  accountID == selectedAccountID,
                  webViews[accountID] === webView,
                  let host = webView.url?.host,
                  URLPolicy.isMuseHost(host) else {
                continue
            }
            let boundURL = webView.url
            let began = await evaluateJavaScript(
                InjectedScripts.feedBeginScript(
                    transactionID: transactionID
                ),
                in: webView, timeout: 5
            ) as? String
            // "attached": a previous round already attached
            // (verify in the assemble loop below, no re-send).
            guard began == "ready" || began == "attached" else {
                continue
            }
            var sent = began == "attached"
            var offset = 0
            while began == "ready", offset < data.count {
                guard await waitForKeyboardBudget() else {
                    sent = false
                    break
                }
                guard !Task.isCancelled, stillBoundPage(boundURL) else {
                    sent = false
                    break
                }
                let end = min(offset + chunkSize, data.count)
                // Shared-storage slice: no per-chunk copy of
                // up to 384KB before base64 encoding.
                let chunk = data[(data.startIndex + offset)..<(data.startIndex + end)]
                let result = await evaluateJavaScript(
                    InjectedScripts.feedAppendScript(
                        transactionID: transactionID,
                        base64Chunk: chunk.base64EncodedString()
                    ),
                    in: webView, timeout: 10
                ) as? String
                if result == "busy" {
                    // IME composition started in-page: wait
                    // for the keyboard budget and retry the
                    // same chunk, never skip or duplicate it.
                    guard await waitForKeyboardBudget() else {
                        sent = false
                        break
                    }
                    continue
                }
                if result != "ok" {
                    sent = false
                    break
                }
                offset = end
                sent = offset >= data.count
            }
            if began == "ready", data.isEmpty { sent = true }
            guard sent else { continue }
            for attempt in 0..<6 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
                guard await waitForKeyboardBudget() else { break }
                guard !Task.isCancelled,
                      stillBoundPage(boundURL) else { break }
                let verdict = await evaluateJavaScript(
                    InjectedScripts.feedAssembleScript(
                        transactionID: transactionID,
                        fileName: fileName,
                        mimeType: mimeType
                    ),
                    in: webView, timeout: 10
                ) as? String
                if verdict == "busy" {
                    continue
                }
                if let verdict,
                   ["input", "drop", "paste"].contains(verdict) {
                    // Async-rejection re-check: the page can
                    // remove the attachment after our events
                    // returned (type/size validation). The
                    // state is parked "attached" with its
                    // evidence; a second assemble only
                    // verifies the trace is still there.
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard !Task.isCancelled,
                          stillBoundPage(boundURL),
                          await waitForKeyboardBudget() else {
                        break
                    }
                    let verified = await evaluateJavaScript(
                        InjectedScripts.feedAssembleScript(
                            transactionID: transactionID,
                            fileName: fileName,
                            mimeType: mimeType
                        ),
                        in: webView, timeout: 10
                    ) as? String
                    if verified == verdict {
                        await cleanupOwnState()
                        return verdict
                    }
                    if verified == "busy" {
                        continue
                    }
                    // Evidence vanished or changed: fall
                    // through to the retry (chunks retained).
                }
                // "notfound" may just mean the upload control has not
                // rendered yet; chunks stay in the page for the retry
                // unless a navigation cleared them (then re-send).
                // Probe by transaction ID: the shared chunk
                // mirror's length said nothing about whose
                // chunks they were.
                let alive = await evaluateJavaScript(
                    InjectedScripts.feedProbeScript(
                        transactionID: transactionID
                    ),
                    in: webView, timeout: 5
                )
                if (alive as? NSNumber)?.intValue ?? -1 < 0 {
                    break
                }
                if data.isEmpty {
                    // Zero chunks is this transaction's valid
                    // state, not a wiped transfer.
                    continue
                }
            }
        }
        await cleanupOwnState()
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
    func workflowSnapshot(
        accountID: UUID,
        keyboardDeadline: Date? = nil
    ) async -> WorkflowPageSnapshot? {
        guard let webView = webViews[accountID] else { return nil }
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            guard accountID == selectedAccountID, !webView.isHidden
            else { return nil }
            // A caller-shared deadline (workflowSend) caps
            // this wait inside its own total budget instead
            // of minting a fresh 30s per snapshot.
            let waitTimeout = keyboardDeadline.map {
                max(0, $0.timeIntervalSinceNow)
            } ?? 30
            guard waitTimeout > 0 else { return nil }
            await KeyboardActivityCenter.shared
                .waitUntilIdle(timeout: waitTimeout)
            // Still typing at the cap, cancelled, the page
            // was rebuilt/evicted, or selection moved away
            // during the wait: defer (nil), never read the
            // stale page or run under typing. Selection is
            // re-checked, not just web-view identity: the
            // wait was only granted because this was the
            // selected visible page.
            guard !KeyboardActivityCenter.shared.shouldDeferPageWork,
                  !Task.isCancelled,
                  accountID == selectedAccountID,
                  !webView.isHidden,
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
                  let raw = await evaluateJavaScript(
                      InjectedScripts.workflowSnapshotScript,
                      in: webView, timeout: 5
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
           // A modal (native JS panel / download notice
           // included) that rose during the snapshot read:
           // never install the probe behind it; the next
           // poll after dismissal installs it.
           !pageInteractionSuspended,
           !KeyboardActivityCenter.shared.shouldDeferPageWork {
            _ = await evaluateJavaScript(
                InjectedScripts.taskProbeStartScript,
                in: webView, timeout: 5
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
        // ONE total 30s keyboard budget for the whole send:
        // baseline snapshot wait, fill, click and verify
        // all draw from it. The old shape gave baseline,
        // fill/click and verify 30s each (90s parked with
        // the engine held, background time not counted).
        let keyboardWaitDeadline = Date().addingTimeInterval(30)
        let baseline = await workflowSnapshot(
            accountID: accountID,
            keyboardDeadline: keyboardWaitDeadline
        )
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
        func waitForKeyboard() async -> Bool {
            while KeyboardActivityCenter.shared.shouldDeferPageWork,
                  !Task.isCancelled {
                let remaining = keyboardWaitDeadline
                    .timeIntervalSinceNow
                guard remaining > 0 else { return false }
                await KeyboardActivityCenter.shared.waitUntilIdle(
                    timeout: min(5, remaining)
                )
            }
            return !KeyboardActivityCenter.shared.shouldDeferPageWork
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
            let raw = await evaluateJavaScript(
                InjectedScripts.workflowFillScript(text: text),
                in: webView, timeout: 5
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
            let raw = await evaluateJavaScript(
                InjectedScripts.workflowSendScript,
                in: webView, timeout: 5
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
        // The keyboard wait is bounded like the fill/click phase:
        // a keyboard that stays up (any account) must not park
        // verification forever with `isEngineRunning` held. A gate
        // check inside the wait lets a cancel/pause landing during
        // it end the wait at once, and exhausting the budget is
        // reported as sendNotConfirmed so the engine evidence-checks
        // the already-clicked page instead of hanging.
        let verifyKeyboardDeadline = keyboardWaitDeadline
        for _ in 0..<24 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard await sendGate() else { return .cancelled }
            while KeyboardActivityCenter.shared.shouldDeferPageWork,
                  !Task.isCancelled {
                guard await sendGate() else { return .cancelled }
                let remaining = verifyKeyboardDeadline.timeIntervalSinceNow
                guard remaining > 0 else { return .sendNotConfirmed }
                await KeyboardActivityCenter.shared.waitUntilIdle(
                    timeout: min(5, remaining)
                )
            }
            guard await sendGate() else { return .cancelled }
            guard webViews[accountID] === webView else { return .notActivated }
            let snapshot = await workflowSnapshot(
                accountID: accountID,
                keyboardDeadline: keyboardWaitDeadline
            )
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

    func load(accountID: UUID, url: URL) {
        // A stale workflow/thread target for a deleted or
        // rolled-back account must not resurrect queued/
        // resume state for an ID outside the account list.
        guard isKnownAccount(accountID) else { return }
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
    /// Ownership token, as with assistantAvatarInFlight.
    private var identityProbeInFlight: [UUID: UUID] = [:]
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
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
        guard isKnownAccount(accountID) else { return .pageNotReady }
        guard identityProbeInFlight[accountID] == nil else {
            scheduleIdentityRetry(accountID: accountID, delay: 16)
            return .busy
        }
        let probeToken = UUID()
        identityProbeInFlight[accountID] = probeToken
        defer {
            if identityProbeInFlight[accountID] == probeToken {
                identityProbeInFlight.removeValue(forKey: accountID)
            }
        }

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
        // Force (manual re-detect) bypasses rate limits, not
        // the keyboard/background gate: heavy DOM scans under
        // an active input session stall typing exactly the
        // same whoever triggered them. Still deferred after
        // the wait reports pageNotReady; the user retries
        // with the keyboard down.
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
                if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
    /// Generations retired early (cap/background): reservation
    /// already released so a new account page can take the
    /// slot, but the probe function has not exited yet. A new
    /// hidden probe must not start until the retiring one
    /// exits, or two hidden WebContent processes overlap.
    private var hiddenMetaRetiringGenerations: Set<Int> = []

    /// Abandons the running hidden probe: stops its load now;
    /// its poll loops observe the cancellation and tear down
    /// (the reservation clears when the probe function exits).
    /// The first reason wins, so a proxy-change cancellation
    /// is not overwritten by the source teardown that follows.
    private func cancelHiddenMeta(reason: String) {
        guard let reservation = hiddenMetaReservation else { return }
        if hiddenMetaCancelReasons[reservation.generation] == nil {
            hiddenMetaCancelReasons[reservation.generation] = reason
        }
        reservation.webView.stopLoading()
    }

    /// Cancels the running hidden probe only if it belongs to
    /// this account (proxy rebuild / block / removal paths).
    private func cancelHiddenMeta(accountID: UUID, reason: String) {
        guard hiddenMetaReservation?.accountID == accountID else {
            return
        }
        cancelHiddenMeta(reason: reason)
    }

    /// Cancels the hidden probe AND releases its cap slot
    /// immediately, for paths that need the slot now (account
    /// switch creating a page, backgrounding). Plain
    /// cancellation keeps the reservation until the probe's
    /// poll loop notices (up to a scan await later), which
    /// would keep the live count at the cap and force the
    /// switch to evict a real page instead. The hidden page
    /// is stopped and detached here; the probe function
    /// observes the generation mismatch at its next check
    /// and exits as cancelled. Its generation stays in
    /// hiddenMetaRetiringGenerations until then so no second
    /// hidden probe starts over the exiting one.
    private func retireHiddenMeta(reason: String) {
        guard let reservation = hiddenMetaReservation else { return }
        cancelHiddenMeta(reason: reason)
        reservation.webView.navigationDelegate = nil
        reservation.webView.uiDelegate = nil
        reservation.webView.removeFromSuperview()
        hiddenMetaRetiringGenerations.insert(reservation.generation)
        hiddenMetaReservation = nil
    }

    /// Why the running hidden probe must abort, or nil while
    /// it may continue. Re-checked at every candidate, load
    /// wait, poll, scan adoption and entry click, and by the
    /// navigation delegate before any (redirect/click)
    /// navigation is allowed: proactive cancellation on proxy
    /// change is the fast path, this is the backstop for a
    /// change that landed during an await. Fail-closed on
    /// every axis: a set cancel reason, a load block, the
    /// pending-cookie gate, a replaced/removed source page,
    /// or either proxy fingerprint (the one the live page was
    /// built with, or the latest configuration this store was
    /// told about) differing from the probe's starting one.
    private func hiddenMetaAbortReason(
        accountID: UUID, sourceWebView: WKWebView,
        generation: Int, proxyFingerprint: String
    ) -> String? {
        if let reason = hiddenMetaCancelReason(generation: generation) {
            return reason
        }
        // Backgrounded mid-probe (pauseAllMedia retires it;
        // this is the backstop for a resign that raced it):
        // expendable work never keeps loading in background.
        if !KeyboardActivityCenter.shared.isForeground {
            return "backgrounded"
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
    /// same sign-in state and proxy configuration) and deep-scans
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
        // Fail closed exactly like the visible page: when the
        // account's load is blocked (unusable proxy / forceProxy
        // with no proxy / cookie cleanup) its data store has NO
        // proxy configuration, so a hidden load here would go
        // direct and expose the real IP. Same while the first
        // navigation is still behind the pending-cookie gate,
        // and if the source page was already replaced.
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
        guard hiddenMetaReservation == nil,
              hiddenMetaRetiringGenerations.isEmpty else {
            identityMetaFallbackResults[accountID] = "skipped:hidden-busy"
            return .skipped("hidden-busy")
        }
        // Never start expendable probe work in the background.
        guard KeyboardActivityCenter.shared.isForeground else {
            identityMetaFallbackResults[accountID] =
                "skipped:backgrounded"
            return .skipped("backgrounded")
        }
        // The hidden web view is a real WebContent process and
        // must count against the live cap. It no longer evicts
        // the second live page to make room: the probe is
        // expendable identity nicety, while evicting the
        // previous account's page destroyed its live state
        // (scroll, draft, streaming reply) for it. At the cap
        // the probe simply skips (gate stays open); it runs
        // when only the source page is live.
        guard webViews.count < Self.maxLiveWebViews else {
            identityMetaFallbackResults[accountID] =
                "skipped:live-webview-cap"
            return .skipped("live-webview-cap")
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
        hidden.customUserAgent = Self.safariUserAgent
        hidden.isHidden = true
        // Restrict every navigation (redirects, window.open,
        // entry clicks) to Meta identity hosts over https;
        // without a delegate an off-host redirect would load
        // unchecked in this hidden page. The gate additionally
        // re-checks load-blocked / proxy fingerprint at
        // navigation-decision time, so a redirect or entry
        // click landing after a proxy change is refused even
        // if it was triggered before the change.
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
            hiddenMetaRetiringGenerations.remove(generation)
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
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
                attempts.append("cancelled:keyboard")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return .cancelled("keyboard")
            }
            // Per-candidate load-blocked / proxy-fingerprint
            // re-check, immediately before this candidate loads.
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
                // Per-poll load-blocked / proxy-fingerprint
                // re-check before each deep scan.
                if let outcome = abortIfNeeded() { return outcome }
                // Per-poll keyboard re-check before each deep scan;
                // a keyboard cancellation, not a failure.
                if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
                // The scan awaited: a proxy change / load block
                // landing during it discards the result instead
                // of adopting an identity read under a
                // configuration that is being replaced.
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
                    // not fire after a proxy change / load block.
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
        let raw = await evaluateJavaScript(
            InjectedScripts.identityMetaAccountDeepProbeScript,
            in: webView, timeout: 6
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
        let raw = await evaluateJavaScript(
            InjectedScripts.identityMetaAccountEntryClickScript,
            in: webView, timeout: 3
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
            raw = await callAsyncJavaScript(
                script, in: webView, timeout: 25
            )
        } else {
            raw = await evaluateJavaScript(
                script, in: webView, timeout: 15
            )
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
    /// Probe ownership token per account: forgetAccount
    /// clears the entry, and the orphaned probe's defer must
    /// not then clear a *new* probe's claim for a recycled
    /// account ID (which would admit a third concurrent one).
    private var assistantAvatarInFlight: [UUID: UUID] = [:]
    private var assistantAvatarSummaries: [UUID: String] = [:]
    /// In-flight native (direct) avatar downloads by account,
    /// so a proxy/forceProxy change, account removal, load
    /// block, backgrounding or memory warning can cancel the
    /// transfer itself instead of only discarding its result
    /// after it finished direct under the old configuration.
    private var avatarDownloadsInFlight: [UUID: AvatarDownloadDelegate] = [:]

    private func cancelAvatarDownload(accountID: UUID) {
        avatarDownloadsInFlight.removeValue(forKey: accountID)?.cancel()
    }

    private func cancelAllAvatarDownloads() {
        let delegates = Array(avatarDownloadsInFlight.values)
        avatarDownloadsInFlight.removeAll()
        for delegate in delegates { delegate.cancel() }
    }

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
        guard isKnownAccount(accountID) else { return nil }
        // Claim before any await: claiming after the keyboard
        // wait below let two concurrent triggers both pass
        // this guard and run duplicate probes/downloads.
        guard assistantAvatarInFlight[accountID] == nil else {
            return nil
        }
        let probeToken = UUID()
        assistantAvatarInFlight[accountID] = probeToken
        defer {
            if assistantAvatarInFlight[accountID] == probeToken {
                assistantAvatarInFlight.removeValue(forKey: accountID)
            }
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
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
                return nil
            }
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
                  !KeyboardActivityCenter.shared.shouldDeferPageWork,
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
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
            // account/proxy state before adopting, as below.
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
        // Hash off the MainActor: a candidate src can be a
        // multi-MB string, and hashing it here stalled typing
        // exactly like the image pipeline used to.
        let candidateSrc = candidate.src
        let urlHash = await Task.detached(priority: .utility) {
            Self.sha256Hex(Data(candidateSrc.utf8))
        }.value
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
        if url.scheme == "https" {
            // The no-proxy decision is re-derived inside
            // downloadAvatar immediately before the transfer
            // starts (after its keyboard wait): checking here
            // and downloading after that await left a window
            // where a proxy edit landed in between and the
            // native download still went direct.
            downloaded = await downloadAvatar(
                accountID: accountID, url: url
            ) {
                guard let latest = self.avatarProbeCurrentAccount(
                    accountID: accountID, webView: webView,
                    currentAccount: currentAccount
                ) else { return false }
                return latest.proxySettings == nil
                    && !latest.forceProxy
            }
            if downloaded != nil { route = "native" }
        }
        // Re-check again before the page fetch: the native
        // attempt above awaited, and the page must still be the
        // live one built with the latest proxy configuration.
        // The page fetch runs JS in the page, so it also waits
        // for a keyboard-free, foreground moment (the native
        // download above is gated the same way inside
        // downloadAvatar).
        if downloaded == nil,
           !KeyboardActivityCenter.shared.shouldDeferPageWork,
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
        guard let downloaded else {
            // Keyboard skipped the page fetch: not a download
            // failure — clear the stamp so a later trigger retries.
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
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
        // latest account/proxy state before adopting the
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
        let raw = await evaluateJavaScript(
            InjectedScripts.assistantAvatarProbeScript,
            in: webView, timeout: 6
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
        // Do not URL-parse a multi-MB candidate on the main
        // actor just for a diagnostic label.
        if src.count > 8192 { return "long-url" }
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
    nonisolated private static func isDownloadableAvatarURL(
        _ url: URL
    ) -> Bool {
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
    ///
    /// Keyboard/background gate first: even though the transfer
    /// itself now runs off the MainActor, starting network +
    /// image work mid-typing still competes with the input
    /// session, so it waits for an idle moment like the page
    /// fetch does. The caller clears its rate-limit stamp when
    /// this returns nil while deferred, so a later trigger
    /// retries instead of waiting out the interval.
    private func downloadAvatar(
        accountID: UUID, url: URL,
        stillDirect: @MainActor () -> Bool
    ) async -> Data? {
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            guard !KeyboardActivityCenter.shared.shouldDeferPageWork
            else { return nil }
        }
        // Final gate in the same MainActor turn that starts
        // the transfer: no await between this check and
        // startAvatarDownload, so a proxy edit cannot slip
        // between the decision and the direct connection.
        guard stillDirect() else { return nil }
        // Registered before the transfer starts, in the same
        // turn, so a proxy/forceProxy change landing at any
        // later point finds and cancels this exact download
        // (cancelAvatarDownload) instead of it running to
        // completion direct under the old configuration.
        let delegate = AvatarDownloadDelegate(
            maxBytes: 5 * 1024 * 1024,
            allowRedirect: { Self.isDownloadableAvatarURL($0) }
        )
        avatarDownloadsInFlight[accountID] = delegate
        defer {
            if avatarDownloadsInFlight[accountID] === delegate {
                avatarDownloadsInFlight.removeValue(forKey: accountID)
            }
        }
        return await Self.startAvatarDownload(url: url, delegate: delegate)
    }

    /// The transfer itself, nonisolated: a URLSession data
    /// delegate appends whole chunks on the session's serial
    /// delegate queue. The old implementation iterated
    /// `session.bytes` byte by byte on the MainActor (this
    /// class is @MainActor), so a multi-MB avatar was millions
    /// of main-thread appends with no keyboard gate -- a
    /// typing-visible stall for the whole download.
    /// Redirects are re-validated hop by hop (a public URL
    /// must not bounce onto a LAN/private target) and the
    /// 5 MiB cap is enforced while streaming, on the declared
    /// length and on received bytes.
    /// Synchronous start (session + task created and resumed
    /// before returning the awaitable), so the caller's
    /// MainActor gate check and the connection start are in
    /// the same turn with no executor hop in between.
    @MainActor
    private static func startAvatarDownload(
        url: URL, delegate: AvatarDownloadDelegate
    ) async -> Data? {
        // Initial URL re-validated here too, not only by the
        // caller and per redirect hop.
        guard isDownloadableAvatarURL(url), url.scheme == "https" else {
            return nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 10
        )
        request.setValue(safariUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            "image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        let session = URLSession(
            configuration: configuration, delegate: delegate,
            delegateQueue: nil
        )
        // Async shell over the callback download (P2-10):
        // poll a concrete box, no continuation. A
        // cancelled caller cancels the transfer itself
        // before returning nil, so a direct download never
        // outlives its caller's cancellation.
        let box = AvatarDataBox()
        delegate.download(request, in: session) { data in
            session.finishTasksAndInvalidate()
            box.store(data)
        }
        while true {
            if let data = box.poll() { return data }
            if Task.isCancelled {
                delegate.cancel()
                return nil
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Concrete result box for the avatar-download async
    /// shell (no generic box, no continuation). Outer
    /// nil while unfinished; `.some(data)` once done.
    private final class AvatarDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Data??

        func store(_ data: Data?) {
            lock.lock()
            if result == nil { result = .some(data) }
            lock.unlock()
        }

        func poll() -> Data?? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    private func fetchAvatarInPage(
        webView: WKWebView, urlString: String
    ) async -> Data? {
        // Shared script (Scripts.swift): same-origin
        // credentials, redirects refused (page fetch cannot
        // inspect hops), abort budget covering the body
        // read, final URL reported for the native re-check
        // in decodeAvatarFetchJSON. Through the timeout /
        // cancellation wrapper: the direct
        // callAsyncJavaScript await used before could park
        // the probe's in-flight slot past every budget if
        // WebContent wedged after the fetch resolved.
        let raw = await callAsyncJavaScript(
            InjectedScripts.assistantAvatarFetchScript(
                urlString: urlString
            ),
            in: webView, timeout: 15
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
              // Redirect landing re-check: the final URL
              // must still be a downloadable public https
              // (or blob:) avatar URL, exactly like the
              // native path's per-hop validation.
              let finalURLString = object["finalURL"] as? String,
              let finalURL = URL(string: finalURLString),
              isDownloadableAvatarURL(finalURL),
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
    /// account/proxy state after the await, like after any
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
        guard isKnownAccount(accountID) else { return nil }
        // Claim before the keyboard wait, as in
        // probeAssistantAvatar: claiming after it admitted a
        // concurrent identity probe during the wait.
        guard identityProbeInFlight[accountID] == nil else {
            return nil
        }
        let probeToken = UUID()
        identityProbeInFlight[accountID] = probeToken
        defer {
            if identityProbeInFlight[accountID] == probeToken {
                identityProbeInFlight.removeValue(forKey: accountID)
            }
        }
        // Manual trigger, but the report runs the heaviest
        // scans in the app: same keyboard/background gate as
        // manual re-detect instead of stalling sheet typing.
        if KeyboardActivityCenter.shared.shouldDeferPageWork {
            await KeyboardActivityCenter.shared.waitUntilIdle(timeout: 3)
            if KeyboardActivityCenter.shared.shouldDeferPageWork {
                return nil
            }
        }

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
                // Timeout wrapper (P1-3), not the raw async
                // API: a wedged WebContent otherwise parks
                // the diagnostic (and the probe slot) forever.
                let raw = await callAsyncJavaScript(
                    InjectedScripts.identityDiagnosticScript,
                    in: webView, timeout: 25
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


/// Navigation policy for the hidden Meta identity probe: https
/// Meta identity hosts only, no downloads, no external-app
/// schemes, no popups loading elsewhere. `navigationGate`
/// additionally refuses every navigation once the probe must
/// abort (load blocked / proxy fingerprint changed / source
/// removed), so a redirect or entry click triggered before
/// the change cannot load after it. Delegate callbacks arrive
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

/// Streaming avatar download delegate: batch-appends received
/// chunks on the URLSession delegate queue (never the main
/// thread), re-validates every redirect hop, and aborts past
/// the byte cap instead of holding an unbounded body. Single
/// use: one download, one completion, called exactly once
/// (the lock makes finish/cancel races safe).
private final class AvatarDownloadDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let allowRedirect: (URL) -> Bool
    private var data = Data()
    private var hops = 0
    private var completion: (@Sendable (Data?) -> Void)?
    private var earlyResult: Data??
    private var finished = false
    private let lock = NSLock()

    init(maxBytes: Int, allowRedirect: @escaping (URL) -> Bool) {
        self.maxBytes = maxBytes
        self.allowRedirect = allowRedirect
    }

    private var task: URLSessionDataTask?

    /// Callback download (P2-10): no continuation.
    /// Completion runs on the delegate queue, or
    /// synchronously when cancellation already latched
    /// before the download started (the task is then
    /// never created).
    func download(
        _ request: URLRequest,
        in session: URLSession,
        completion: @escaping @Sendable (Data?) -> Void
    ) {
        lock.lock()
        if finished {
            let result = earlyResult ?? nil
            earlyResult = nil
            lock.unlock()
            completion(result)
            return
        }
        self.completion = completion
        let task = session.dataTask(with: request)
        self.task = task
        lock.unlock()
        task.resume()
    }

    /// Cancels the transfer itself (proxy/forceProxy change,
    /// removal, backgrounding, memory warning). Safe before
    /// download() starts and after it finishes: the
    /// finished latch makes a late start return nil
    /// without connecting, and finish() is once-only
    /// under the lock.
    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
        finish(nil)
    }

    private func finish(_ result: Data?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let completion = self.completion
        self.completion = nil
        self.task = nil
        if completion == nil {
            earlyResult = result
        }
        lock.unlock()
        completion?(result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        hops += 1
        guard hops <= 5, let url = request.url,
              allowRedirect(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              response.expectedContentLength <= Int64(maxBytes),
              // Final landing re-check, not just per-hop:
              // the URL that actually answered must pass
              // the same allowlist as every redirect hop.
              response.url.map(allowRedirect) ?? false
        else {
            completionHandler(.cancel)
            return
        }
        if let contentType = http.value(
            forHTTPHeaderField: "Content-Type"
        )?.lowercased(),
           !contentType.hasPrefix("image/"),
           !contentType.hasPrefix("application/octet-stream") {
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0 {
            data.reserveCapacity(Int(response.expectedContentLength))
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive chunk: Data
    ) {
        // Whole-chunk append on the delegate queue; the cap is
        // checked before appending so memory stays bounded by
        // maxBytes + one chunk.
        guard data.count + chunk.count <= maxBytes else {
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard error == nil, data.count >= 100,
              data.count <= maxBytes else {
            finish(nil)
            return
        }
        finish(data)
    }
}
