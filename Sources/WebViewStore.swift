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

/// P1-3: selected-account navigation state in its own small
/// store. It used to be @Published on WebViewStore, which
/// ContentView observes whole -- every back/forward/loading/
/// URL flip (and, before the progress split, every 10Hz
/// progress tick) re-evaluated the entire root tree. Now only
/// the forward button, external bar, page overlay and the
/// progress bar subscribe here; ContentView reads the state
/// imperatively in handlers, which does not subscribe.
/// Also owns the P1-2 last-frame snapshots (memory only,
/// capped) so the overlay can paint one without observing
/// WebViewStore.
@MainActor
final class NavigationStateStore: ObservableObject {
    @Published private(set) var state = BrowserNavigationState()
    let progressModel = NavigationProgressModel()
    @Published private(set) var snapshots: [UUID: UIImage] = [:]
    private var snapshotOrder: [UUID] = []
    /// F-10: bumped by clearSnapshots (memory warning). A
    /// takeSnapshot started before the clear captures the
    /// epoch and its completion discards the bitmap if the
    /// epoch moved, instead of writing a fresh ~400pt image
    /// back into the store the warning just emptied.
    private(set) var snapshotEpoch = 0
    /// At most 3 last-frame images (~400pt wide each); the
    /// oldest is dropped on insert. Memory warning clears all.
    static let maxSnapshots = 3

    func publish(state newState: BrowserNavigationState) {
        var pinned = newState
        let progress = pinned.progress
        pinned.progress = 0
        if state != pinned { state = pinned }
        progressModel.update(
            pinned.isLoading && progress < 1
                ? min(1, max(0, progress.isFinite ? progress : 0))
                : nil
        )
    }

    func setSnapshot(_ image: UIImage, for accountID: UUID) {
        snapshots[accountID] = image
        snapshotOrder.removeAll { $0 == accountID }
        snapshotOrder.append(accountID)
        while snapshotOrder.count > Self.maxSnapshots {
            snapshots.removeValue(
                forKey: snapshotOrder.removeFirst()
            )
        }
    }

    func removeSnapshot(for accountID: UUID) {
        snapshots.removeValue(forKey: accountID)
        snapshotOrder.removeAll { $0 == accountID }
    }

    func clearSnapshots() {
        snapshotEpoch += 1
        if !snapshots.isEmpty { snapshots = [:] }
        snapshotOrder = []
    }
}

struct BrowserNavigationState: Equatable {
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress = 0.0
    var currentURL: URL?
    /// True once the main frame committed (didCommit): the
    /// cold-start skeleton dismisses on commit + settle
    /// instead of waiting for didFinish, which subresources
    /// can delay long after first paint (68 audit P1-7).
    var hasCommitted = false
    /// "domain/code" of the last main-frame navigation
    /// failure, nil after a successful finish. Surfaced in
    /// the UI overlay: a silent blank page is undiagnosable.
    var loadError: String?

    var isExternalPage: Bool {
        URLPolicy.isExternalPage(currentURL)
    }
}

/// JS evaluation with a hard timeout, for every awaited
/// evaluate/callAsync in the store. A hung WebContent process
/// (busy page, terminated renderer that never answered)
/// otherwise parked the awaiting task forever -- identity
/// probes, workflow snapshots, composer fills and file feeds
/// all wedged behind one unanswered evaluation, with their
/// in-flight flags never clearing. On timeout the evaluation
/// is abandoned (its late completion is dropped by the
/// resume-once box); callers already treat a throw/nil as
/// "could not read", so semantics are unchanged. Fire-and-
/// forget evaluations (stop/pause/theme scripts with no
/// completion) do not need this: nothing awaits them.
extension WKWebView {
    @MainActor
    private final class EvaluationTimeoutBox<T> {
        private var resumed = false
        private let continuation: CheckedContinuation<T, Error>
        var timeoutWorkItem: DispatchWorkItem?
        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }
        func resume(returning value: T) {
            guard !resumed else { return }
            resumed = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            continuation.resume(returning: value)
        }
        func resume(throwing error: Error) {
            guard !resumed else { return }
            resumed = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            continuation.resume(throwing: error)
        }
    }

    struct EvaluationTimeoutError: Error {}

    /// Bridges task cancellation into the resume-once box:
    /// a cancelled probe (background/account switch) must
    /// not stay parked in an evaluate until its 10-20s
    /// timeout, keeping the hidden WebContent alive.
    @MainActor
    private final class EvaluationCancelHolder {
        private var box: EvaluationTimeoutBox<Any?>?
        private var cancelled = false
        func setBox(_ box: EvaluationTimeoutBox<Any?>) {
            self.box = box
            if cancelled {
                box.resume(throwing: CancellationError())
            }
        }
        func cancel() {
            cancelled = true
            box?.resume(throwing: CancellationError())
        }
    }

    @MainActor
    func evaluateJavaScript(
        _ script: String, timeout: TimeInterval
    ) async throws -> Any? {
        // A cancelled task (probe cancelled on account switch /
        // background) must not dispatch more JS or hold a
        // WebContent evaluation slot just to time out.
        try Task.checkCancellation()
        let holder = EvaluationCancelHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = EvaluationTimeoutBox(continuation)
                // Assign + schedule the timeout BEFORE anything
                // that can resume the box (holder cancellation,
                // a synchronous completion): resuming first left
                // timeoutWorkItem nil to cancel, then the late
                // assignment scheduled a dead timer retaining
                // the box until it fired.
                let work = DispatchWorkItem {
                    MainActor.assumeIsolated {
                        box.resume(
                            throwing: EvaluationTimeoutError()
                        )
                    }
                }
                box.timeoutWorkItem = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + max(0.1, timeout),
                    execute: work
                )
                holder.setBox(box)
                evaluateJavaScript(script) { result, error in
                    MainActor.assumeIsolated {
                        if let error {
                            box.resume(throwing: error)
                        } else {
                            box.resume(returning: result)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in holder.cancel() }
        }
    }

    @MainActor
    func callAsyncJavaScript(
        _ script: String, timeout: TimeInterval
    ) async throws -> Any? {
        // Same cancellation gate as evaluateJavaScript above.
        try Task.checkCancellation()
        let holder = EvaluationCancelHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = EvaluationTimeoutBox(continuation)
                // Timeout assigned + scheduled before the call
                // can complete (see evaluateJavaScript above).
                let work = DispatchWorkItem {
                    MainActor.assumeIsolated {
                        box.resume(
                            throwing: EvaluationTimeoutError()
                        )
                    }
                }
                box.timeoutWorkItem = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + max(0.1, timeout),
                    execute: work
                )
                holder.setBox(box)
                callAsyncJavaScript(
                    script, arguments: [:], in: nil, in: .page,
                    completionHandler: { result in
                        MainActor.assumeIsolated {
                            switch result {
                            case .success(let value):
                                box.resume(returning: value)
                            case .failure(let error):
                                box.resume(throwing: error)
                            }
                        }
                    }
                )
            }
        } onCancel: {
            Task { @MainActor in holder.cancel() }
        }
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
    /// the selected account's state is published below.
    private var navigationStates: [UUID: BrowserNavigationState] = [:]
    /// P1-3: navigation state lives in NavigationStateStore;
    /// this computed read is for imperative callers only and
    /// subscribes nobody. Views that render it observe
    /// `navigationStore` directly.
    let navigationStore = NavigationStateStore()
    var selectedNavigationState: BrowserNavigationState {
        navigationStore.state
    }
    var progressModel: NavigationProgressModel {
        navigationStore.progressModel
    }
    /// P2-2: task-board probe push sink, wired by ContentView.
    var onTaskBoardEvent: ((UUID, String) -> Void)?
    @Published private(set) var terminatedAccountIDs: Set<UUID> = []

    /// Write only on real change: @Published fires
    /// objectWillChange even for a no-op Set insert /
    /// remove, and repeat onTerminated callbacks during
    /// a failing recovery re-rendered every observer.
    private func markTerminated(_ id: UUID) {
        if !terminatedAccountIDs.contains(id) {
            terminatedAccountIDs.insert(id)
        }
    }

    private func clearTerminated(_ id: UUID) {
        if terminatedAccountIDs.contains(id) {
            terminatedAccountIDs.remove(id)
        }
    }
    /// Why an account's first load was withheld (pending-cookie
    /// cleanup / store migration). Set in makeWebView, cleared
    /// once a load is actually issued; the UI overlays the
    /// reason with a retry action instead of leaving a silent
    /// blank page.
    @Published private(set) var loadBlockedReasons: [UUID: LoadBlockedReason] = [:]
    private var recentAccountIDs: [UUID] = []
    /// Evictions scheduled for the next runloop (66): the
    /// victim teardown (stop scripts, KVO detach, process
    /// release) used to run synchronously inside the cold
    /// switch that created the replacement page. Pending
    /// victims count as already evicted for cap purposes
    /// but stay live until the deferred teardown runs.
    private var pendingEvictionIDs: Set<UUID> = []
    /// Prewarmed pages whose load was stopped for the
    /// keyboard (66); selecting one reloads it instead of
    /// showing the half-loaded stop point.
    private var stoppedPrewarmIDs: Set<UUID> = []
    /// Rule-list prewarm is deferred until after the first
    /// page finish (66), not run in init against the first
    /// frame / first load.
    private var rulePrewarmScheduled = false
    /// Last real container size reported by the hosting
    /// view (66), so a prewarmed/cold page is created at
    /// the size it will actually be shown at instead of
    /// full-screen height (wrong breakpoints/images, then
    /// a visible reflow on switch).
    private static var cachedContainerSize: CGSize?

    static func noteContainerSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if let cached = cachedContainerSize,
           abs(cached.width - size.width) <= 1 {
            // Same width: keep the tallest height. The
            // keyboard shrinks the container and banners
            // shave it temporarily; the keyboard-down,
            // banner-free height is the size a new page
            // will be shown at.
            if size.height > cached.height {
                cachedContainerSize = size
            }
        } else {
            cachedContainerSize = size
        }
    }

    /// Frame for a newly created page: the cached real
    /// container size when known; otherwise the window
    /// minus safe areas and the app chrome (48 toolbar +
    /// 1 divider + 72 account bar) instead of raw screen
    /// bounds, which overestimated height by ~210pt.
    private static func estimatedPageBounds() -> CGRect {
        if let cached = cachedContainerSize {
            return CGRect(origin: .zero, size: cached)
        }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let window = scene?.windows.first { $0.isKeyWindow }
            ?? scene?.windows.first
        let bounds = window?.bounds
            ?? scene?.screen.bounds
            ?? CGRect(x: 0, y: 0, width: 390, height: 844)
        let insets = window?.safeAreaInsets ?? .zero
        let chrome: CGFloat = 48 + 1 + 72
        let height = max(
            200, bounds.height - insets.top - insets.bottom
                - chrome
        )
        return CGRect(
            x: 0, y: 0, width: bounds.width, height: height
        )
    }
    /// Pages created by prewarm and not yet really used: the
    /// hidden identity probe must not evict them (56 P1-5).
    private var prewarmedAccountIDs: Set<UUID> = []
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
    /// mapping, delete a store, or apply pending cookies for a
    /// deleted account.
    private var storeMigrationGenerations: [UUID: Int] = [:]
    /// Per-account workflow-send lease (69 audit P1-1):
    /// WorkflowEngine and WorkGroup dispatch share
    /// workflowSend, and two sends on one account used to
    /// interleave fill/click on the same composer (the
    /// second fill overwrote the first prompt, or a click
    /// submitted the other caller's text). The lease is
    /// held for the whole fill->click->verify call and
    /// released by defer on every exit (sent, cancelled,
    /// timeout); a waiter polls the send gate so cancel/
    /// pause still win while queued.
    private var workflowSendLeases: [UUID: UUID] = [:]
    /// Last explicit use per account (persisted), feeding the
    /// adaptive prewarm order across launches.
    private var lastUsedAt: [UUID: Date] = [:]
    private static let lastUsedDefaultsKey = "ml.accountLastUsed.v1"
    /// Live web-view cap (1.5.8 (69): up to 3), adaptive:
    /// <=3 GiB devices keep only the foreground page (a
    /// second WebContent process is what gets the app
    /// jetsammed there), 4 GiB-class keep current + most
    /// recent, >=5 GiB (iPhone 15, 6 GB) keep current + two
    /// most recent so A/B/C switching stays instant. LRU
    /// eviction + deferred-teardown retry are unchanged;
    /// the hidden identity probe still counts against the
    /// cap. Degradation: Low Power Mode or serious/critical
    /// thermal state drops to 1 immediately (observers in
    /// makeWebView evict down), memory warning sheds every
    /// non-selected page as before.
    static var maxLiveWebViews: Int {
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 1
        }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            return 1
        }
        let memory = ProcessInfo.processInfo.physicalMemory
        if memory <= 3 * 1024 * 1024 * 1024 { return 1 }
        if memory < 5 * 1024 * 1024 * 1024 { return 2 }
        return 3
    }

    enum LoadBlockedReason: Equatable {
        case cookieCleanupFailed
        case cookieMigrationFailed
        case initialLoadTimedOut

        var localizationKey: String {
            switch self {
            case .cookieCleanupFailed: return "load_blocked_cookie"
            case .cookieMigrationFailed, .initialLoadTimedOut:
                return "load_blocked_migration"
            }
        }
    }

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
    nonisolated(unsafe) private var lowPowerObserver: NSObjectProtocol?
    nonisolated(unsafe) private var thermalObserver: NSObjectProtocol?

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
            // P1-2/P0-2: last frame of the outgoing page for
            // the switch back, and the switch-to-first-screen
            // interval (ended in publish on commit/error, or
            // immediately below if already committed).
            if let oldValue {
                captureSnapshot(for: oldValue)
            }
            if selectedAccountID != nil {
                AppMetrics.begin("AccountSwitchToFirstScreen")
            }
            // Resign-input + pause-media for the outgoing page
            // live ONLY in BrowserWebView's hide/unhost (57
            // P1-13): doing it here too meant every switch paid
            // both twice in the same turn (two resign walks,
            // two media pauses) for no extra safety -- the view
            // lifecycle always runs on a switch.
            publishSelectedNavigationState()
            // Big scanner scripts land a frame later, not in
            // the switch turn (56 audit P1-7); a rapid
            // re-switch supersedes via the captured id.
            let appliedID = selectedAccountID
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          self.selectedAccountID == appliedID
                    else { return }
                    self.applyAutoApprove()
                    self.applyTaskProbe()
                }
            }
        }
    }

    init() {
        // B3/C4 rule-list compile is deferred (66): running
        // it in init put JSON generation + WebKit compile
        // against the first frame and first load. The first
        // page creation already async-applies pending lists
        // before its gated first navigation; the deferred
        // prewarm (first page finish, see handlePageFinished)
        // covers later pages.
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
        if let lowPowerObserver {
            NotificationCenter.default.removeObserver(
                lowPowerObserver
            )
        }
        if let thermalObserver {
            NotificationCenter.default.removeObserver(
                thermalObserver
            )
        }
    }

    /// Republishes the selected account's stored navigation state
    /// (empty when nothing is selected / it has no state yet).
    private func publishSelectedNavigationState() {
        let state = selectedAccountID.flatMap { navigationStates[$0] }
            ?? BrowserNavigationState()
        navigationStore.publish(state: state)
        if state.hasCommitted || state.loadError != nil {
            AppMetrics.end("AccountSwitchToFirstScreen")
        }
    }

    /// P1-2: capture the page's last frame before it leaves
    /// the screen / is torn down, so switching back (or a
    /// rebuild) can paint the static frame while the live
    /// page reloads instead of a blank/spinner. Bounded:
    /// 400pt-wide snapshot, max 3 kept (NavigationStateStore),
    /// memory only, cleared on memory warning. Any failure
    /// (no URL yet, zero bounds, snapshot error) is silent --
    /// the live page / spinner path is unchanged.
    func captureSnapshot(for accountID: UUID) {
        guard let webView = webViews[accountID],
              webView.url != nil,
              webView.bounds.width > 0,
              webView.bounds.height > 0 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = NSNumber(value: 400)
        // F-10: epoch at capture start; a memory warning
        // during the async snapshot invalidates the result.
        let epoch = navigationStore.snapshotEpoch
        webView.takeSnapshot(with: configuration) {
            [weak self] image, _ in
            guard let image else { return }
            Task { @MainActor [weak self] in
                // Deleted accounts must not regain a snapshot
                // from an in-flight capture (forgetAccount
                // removed it synchronously; this completion
                // lands after). Live or resumable pages only.
                // F-10: nor may a capture started before a
                // memory warning refill the cleared store.
                guard let self,
                      self.navigationStore.snapshotEpoch == epoch,
                      self.webViews[accountID] != nil
                        || self.resumeURLs[accountID] != nil
                else { return }
                self.navigationStore.setSnapshot(
                    image, for: accountID
                )
            }
        }
    }

    /// Short background grace for in-flight blob writes only
    /// (chunk decode/write on the serial queue, final
    /// close/move): without it, backgrounding mid-transfer
    /// could suspend the process before queued writes land.
    /// This is NOT WebView keep-alive -- no page is retained
    /// or reloaded for it, the grace ends after 8s (well
    /// before the system cap) or on foreground return, and
    /// it is only taken when a blob transfer/confirmation
    /// is actually in flight.
    private var backgroundGraceTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundGraceWorkItem: DispatchWorkItem?

    private func beginBackgroundGraceIfNeeded() {
        guard backgroundGraceTask == .invalid,
              delegates.values.contains(
                  where: { $0.hasActiveBlobTransfers }
              ) else { return }
        let task = UIApplication.shared.beginBackgroundTask(
            withName: "MuseLauncher.blob-grace"
        ) { [weak self] in
            Task { @MainActor in self?.endBackgroundGrace() }
        }
        guard task != .invalid else { return }
        backgroundGraceTask = task
        let work = DispatchWorkItem { [weak self] in
            self?.backgroundGraceWorkItem = nil
            self?.endBackgroundGrace()
        }
        backgroundGraceWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 8, execute: work
        )
    }

    func endBackgroundGrace() {
        backgroundGraceWorkItem?.cancel()
        backgroundGraceWorkItem = nil
        guard backgroundGraceTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundGraceTask)
        backgroundGraceTask = .invalid
    }

    /// App entered the background (ke diff, adopted over the
    /// broader shed-all-non-selected variant: visited pages
    /// keep draft/scroll/history, only expendable pages go).
    /// The hidden Meta probe and prewarmed pages are
    /// WebContent processes the user is not looking at, but
    /// they still count against iOS' background memory
    /// budget: under pressure the system reclaims them --
    /// and can reclaim the selected page (or the app) with
    /// them. Shed only the expendable ones here so the
    /// visible page has the best chance to survive; a
    /// removed prewarm page is recreated from its resume
    /// URL when selected. A prewarm page with an active
    /// blob download stays (blob chunks need the page
    /// alive; WKDownload does not).
    func handleEnterBackground() {
        AppMetrics.begin("BackgroundRelease")
        defer { AppMetrics.end("BackgroundRelease") }
        cancelHiddenMeta(reason: "background")
        for id in Array(prewarmedAccountIDs) {
            guard id != selectedAccountID,
                  delegates[id]?.hasActiveBlobTransfers != true,
                  let webView = webViews[id] else { continue }
            if let url = webView.url {
                resumeURLs[id] = url
            }
            removeWebView(for: id)
            recentAccountIDs.removeAll { $0 == id }
        }
        beginBackgroundGraceIfNeeded()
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
        // probe loading around the block. The probe's own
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
        if let existingWebView = webViews[account.id] {
            if recordUse,
               stoppedPrewarmIDs.remove(account.id) != nil,
               !initialLoadPending.contains(account.id),
               loadBlockedReasons[account.id] == nil {
                // Load was stopped for the keyboard while
                // prewarmed (66): resume it now that the
                // user actually opened the account.
                if existingWebView.url != nil {
                    existingWebView.reload()
                } else {
                    existingWebView.load(URLRequest(
                        url: resumeURLs[account.id]
                            ?? LastChatURLStore.load(
                                accountID: account.id
                            )
                            ?? Self.homeURL
                    ))
                }
            }
            return existingWebView
        }
        // A9: seed from the persisted last chat URL when this
        // launch has no in-memory resume URL yet (validated
        // https muse.ai chat URLs only; see LastChatURLStore).
        // 1.5.7 (60): the in-memory resume URL is recorded
        // unvalidated at eviction (whatever page the account
        // was left on -- feed/spaces included), so creation
        // re-validates it through the same chat allowlist:
        // a non-chat resume lands on the chat home, never back
        // on feed/spaces. Explicit loads queued via load()
        // (openThread/bookmark) still override the initial URL
        // in the initial-load task, and rebuild/recover keep
        // preserving their page -- only entry is filtered.
        let resume = resumeURLs[account.id].flatMap {
            LastChatURLStore.validatedURL($0)
        }
        return makeWebView(
            for: account,
            initialURL: resume
                ?? LastChatURLStore.load(accountID: account.id)
                ?? Self.homeURL
        )
    }

    private var lastUsedPersistTask: Task<Void, Never>?
    private var lastUsedLoaded = false

    private func touch(_ id: UUID, recordUse: Bool = true) {
        // Prewarm (recordUse=false) must not move the LRU at
        // all: bumping recency made the ranking reinforce its
        // own pick forever and shielded the prewarmed page
        // from eviction (56 audit P2-18). A brand-new prewarm
        // page enters at the LRU end so it is evicted first.
        guard recordUse else {
            prewarmedAccountIDs.insert(id)
            if !recentAccountIDs.contains(id) {
                recentAccountIDs.insert(id, at: 0)
            }
            return
        }
        prewarmedAccountIDs.remove(id)
        recentAccountIDs.removeAll { $0 == id }
        recentAccountIDs.append(id)
        // Cap enforcement on real use: a deferred eviction dropped
        // because its victim was selected/touched in between
        // used to leave live pages over the cap until the
        // next creation. Touching an existing page (switching
        // back to it) is exactly that moment, so re-evaluate
        // here, keeping the just-touched page. Progress-
        // checked, so this never schedules a doomed eviction
        // on every UI event while only protected pages remain.
        evictExcessIfProgressPossible(keeping: id)
        // Load first: writing a dict that only holds this
        // launch's touches would erase the persisted history
        // the prewarm ranking reads after a relaunch.
        loadLastUsedAt()
        lastUsedAt[id] = Date()
        // Debounced persist: touch() runs on every webView(for:)
        // -- account switches, ensureActivatedWebViews on many
        // UI events -- and each one used to serialize the whole
        // dict into UserDefaults synchronously. This is only
        // prewarm ranking data; a 2s coalesced write loses
        // nothing that matters if the app dies inside it.
        lastUsedPersistTask?.cancel()
        lastUsedPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.lastUsedPersistTask = nil
            self.persistLastUsedAt()
        }
    }

    private func persistLastUsedAt() {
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
        // Loaded flag, not isEmpty: an empty persisted dict
        // (fresh install, all accounts forgotten) otherwise
        // re-read UserDefaults on every touch forever.
        guard !lastUsedLoaded else { return }
        lastUsedLoaded = true
        guard let keyed = UserDefaults.standard.dictionary(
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
    /// recent use decayed over 7 days. Low Power Mode or a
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
            return recency
        }
        // Score once per account, not per sort comparison.
        return accounts
            .filter {
                $0.id != selectedAccountID
                    && webViews[$0.id] == nil
                    && loadBlockedReasons[$0.id] == nil
                    && !CookieService.isAccountDeleted($0.id)
            }
            .map { (account: $0, score: score($0)) }
            .sorted { $0.score > $1.score }
            .prefix(spare)
            .map(\.account)
    }

    /// Live WebContent processes this store is responsible for:
    /// cached account pages plus the hidden Meta identity probe
    /// while it runs (it is a real web view even though it never
    /// enters webViews).
    private var liveWebViewCount: Int {
        webViews.count + (hiddenMetaReservation == nil ? 0 : 1)
    }

    /// The page evictExcessWebViews would schedule next:
    /// preferred victim is the least-recently-used page that
    /// is neither kept nor selected; fallback is ANY other
    /// live page (least recent first, selected last) -- when
    /// the cap is 1 and keep != selected, or a live page is
    /// missing from recentAccountIDs, finding no victim would
    /// stay over the cap indefinitely, keeping the extra
    /// WebContent process the cap exists to prevent.
    private func evictionVictim(keeping keepID: UUID) -> UUID? {
        recentAccountIDs.first(where: {
            $0 != keepID && $0 != selectedAccountID
                && webViews[$0] != nil
                && !pendingEvictionIDs.contains($0)
        })
            ?? webViews.keys
                .filter {
                    $0 != keepID
                        && !pendingEvictionIDs.contains($0)
                }
                .sorted {
                    let lhs = recentAccountIDs.firstIndex(of: $0)
                        ?? -1
                    let rhs = recentAccountIDs.firstIndex(of: $1)
                        ?? -1
                    if lhs != rhs { return lhs < rhs }
                    return $0 != selectedAccountID
                        && $1 == selectedAccountID
                }
                .first
    }

    /// Retry cap enforcement after a dropped deferred
    /// eviction (or on touch), but only when the next victim
    /// evictExcessWebViews would pick can actually pass the
    /// teardown guard right now. An unconditional retry
    /// loops forever when the only excess page is protected
    /// (selected, or touched to the LRU end): schedule ->
    /// guard drops it -> retry schedules it again, one
    /// runloop turn at a time. With the progress check each
    /// retry either evicts a page or finds only protected
    /// pages and stops; the next touch/creation re-evaluates.
    private func evictExcessIfProgressPossible(
        keeping keepID: UUID
    ) {
        guard liveWebViewCount - pendingEvictionIDs.count
                > Self.maxLiveWebViews,
              let victim = evictionVictim(keeping: keepID),
              victim != selectedAccountID,
              recentAccountIDs.last != victim
                  || recentAccountIDs.count <= 1
        else { return }
        evictExcessWebViews(keeping: keepID)
    }

    /// Keep at most maxLiveWebViews pages live (LRU).
    /// The hidden Meta probe counts against the cap: creating a
    /// page while it runs evicts a non-selected page to make room,
    /// and if only protected pages remain the expendable probe is
    /// cancelled rather than exceeding the cap.
    private func evictExcessWebViews(keeping keepID: UUID) {
        // Pending (next-runloop) evictions already count
        // against the excess, so a burst of creations does
        // not schedule the same victim twice.
        while liveWebViewCount - pendingEvictionIDs.count
                > Self.maxLiveWebViews {
            // Victim selection (preferred/fallback) lives in
            // evictionVictim so the retry progress check picks
            // exactly the page this loop would schedule. The
            // expendable hidden probe still goes before any
            // real page (below).
            let victim = evictionVictim(keeping: keepID)
            guard let victim else {
                if hiddenMetaReservation != nil {
                    // cancelHiddenMeta only marks the reason and
                    // stops the load; the reservation clears when
                    // the probe task exits, which cannot happen
                    // while this loop spins on the main actor.
                    // Break: the cap is restored when the probe
                    // tears down / on the next eviction pass.
                    cancelHiddenMeta(reason: "live-webview-cap")
                }
                break
            }
            if hiddenMetaReservation != nil,
               liveWebViewCount - pendingEvictionIDs.count - 1
                   <= Self.maxLiveWebViews,
               victim == selectedAccountID {
                // Cancelling the probe alone restores the cap;
                // never evict the selected page for it. Break,
                // not continue: the reservation only clears
                // when the probe exits (see above), so looping
                // here would spin the main actor forever.
                cancelHiddenMeta(reason: "live-webview-cap")
                break
            }
            // Defer the teardown to the next runloop (66):
            // stop scripts + KVO detach + WebContent release
            // no longer run inside the cold-switch turn that
            // just created the replacement page. The victim
            // is re-checked at teardown: if it was selected
            // or really used in between (touched to the LRU
            // end), or replaced, this eviction is dropped --
            // but the cap is re-evaluated immediately (another
            // page may be evictable now) instead of staying
            // over the cap until the next creation.
            pendingEvictionIDs.insert(victim)
            let victimPage = webViews[victim]
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingEvictionIDs.remove(victim)
                    guard self.webViews[victim] === victimPage,
                          victim != self.selectedAccountID,
                          self.recentAccountIDs.last != victim
                              || self.recentAccountIDs.count <= 1
                    else {
                        self.evictExcessIfProgressPossible(
                            keeping: self.selectedAccountID
                                ?? victim
                        )
                        return
                    }
                    if let url = victimPage?.url {
                        self.resumeURLs[victim] = url
                    }
                    self.removeWebView(for: victim)
                    self.recentAccountIDs.removeAll {
                        $0 == victim
                    }
                    // Excess may have grown while this teardown
                    // was deferred (pending counted against it
                    // at schedule time); finish the job now if
                    // another page is evictable.
                    self.evictExcessIfProgressPossible(
                        keeping: self.selectedAccountID ?? victim
                    )
                }
            }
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
        clearTerminated(account.id)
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
        removeWebView(for: account.id)
        return makeWebView(for: account, initialURL: resumeURL ?? Self.homeURL)
    }

    private func makeWebView(for account: Account, initialURL: URL) -> WKWebView {
        AppMetrics.begin(
            "MakeWebViewToDidFinish",
            key: "makeWebView:\(account.id.uuidString)"
        )
        if lowPowerObserver == nil {
            // Low Power Mode dropping the cap to 1 only took
            // effect on the NEXT page creation (57 P2): evict
            // down to the new cap the moment it engages.
            _ = ProcessInfo.processInfo.isLowPowerModeEnabled
            lowPowerObserver = NotificationCenter.default
                .addObserver(
                    forName: Notification.Name
                        .NSProcessInfoPowerStateDidChange,
                    object: nil, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self,
                              ProcessInfo.processInfo
                                .isLowPowerModeEnabled,
                              let keep = self.selectedAccountID
                                ?? self.webViews.keys.first
                        else { return }
                        self.evictExcessWebViews(keeping: keep)
                    }
                }
        }
        if thermalObserver == nil {
            // Serious/critical thermal state drops the cap
            // to 1 (see maxLiveWebViews): evict down the
            // moment it engages, same as Low Power Mode,
            // instead of waiting for the next page creation.
            // Apple requires thermalState to be read before
            // registering for this notification, otherwise the
            // system never posts it.
            _ = ProcessInfo.processInfo.thermalState
            thermalObserver = NotificationCenter.default
                .addObserver(
                    forName: ProcessInfo.thermalStateDidChangeNotification,
                    object: nil, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let thermal = ProcessInfo.processInfo
                            .thermalState
                        guard thermal == .serious
                                || thermal == .critical,
                              let keep = self.selectedAccountID
                                ?? self.webViews.keys.first
                        else { return }
                        self.evictExcessWebViews(keeping: keep)
                    }
                }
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
                    self.navigationStore.clearSnapshots()
                    // Own decode caches (H4): draft/bookmark
                    // payloads up to 8MB/2MB decoded copies
                    // are pure cache (byte-equality keyed,
                    // re-decoded on next reload) -- shed them
                    // under pressure instead of holding them
                    // for the process lifetime.
                    DraftBoxStore.shedDecodeCache()
                    BookmarkStore.shedDecodeCache()
                    // Shed every non-selected web view under pressure.
                    // F-10: captureLastFrame false -- capturing
                    // here re-allocated the very bitmaps
                    // clearSnapshots just freed, at peak
                    // pressure, and the async completion wrote
                    // them back (resumeURLs is set, so its
                    // liveness check passed).
                    for id in Array(self.webViews.keys) where id != self.selectedAccountID {
                        if let url = self.webViews[id]?.url { self.resumeURLs[id] = url }
                        self.removeWebView(
                            for: id, captureLastFrame: false
                        )
                        self.recentAccountIDs.removeAll { $0 == id }
                    }
                }
            }
        }
        let configuration = WKWebViewConfiguration()
        // iOS 17+ persistent, per-account website data store.
        // Cookies, local storage, IndexedDB and cache are
        // isolated per account; the account's own id is the
        // stable store identifier. MainActor only: creating a
        // data store off-main traps in WebKit.
        // Compat: a legacy rotated-store mapping from an older
        // build is migrated back by the initial-load task
        // below, before the first navigation, and any proxy
        // configuration an older build left on this store is
        // cleared here, before the web view exists.
        let dataStore = WKWebsiteDataStore(forIdentifier: account.id)
        Self.clearLegacyProxyConfigurations(
            on: dataStore, accountID: account.id
        )
        configuration.websiteDataStore = dataStore
        configuration.allowsInlineMediaPlayback = true
        // No autoplay: [] let any page start audio/video (and its
        // decoder) unprompted, including in the hidden second web
        // view. A tap on the page's own play control still counts
        // as the required user action.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // Script may open a window only from a user gesture:
        // an unprompted window.open must not hijack the
        // current chat (createWebViewWith loads popups into
        // this same web view and additionally gates them to
        // link taps / Muse / sign-in sources).
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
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

        // Estimated container size, not .zero and not raw
        // screen bounds (66): a prewarmed page laid out at
        // 0x0 -- or ~210pt too tall -- picks wrong
        // breakpoints/images and reflows visibly on switch
        // (56 audit P1-4). SwiftUI resizes to the real
        // frame when the page is shown.
        let estimatedBounds = Self.estimatedPageBounds()
        let webView = WKWebView(
            frame: estimatedBounds, configuration: configuration
        )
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
        delegate.onTerminated = { [weak self] id in Task { @MainActor in self?.markTerminated(id) } }
        delegate.onTaskBoardEvent = { [weak self] id, json in
            Task { @MainActor in
                self?.onTaskBoardEvent?(id, json)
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
        webView.configuration.userContentController.add(
            delegate,
            name: BrowserWebViewDelegate.taskBoardMessageHandlerName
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
                // Fail-closed: pending cookies not cleared,
                // legacy migration failed, or the gate timed
                // out. Navigating now would fork the session
                // away from the legacy store (or replay pending
                // cookies). Stay blocked with a retry overlay;
                // save the target for the rebuild.
                self.setLoadBlockedReason(blockedReason, for: accountID)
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
        // Legacy store migration (compat): an account an older
        // build left on a rotated store identifier gets its
        // cookies copied back into the account.id store (and
        // the old store + mapping deleted) before the first
        // navigation, so the session survives the identifier
        // change. A failed copy keeps the mapping for the next
        // attempt and blocks navigation (fail-closed) instead
        // of forking the session between stores.
        //
        // One-time network-cache purge on that transition: the
        // account.id store may still hold cache / service-worker
        // registrations from before the account was rotated
        // away, which can pin hosts to stale content. Clearing
        // only the network-cache types before the first
        // navigation keeps cookies/localStorage/IndexedDB, so
        // the login survives. Keyed off the mapping's presence,
        // so it runs once: migration deletes the mapping.
        let needsNetworkCacheClear =
            CookieService.legacyIdentifier(for: accountID)
                .map { $0 != accountID } ?? false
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
            // Bounded wait for the previous migration: if it
            // hung (cookie store never answered), this task
            // must not queue behind it forever. Proceeding is
            // safe -- the actual cookie copy still serializes
            // on CookieService's copy chain, and pending
            // application on CredentialService's chain.
            if let previousMigration {
                await Self.awaitAbandoning(
                    previousMigration, timeout: 35
                )
            }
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
            // (mapping write, store deletion, pending-cookie
            // apply).
            @MainActor func isCurrent() -> Bool {
                guard let self else { return false }
                // Cancellation is part of currency: removeWebView
                // cancels this task advisorially, and a task
                // that only re-checked token/generation kept
                // migrating/applying pending cookies for a page
                // that no longer exists. The rebuild's task
                // (serialized behind this one) re-does the work
                // from the persisted mapping.
                return !Task.isCancelled
                    && self.storeMigrationTokens[accountID]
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
                migrationOK = await CookieService
                    .migrateLegacyStoreIfNeeded(
                        for: accountID,
                        expectSourceCookies: expectSourceCookies
                    )
                // Superseded/deleted mid-copy: the copy may have
                // landed, but this task must not proceed to
                // purge/pending/load for a page that is no
                // longer current; the newer task re-checks the
                // mapping itself.
                if migrationOK, !isCurrent() {
                    migrationOK = false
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
            // stale cache must go. A superseded web view skips
            // it; its replacement recomputes
            // needsNetworkCacheClear (the mapping is gone once
            // migration succeeded, so a skipped purge is not
            // retried -- cache only, never the session).
            if needsNetworkCacheClear, isCurrent(), isLivePage() {
                await Self.clearNetworkCache(of: dataStore)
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
        @MainActor func scheduleInitialLoadTimeout() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                MainActor.assumeIsolated {
                    if gateFinished {
                        return
                    } else if timeoutAttempts < 3 {
                        timeoutAttempts += 1
                        scheduleInitialLoadTimeout()
                    } else {
                        // Abandon the migration task itself, not
                        // just the load: cancel it and drop its
                        // registration so the retry rebuild's
                        // migration does not serialize behind a
                        // hung predecessor forever. The cookie
                        // copy/pending chains inside CookieService
                        // / CredentialService still serialize the
                        // actual store work, so abandoning the
                        // registration cannot race two copies.
                        migrationTask.cancel()
                        if self.storeMigrationTokens[accountID]
                            == migrationToken {
                            self.storeMigrationTokens.removeValue(
                                forKey: accountID
                            )
                            self.storeMigrationTasks.removeValue(
                                forKey: accountID
                            )
                        }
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
    /// fetch cache + service-worker registrations). Cookies,
    /// localStorage and IndexedDB are untouched.
    /// Awaits a task with a hard cap, abandoning it (not
    /// cancelling -- the caller decides that) when the cap
    /// passes. The abandoned task's late completion is
    /// dropped by the resume-once box.
    private static func awaitAbandoning(
        _ task: Task<Void, Never>, timeout: TimeInterval
    ) async {
        @MainActor final class Box {
            var resumed = false
            var work: DispatchWorkItem?
        }
        let box = Box()
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in
            @MainActor func resumeOnce() {
                guard !box.resumed else { return }
                box.resumed = true
                box.work?.cancel()
                box.work = nil
                continuation.resume()
            }
            // Timeout assigned + scheduled before the task can
            // complete and resume (see EvaluationTimeoutBox).
            let work = DispatchWorkItem {
                MainActor.assumeIsolated { resumeOnce() }
            }
            box.work = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + timeout, execute: work
            )
            Task { @MainActor in
                await task.value
                resumeOnce()
            }
        }
    }

    private static func clearNetworkCache(
        of dataStore: WKWebsiteDataStore
    ) async {
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeServiceWorkerRegistrations
        ]
        // Bounded: removeData's completion is not guaranteed
        // to fire (wedged WebContent), and this sits on the
        // first-navigation gate. Cache purge is best-effort;
        // abandoning it after 10s never risks the session.
        @MainActor final class Box {
            var resumed = false
            var work: DispatchWorkItem?
        }
        let box = Box()
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in
            @MainActor func resumeOnce() {
                guard !box.resumed else { return }
                box.resumed = true
                box.work?.cancel()
                box.work = nil
                continuation.resume()
            }
            // Timeout assigned + scheduled before removeData
            // can complete and resume (see EvaluationTimeoutBox).
            let work = DispatchWorkItem {
                MainActor.assumeIsolated { resumeOnce() }
            }
            box.work = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 10, execute: work
            )
            dataStore.removeData(
                ofTypes: types, modifiedSince: .distantPast
            ) {
                MainActor.assumeIsolated { resumeOnce() }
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
        // Timed evaluations: the plain callback form never
        // fires on a wedged WebContent process, so the back
        // button silently did nothing. A timeout/throw at
        // either step falls through to historyBack (native
        // goBack when available) instead of trapping the
        // user on the dead page.
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView,
                  self.webViews[accountID] === webView else {
                return
            }
            var closedOverlay = false
            do {
                closedOverlay = (try await webView
                    .evaluateJavaScript(
                        closeOverlay, timeout: 2.0
                    ) as? Bool) == true
            } catch {
                closedOverlay = false
            }
            guard self.webViews[accountID] === webView else {
                return
            }
            guard closedOverlay else {
                self.historyBack(webView)
                return
            }
            // Overlay dismissal is async in React; verify it
            // actually closed. If Escape was ignored, fall
            // through to history instead of trapping the user.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard self.webViews[accountID] === webView else {
                return
            }
            var stillOpen = true
            do {
                stillOpen = (try await webView
                    .evaluateJavaScript(
                        Self.overlayStillOpenScript,
                        timeout: 1.5
                    ) as? Bool) == true
            } catch {
                stillOpen = true
            }
            guard self.webViews[accountID] === webView else {
                return
            }
            // Still open after Escape (or unverifiable): do
            // not trap the user; history is the last resort.
            // Closed: this press is fully consumed.
            if stillOpen {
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

    func removeWebView(
        for accountID: UUID,
        hiddenMetaCancelReason: String = "source-removed",
        captureLastFrame: Bool = true
    ) {
        // P1-2: last frame before teardown (eviction/rebuild/
        // background shed); async completion stores it even
        // though the page is gone by then. P0-2: an unfinished
        // makeWebView interval ends here, not never.
        // F-10: the memory-warning shed passes false.
        if captureLastFrame {
            captureSnapshot(for: accountID)
        }
        AppMetrics.end(
            "MakeWebViewToDidFinish",
            key: "makeWebView:\(accountID.uuidString)"
        )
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
        // after teardown.
        delegates[accountID]?.detach()
        // Pool bookkeeping must not outlive the page (57
        // P1-16): a stale prewarmed mark shielded the NEXT
        // page for this account from hidden-probe eviction
        // accounting and misranked prewarm.
        prewarmedAccountIDs.remove(accountID)
        pendingEvictionIDs.remove(accountID)
        stoppedPrewarmIDs.remove(accountID)
        if let webView = webViews.removeValue(forKey: accountID) {
            // Stop the scanner/probe scripts explicitly (57
            // P1-16): the web view may be retained past this
            // teardown (hosting container, in-flight snapshot
            // closures), and its JS timers/observers otherwise
            // keep running in the detached page.
            webView.evaluateJavaScript(
                InjectedScripts.autoApproveStopScript,
                completionHandler: nil
            )
            webView.evaluateJavaScript(
                InjectedScripts.taskProbeStopScript,
                completionHandler: nil
            )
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
            webView.configuration.userContentController
                .removeScriptMessageHandler(
                    forName: BrowserWebViewDelegate.taskBoardMessageHandlerName
                )
            webView.removeFromSuperview()
        }
        delegates.removeValue(forKey: accountID)
        clearTerminated(accountID)
        navigationStates.removeValue(forKey: accountID)
        if accountID == selectedAccountID {
            publishSelectedNavigationState()
        }
        assistantAvatarLastProbeAt.removeValue(forKey: accountID)
        if autoApproveAppliedAccountID == accountID {
            autoApproveAppliedAccountID = nil
        }
        if autoApprovePausedAccountID == accountID {
            autoApprovePausedAccountID = nil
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
        loadLastUsedAt()
        lastUsedAt.removeValue(forKey: accountID)
        // Deletion persists immediately (and cancels the
        // debounced write, which would otherwise rewrite the
        // same dict pointlessly).
        lastUsedPersistTask?.cancel()
        lastUsedPersistTask = nil
        persistLastUsedAt()
        removeWebView(
            for: accountID, hiddenMetaCancelReason: "account-removed"
        )
        // The migration registration intentionally stays until
        // the task finishes and unregisters itself (token
        // check): dropping it here is what let a rebuild's
        // migration run concurrently with the old one. The
        // account UUID is never reused, so no new task will
        // ever register under it.
        navigationStore.removeSnapshot(for: accountID)
        resumeURLs.removeValue(forKey: accountID)
        queuedLoadURLs.removeValue(forKey: accountID)
        initialLoadPending.remove(accountID)
        recentAccountIDs.removeAll { $0 == accountID }
        setLoadBlockedReason(nil, for: accountID)
        loadGenerations.removeValue(forKey: accountID)
        assistantAvatarLastProbeAt.removeValue(forKey: accountID)
        assistantAvatarKnownProbedThisLaunch.remove(accountID)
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
        AppMetrics.end(
            "MakeWebViewToDidFinish",
            key: "makeWebView:\(accountID.uuidString)"
        )
        clearTerminated(accountID)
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
        if !rulePrewarmScheduled {
            rulePrewarmScheduled = true
            // Deferred rule-list compile (66): first screen
            // is up; warm the cache for later pages off the
            // finish turn itself.
            Task { @MainActor in
                try? await Task.sleep(
                    nanoseconds: 2_000_000_000
                )
                ContentRuleLists.prewarm()
            }
        }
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
    /// Accounts whose data store already had any legacy
    /// proxy configuration cleared (compat, proxy removed in
    /// 1.5.7 (48)). Persisted so makeWebView does not pay the
    /// proxyConfigurations write on every creation forever;
    /// an account id not in the set (new, restored, or first
    /// launch after upgrade) is cleared once and recorded.
    private static let proxyClearedDefaultsKey =
        "ml.proxyConfigurationsClearedAccountIDs.v1"
    private static var proxyClearedAccountIDs: Set<UUID>?

    private static func clearLegacyProxyConfigurations(
        on dataStore: WKWebsiteDataStore, accountID: UUID
    ) {
        if proxyClearedAccountIDs == nil {
            let stored = UserDefaults.standard.stringArray(
                forKey: proxyClearedDefaultsKey
            ) ?? []
            proxyClearedAccountIDs = Set(
                stored.compactMap(UUID.init(uuidString:))
            )
        }
        guard proxyClearedAccountIDs?.contains(accountID) != true
        else { return }
        dataStore.proxyConfigurations = []
        proxyClearedAccountIDs?.insert(accountID)
        if let ids = proxyClearedAccountIDs {
            UserDefaults.standard.set(
                ids.map(\.uuidString).sorted(),
                forKey: proxyClearedDefaultsKey
            )
        }
    }

    /// P2-1: the nine persistent user scripts are installed
    /// as two bundled IIFEs (see InjectedScripts.bundleSource):
    /// documentStart (IME tracker + blob download hook, which
    /// must precede page script) and documentEnd (theme,
    /// mutation hub, header-avatar repair, general page fix,
    /// attachment preview, undelivered resend, reading
    /// position -- in the original install order, hub before
    /// its subscribers). WKUserScript is immutable, so the
    /// three bundle instances are shared and rebuilt never;
    /// theme change swaps the documentEnd bundle variant.
    /// Avatar-repair module source is byte-identical to the
    /// initial logic; only its packaging changed.
    private static let undeliveredResendSource: String = {
        let keys = [
            "resend_undelivered", "resend_action",
            "resend_retrying", "resend_draft_present",
            "resend_failed_final"
        ]
        return InjectedScripts.undeliveredResendScript(
            zhLabels: keys.map { L10n.text($0, language: .zh) },
            enLabels: keys.map { L10n.text($0, language: .en) }
        )
    }()

    private static func documentEndBundle(
        dark: Bool
    ) -> WKUserScript {
        WKUserScript(
            source: InjectedScripts.bundleSource(modules: [
                ("theme", InjectedScripts.themeScript(dark: dark), false),
                ("mutationHub", InjectedScripts.mutationHubScript, true),
                ("headerAvatarRepair", InjectedScripts.headerAvatarRepairScript, true),
                ("generalPageFix", InjectedScripts.generalPageFixScript, true),
                ("attachmentPreview", InjectedScripts.attachmentPreviewRepairScript, true),
                ("undeliveredResend", undeliveredResendSource, true),
                ("readingPosition", ReadingPosition.scriptSource, true)
            ]),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
    }

    private static let documentStartBundle = WKUserScript(
        source: InjectedScripts.bundleSource(modules: [
            ("imeTracker", InjectedScripts.imeTrackerScript, false),
            ("downloadHook", InjectedScripts.downloadHookScript, false)
        ]),
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )
    private static let documentEndDarkBundle =
        documentEndBundle(dark: true)
    private static let documentEndLightBundle =
        documentEndBundle(dark: false)

    private func installUserScripts(on controller: WKUserContentController) {
        controller.removeAllUserScripts()
        controller.addUserScript(Self.documentStartBundle)
        controller.addUserScript(
            themeDark ? Self.documentEndDarkBundle
                : Self.documentEndLightBundle
        )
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

    /// Account whose scanner was paused (not stopped) by
    /// the willShow tiny pause script; keyboard hide resumes
    /// exactly this account in place. Cleared on resume or
    /// when the scanner is stopped/switched off.
    private var autoApprovePausedAccountID: UUID?

    private func handleKeyboardVisibilityChange(_ visible: Bool) {
        if visible {
            // Synchronous tiny pause in the willShow turn
            // itself: pause() disconnects the observer and
            // clears the interval, no DOM reads, so nothing
            // scans through the animation or early typing.
            if let appliedID = autoApproveAppliedAccountID,
               let webView = webViews[appliedID] {
                webView.evaluateJavaScript(
                    InjectedScripts.autoApprovePauseScript,
                    completionHandler: nil
                )
                autoApprovePausedAccountID = appliedID
            }
            // A prewarmed page nobody has opened yet must not
            // keep loading against the keyboard animation /
            // typing (66): stop its load in the willShow
            // turn. It stays live (state, cookies, partial
            // DOM); selecting it resumes via the normal
            // creation/selection paths, and a stopped load
            // simply re-navigates on use if needed.
            for id in prewarmedAccountIDs
            where id != selectedAccountID {
                if let page = webViews[id], page.isLoading {
                    page.stopLoading()
                    stoppedPrewarmIDs.insert(id)
                }
            }
            // Keyboard show/hide is pause/resume only: the
            // scanner instance (observer disconnected,
            // interval cleared by pause()) stays in the page
            // and resumes in place. The old deferred stop +
            // start-script re-injection on every keyboard
            // cycle reset attempt counts and paid a large
            // script parse per typing session. Stopping is
            // reserved for level-off / account switch /
            // page-finish-while-typing (applyAutoApprove).
        } else if autoApprovePendingRestartID != nil {
            scheduleAutoApproveDeferred()
        } else if let pausedID = autoApprovePausedAccountID {
            // Resume in place (attempt counts/menu state
            // preserved); no start-script re-injection.
            autoApprovePausedAccountID = nil
            if autoApproveAppliedAccountID == pausedID {
                webViews[pausedID]?.evaluateJavaScript(
                    InjectedScripts.autoApproveResumeScript,
                    completionHandler: nil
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
            if autoApprovePausedAccountID == appliedID {
                autoApprovePausedAccountID = nil
            }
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
                if autoApprovePausedAccountID == desiredID {
                    autoApprovePausedAccountID = nil
                }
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
                  InjectedScripts.conversationScanScript, timeout: 10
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
               InjectedScripts.currentPageInfoScript, timeout: 10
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

    /// Host+path identity for page binding: query/fragment
    /// changes (tracking params, SPA state) are the same
    /// page, a different host or path is not. Full-URL
    /// equality used to abort a send whose URL merely gained
    /// a query item, and the retry then sent the prompt
    /// again.
    static func sameHostPath(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs,
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased(),
              lhsHost == rhsHost else {
            return false
        }
        func normalizedPath(_ url: URL) -> String {
            var path = url.path
            while path.count > 1, path.hasSuffix("/") {
                path.removeLast()
            }
            return path.isEmpty ? "/" : path
        }
        return normalizedPath(lhs) == normalizedPath(rhs)
    }

    /// Total keyboard-wait budget shared by one fill/feed
    /// call. Each waitUntilIdle is capped at 5 s, but the
    /// old outer `while isVisible` loop was unbounded: a
    /// keyboard held up by continuous typing parked the
    /// (non-structured, never-cancelled) share/feed task
    /// indefinitely. 30 s of cumulative keyboard waiting,
    /// then the caller abandons and reports failure instead
    /// of lingering.
    private static let keyboardWaitBudget: TimeInterval = 30

    /// Waits for the keyboard to hide within the caller's
    /// cumulative deadline. Returns false when the budget
    /// is exhausted (keyboard still up) or the task was
    /// cancelled; true once the keyboard is down.
    private func waitForKeyboardIdle(
        deadline: Date
    ) async -> Bool {
        while KeyboardActivityCenter.shared.isVisible {
            if Task.isCancelled { return false }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            await KeyboardActivityCenter.shared.waitUntilIdle(
                timeout: min(5, remaining)
            )
        }
        return !Task.isCancelled
    }

    /// Fills the account page composer without sending. Retries briefly
    /// while the page is still loading/hydrating.
    /// `stillSelected` is re-checked every round, immediately
    /// before injecting: callers used to verify the target
    /// was still the selected account only once before the
    /// call, so switching accounts during the retry/keyboard
    /// waits still wrote the text into the now-background
    /// account's composer.
    func fillComposer(
        accountID: UUID,
        text: String,
        stillSelected: @MainActor () -> Bool
    ) async -> Bool {
        guard stillSelected(),
              let webView = webViews[accountID] else {
            return false
        }
        let keyboardDeadline = Date().addingTimeInterval(
            Self.keyboardWaitBudget
        )
        for attempt in 0..<12 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            guard await waitForKeyboardIdle(
                deadline: keyboardDeadline
            ) else { return false }
            // Re-check AFTER every wait, immediately before
            // injecting: the sleep/keyboard wait above is
            // exactly when the user can navigate away or
            // switch accounts, and the old entry-only check
            // then filled whatever page replaced the chat.
            guard !Task.isCancelled,
                  stillSelected(),
                  webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return false
            }
            if let raw = try? await webView.evaluateJavaScript(
                   InjectedScripts.fillComposerScript(text: text),
                   timeout: 10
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
        data: Data,
        stillSelected: @MainActor () -> Bool
    ) async -> String? {
        guard stillSelected(),
              let webView = webViews[accountID],
              Int64(data.count) <= SharedSpaceStore.maxFeedSize else {
            return nil
        }
        let keyboardDeadline = Date().addingTimeInterval(
            Self.keyboardWaitBudget
        )
        // Raw chunk size is a multiple of 3 so base64 chunks join
        // without padding in the middle.
        let chunkSize = 384 * 1024
        // Bound to the exact page the transfer starts on: any
        // navigation (especially to an external site) aborts
        // instead of streaming file chunks into that page.
        func stillBoundPage(_ boundURL: URL?) -> Bool {
            // stillSelected() every round/chunk/assemble
            // attempt: switching accounts mid-transfer stops
            // the feed instead of attaching the file to the
            // now-background account's composer (callers only
            // checked selection once, before the call).
            stillSelected()
                && webViews[accountID] === webView
                && URLPolicy.isMuseHost(webView.url?.host)
                && Self.sameHostPath(webView.url, boundURL)
        }
        for round in 0..<3 {
            if round > 0 {
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
            // Switched away / cancelled: stop outright, do
            // not burn the remaining rounds waiting for a
            // selection that may never come back.
            guard !Task.isCancelled, stillSelected() else {
                return nil
            }
            guard webViews[accountID] === webView,
                  let host = webView.url?.host,
                  URLPolicy.isMuseHost(host) else {
                continue
            }
            let boundURL = webView.url
            let began = try? await webView.evaluateJavaScript(
                InjectedScripts.feedBeginScript, timeout: 10
            )
            guard (began as? String) == "ready" else { continue }
            var sent = true
            var offset = 0
            while offset < data.count {
                guard await waitForKeyboardIdle(
                    deadline: keyboardDeadline
                ) else {
                    // Keyboard budget exhausted / cancelled:
                    // abandon the whole feed, no lingering.
                    return nil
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
                    ),
                    timeout: 15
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
                    ),
                    timeout: 15
                )
                if let verdict = verdict as? String,
                   ["input", "drop", "paste"].contains(verdict) {
                    return verdict
                }
                // "notfound" may just mean the upload control has not
                // rendered yet; chunks stay in the page for the retry
                // unless a navigation cleared them (then re-send).
                // A decoded-and-cached File (H2) also counts
                // as alive: assemble clears the base64 chunks
                // once the File exists, and the retry must
                // re-deliver that File, not re-send the file.
                let alive = try? await webView.evaluateJavaScript(
                    "window.__museFeedFile ? 1 : "
                        + "(window.__museFeedChunks"
                        + " ? window.__museFeedChunks.length : -1)",
                    timeout: 5
                )
                if (alive as? NSNumber)?.intValue ?? -1 <= 0 {
                    break
                }
            }
        }
        if stillSelected(),
           webViews[accountID] === webView,
           URLPolicy.isMuseHost(webView.url?.host) {
            _ = try? await webView.evaluateJavaScript(
                InjectedScripts.feedCleanupScript, timeout: 5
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
        // Typed parse result: the snapshot JSON carries up to
        // ~160k chars of message text, and JSONSerialization
        // over it on the MainActor every ~3s poll was a
        // typing-visible hitch. Parse detached into Sendable
        // fields; only the validated values come back.
        struct ParsedSnapshot: Sendable {
            var ok: Bool
            var hasErrorMarker: Bool
            var probeInstalled: Bool
            var statusRaw: String?
            var assistantTextRaw: String?
            var assistantCountRaw: Int?
            var lastCodeTextRaw: String?
            var composerLengthRaw: Int?
            var urlRaw: String?
        }
        func readSnapshot() async -> ParsedSnapshot? {
            guard webViews[accountID] === webView,
                  let raw = try? await webView.evaluateJavaScript(
                      InjectedScripts.workflowSnapshotScript,
                      timeout: 10
                  ),
                  let json = raw as? String
            else { return nil }
            let parsed = await Task.detached(priority: .utility) {
                () -> ParsedSnapshot? in
                guard let data = json.data(using: .utf8),
                      let object = try? JSONSerialization
                          .jsonObject(with: data) as? [String: Any]
                else { return nil }
                let error = object["error"]
                let hasError = error != nil
                    && !(error is NSNull)
                    && (error as? String)?.isEmpty != true
                return ParsedSnapshot(
                    ok: (object["ok"] as? Bool) == true,
                    hasErrorMarker: hasError,
                    probeInstalled:
                        (object["probeInstalled"] as? Bool) == true,
                    statusRaw: object["status"] as? String,
                    assistantTextRaw:
                        object["assistantText"] as? String,
                    assistantCountRaw:
                        (object["assistantCount"] as? NSNumber)?
                            .intValue,
                    lastCodeTextRaw:
                        object["lastCodeText"] as? String,
                    composerLengthRaw:
                        (object["composerLength"] as? NSNumber)?
                            .intValue,
                    urlRaw: object["url"] as? String
                )
            }.value
            guard webViews[accountID] === webView else {
                return nil
            }
            return parsed
        }
        var object = await readSnapshot()
        // Keyboard rose during the read: return the snapshot
        // as-is (status may stay unknown without the probe)
        // rather than evaluating the large probe start script
        // under typing; the next poll installs it.
        if let current = object,
           !current.probeInstalled,
           !KeyboardActivityCenter.shared.isVisible {
            _ = try? await webView.evaluateJavaScript(
                InjectedScripts.taskProbeStartScript, timeout: 10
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
        guard let object,
              object.ok,
              !object.hasErrorMarker,
              let statusRaw = object.statusRaw,
              let assistantTextRaw = object.assistantTextRaw,
              let assistantCountRaw = object.assistantCountRaw,
              let lastCodeTextRaw = object.lastCodeTextRaw,
              let composerLengthRaw = object.composerLengthRaw,
              let urlRaw = object.urlRaw,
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
        snapshot.assistantCount = max(0, assistantCountRaw)
        snapshot.lastCodeText = Self.workflowSnapshotTail(lastCodeTextRaw)
        snapshot.composerLength = max(0, composerLengthRaw)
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
        // Per-account lease (see workflowSendLeases): queue
        // behind any in-flight send on this account instead
        // of interleaving fill/click with it. Bounded wait:
        // a holder wedged past the budget (its own loops are
        // all capped well under this) fails this caller as
        // definitively not-sent -- nothing was filled or
        // clicked by us -- rather than parking forever.
        let leaseToken = UUID()
        let leaseDeadline = Date().addingTimeInterval(180)
        while let holder = workflowSendLeases[accountID],
              holder != leaseToken {
            if Task.isCancelled { return .cancelled }
            guard Date() < leaseDeadline else {
                return .composerNotFound
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard await sendGate() else { return .cancelled }
        }
        workflowSendLeases[accountID] = leaseToken
        defer {
            if workflowSendLeases[accountID] == leaseToken {
                workflowSendLeases.removeValue(forKey: accountID)
            }
        }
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
            guard webViews[accountID] === webView,
                  URLPolicy.isMuseHost(webView.url?.host) else {
                return false
            }
            if Self.sameHostPath(webView.url, boundURL) {
                return true
            }
            // A first send from the root/new-chat page creates
            // the conversation URL (/chat/<id>) as it lands;
            // that path change is the same dispatch, not a
            // page switch. Treating it as unbound returned
            // .notMusePage after the click and the retry
            // duplicated the prompt. Narrowed (68 audit P1-5):
            // a root binding accepts only root/new or the
            // created /chat/<id> -- never /settings, another
            // section, or any other path the user wandered to.
            let boundPath = boundURL?.path ?? ""
            guard boundPath.isEmpty || boundPath == "/"
                || boundPath == "/chat" || boundPath == "/new"
            else { return false }
            let currentPath = webView.url?.path ?? ""
            if currentPath.isEmpty || currentPath == "/"
                || currentPath == "/chat"
                || currentPath == "/new" {
                return true
            }
            let parts = currentPath.split(separator: "/")
            return parts.count == 2 && parts.first == "chat"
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
                InjectedScripts.workflowFillScript(
                    text: text,
                    boundPath: boundURL?.path ?? ""
                ),
                timeout: 15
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
                InjectedScripts.workflowSendScript(
                    boundPath: boundURL?.path ?? ""
                ), timeout: 15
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
        // Bounded by one 30s deadline shared with the keyboard
        // wait: the old loop waited out the keyboard with no
        // cap, so a keyboard left up parked verification (and
        // the run) forever. Cancellation is checked every
        // round; exhausting the budget is sendNotConfirmed,
        // which keeps the attempt marker for evidence-checking
        // instead of re-sending.
        let verifyDeadline = Date().addingTimeInterval(30)
        for _ in 0..<24 {
            guard Date() < verifyDeadline, !Task.isCancelled else {
                return .sendNotConfirmed
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard await sendGate() else { return .cancelled }
            while KeyboardActivityCenter.shared.isVisible,
                  !Task.isCancelled {
                let remaining = verifyDeadline.timeIntervalSinceNow
                guard remaining > 0 else { return .sendNotConfirmed }
                await KeyboardActivityCenter.shared.waitUntilIdle(
                    timeout: min(5, remaining)
                )
            }
            guard !Task.isCancelled else { return .cancelled }
            guard await sendGate() else { return .cancelled }
            guard webViews[accountID] === webView else { return .notActivated }
            // Evidence must come from the bound page: another
            // chat's empty composer must not confirm this send.
            guard stillBoundPage() else { continue }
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
    /// Accounts whose sign-in transition re-armed one heavy
    /// identity round despite a known identity.
    private var identityHeavyAfterLogin: Set<UUID> = []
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
        identityHeavyAfterLogin.insert(accountID)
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
        // Timeout (nil) is unknown, not an empty store:
        // loginState must not flip to loggedOut (which
        // would clear gates / stop probing) on a wedged
        // cookie store.
        let readableCookies = await CookieService
            .allCookiesIfReadable(for: accountID)
        let cookies = readableCookies ?? []
        let loginState = readableCookies == nil
            ? LoginState.unknown
            : CookieService.loginState(from: cookies)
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

        // Known identity (56 audit P1-5): cookie light check
        // above is all that runs per launch/switch. Heavy DOM
        // sources + hidden Meta page only on manual force, on
        // a Meta account page, or once after a sign-in
        // transition (identity may have changed). Otherwise
        // re-check lightly at idle (30 min) instead of
        // re-running every heavy source every launch.
        if alreadyKnown, !force, !metaPageBypass,
           !identityHeavyAfterLogin.contains(accountID) {
            identityProbedThisLaunch.insert(accountID)
            scheduleIdentityRetry(accountID: accountID, delay: 1800)
            return .rateLimited
        }
        identityHeavyAfterLogin.remove(accountID)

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
    private var hiddenMetaReservation: (
        accountID: UUID, generation: Int, webView: WKWebView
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
        generation: Int
    ) -> String? {
        // A cancelled probe task (background / account switch)
        // must abort here too: the loops below swallow
        // CancellationError with `try? await sleep`, so without
        // this check a cancelled probe keeps the hidden
        // WebContent alive until its deadline (and spins the
        // main actor while doing so).
        if Task.isCancelled {
            return "task-cancelled"
        }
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
                $0 != accountID && $0 != selectedAccountID
                    && !prewarmedAccountIDs.contains($0)
                    && webViews[$0] != nil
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
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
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
                generation: generation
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
            webView: hidden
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
                generation: generation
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
            InjectedScripts.identityMetaAccountDeepProbeScript,
            timeout: 20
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
            InjectedScripts.identityMetaAccountEntryClickScript,
            timeout: 10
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
            // Bounded tighter (57 P2): a wedged page held the
            // per-account probe slot (and its retry schedule)
            // for 30s/20s per source; identity sources that
            // have not answered in 15s/10s are not about to.
            raw = try? await webView.callAsyncJavaScript(
                script, timeout: 15
            )
        } else {
            raw = try? await webView.evaluateJavaScript(
                script, timeout: 10
            )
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
    /// Accounts whose avatar already probed this launch
    /// while identity + cached avatar were both known:
    /// probing stops for the launch (manual force aside).
    /// Not cleared on web-view eviction, only on forget.
    private var assistantAvatarKnownProbedThisLaunch: Set<UUID> = []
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
              URLPolicy.isMuseHost(webView.url?.host) else {
            return nil
        }
        return latest
    }

    func probeAssistantAvatar(
        account: Account,
        knownURLHash: String?,
        hasCachedImage: Bool,
        identityKnown: Bool = false,
        force: Bool = false,
        currentAccount: @MainActor () -> Account?
    ) async -> AssistantAvatarFetch? {
        let accountID = account.id
        guard !assistantAvatarInFlight.contains(accountID) else {
            return nil
        }
        // Tiered probing: identity known + avatar cached +
        // source hash known means there is nothing to learn
        // after one check per launch; stop probing (the old
        // 30-minute re-probe ran heavy DOM scans forever).
        // Manual force (re-detect) always runs.
        if !force, identityKnown, hasCachedImage,
           knownURLHash != nil,
           assistantAvatarKnownProbedThisLaunch.contains(accountID) {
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
        if identityKnown, hasCachedImage, knownURLHash != nil {
            assistantAvatarKnownProbedThisLaunch.insert(accountID)
        }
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
        // Native download first for https sources; it never
        // carries cookies. The decision uses the latest account
        // record re-checked immediately before the download,
        // never the snapshot from probe entry.
        if url.scheme == "https",
           avatarProbeCurrentAccount(
               accountID: accountID, webView: webView,
               currentAccount: currentAccount
           ) != nil {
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
            InjectedScripts.assistantAvatarProbeScript, timeout: 15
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
        // Non-standard IPv4 forms (2130706433, 127.1,
        // 0177.0.0.1, 0x7f000001) resolve to loopback in
        // inet_aton-style parsers; reject anything IP-shaped
        // that is not a plain public name.
        let labels = host.split(
            separator: ".", omittingEmptySubsequences: false)
        if labels.contains(where: {
            $0.lowercased().hasPrefix("0x")
        }) {
            return false
        }
        if host.allSatisfy({ $0.isASCII
            && ($0.isNumber || $0 == ".") }) {
            return false
        }
        return true
    }

    /// Direct native download; never sends cookies. Streamed
    /// with a hard 5MB cap (declared length checked first, then
    /// chunked accumulation aborts past the cap) so a huge
    /// or lying response is never materialised whole. The
    /// accumulation runs in a nonisolated function: iterating
    /// URLSession.AsyncBytes byte-by-byte in a MainActor-
    /// formed closure resumed on the main thread per byte,
    /// hitching typing for the whole download. Redirects
    /// are re-validated against the same URL policy.
    /// Nonisolated streamed fetch with cap (see
    /// downloadAvatar). Bytes accumulate into a 64KB buffer
    /// flushed into Data per chunk, never per byte.
    nonisolated private static func fetchAvatarBytes(
        session: URLSession, request: URLRequest, maxBytes: Int
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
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
        var buffer: [UInt8] = []
        buffer.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                data.append(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if data.count > maxBytes {
                    throw GovernedHTTPError(
                        statusCode: 413, retryAfterSeconds: nil
                    )
                }
            }
        }
        if !buffer.isEmpty {
            data.append(contentsOf: buffer)
            if data.count > maxBytes {
                throw GovernedHTTPError(
                    statusCode: 413, retryAfterSeconds: nil
                )
            }
        }
        return (data, response)
    }

    private func downloadAvatar(url: URL) async -> Data? {
        let configuration = URLSessionConfiguration.ephemeral
        // Explicitly cellular-capable (67): defaults already
        // allow it, but stating it keeps a future config edit
        // from silently making avatars Wi-Fi-only. Expensive /
        // constrained access is allowed because the user is
        // looking at the account list; waitsForConnectivity is
        // capped by the 15 s resource timeout, so a dead link
        // still fails fast instead of hanging the fetch.
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = true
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
                try await Self.fetchAvatarBytes(
                    session: session, request: request,
                    maxBytes: maxBytes
                )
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
            InjectedScripts.assistantAvatarFetchScript(
                urlString: urlString
            ),
            timeout: 30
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
                  pixelWidth * pixelHeight <= 16_777_216 else {
                return nil
            }
            // ImageIO thumbnail at the 512px output bound
            // (1.5.8 (69)) instead of UIImage(data:) full
            // decode: a 4096x4096 source used to materialise
            // ~64MB to produce a <=512px avatar. Aspect and
            // side checks use the header dimensions above;
            // the thumbnail preserves aspect + orientation.
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                      source, 0, thumbOptions as CFDictionary
                  ) else {
                return nil
            }
            let image = UIImage(cgImage: thumbnail)
            let size = image.size
            guard size.width >= 8, size.height >= 8 else {
                return nil
            }
            let side = min(CGFloat(pixelWidth),
                           CGFloat(pixelHeight))
            guard max(CGFloat(pixelWidth),
                      CGFloat(pixelHeight)) / side <= 2 else {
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
                // Scale from the THUMBNAIL's short side (the
                // bitmap actually drawn), not the original's:
                // targetSide was derived from header pixels.
                let scale = targetSide
                    / min(size.width, size.height)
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

        let readableCookies = await CookieService
            .allCookiesIfReadable(for: accountID)
        let cookies = readableCookies ?? []
        let login = readableCookies == nil
            ? LoginState.unknown
            : CookieService.loginState(from: cookies)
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
                    timeout: 60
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
    /// Email masking via "@"-window prefilter: running
    /// the email regex over the whole report backtracks
    /// quadratically on long alphanumeric runs. Only a
    /// +-128-char window around each "@" (at most 3000
    /// windows) is regexed, and a match must contain
    /// that "@".
    nonisolated static func maskEmails(
        in text: String
    ) -> String {
        guard let regex = try? NSRegularExpression(
            pattern:
                #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#
        ) else { return text }
        let source = text as NSString
        let length = source.length
        let localChars = NSCharacterSet(
            charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz"
                + "0123456789._%+-"
        )
        var ranges: [NSRange] = []
        var cursor = 0
        var windows = 0
        while cursor < length && windows < 3000 {
            let found = source.range(
                of: "@", options: [],
                range: NSRange(
                    location: cursor, length: length - cursor
                )
            )
            if found.location == NSNotFound { break }
            windows += 1
            let at = found.location
            cursor = at + 1
            let start = max(0, at - 128)
            let end = min(length, at + 129)
            let window = source.substring(
                with: NSRange(
                    location: start, length: end - start
                )
            )
            let matches = regex.matches(
                in: window,
                range: NSRange(
                    location: 0,
                    length: (window as NSString).length
                )
            )
            guard let hit = matches.first(where: {
                $0.range.location <= at - start
                    && at - start < NSMaxRange($0.range)
            }) else { continue }
            var range = NSRange(
                location: start + hit.range.location,
                length: hit.range.length
            )
            // A local part longer than the window would
            // leave its prefix unmasked: extend left over
            // the local-part run (bounded) so the whole
            // address is masked, not just its tail.
            var extended = 0
            while range.location > 0 && extended < 4096 {
                let prev = source.character(
                    at: range.location - 1
                )
                guard localChars.characterIsMember(prev)
                else { break }
                range.location -= 1
                range.length += 1
                extended += 1
            }
            if let last = ranges.last,
               NSIntersectionRange(last, range).length > 0 {
                continue
            }
            ranges.append(range)
        }
        guard !ranges.isEmpty else { return text }
        var output = ""
        var lastEnd = 0
        for range in ranges {
            output += source.substring(
                with: NSRange(
                    location: lastEnd,
                    length: range.location - lastEnd
                )
            )
            let match = source.substring(with: range)
            if let at = match.firstIndex(of: "@") {
                let first = match.first.map(String.init) ?? "*"
                output += "\(first)***\(match[at...])"
            } else {
                output += "***"
            }
            lastEnd = NSMaxRange(range)
        }
        output += source.substring(
            with: NSRange(
                location: lastEnd, length: length - lastEnd
            )
        )
        return output
    }

    nonisolated static func maskDiagnosticText(
        _ text: String
    ) -> String {
        var result = Self.maskEmails(in: text)
        let patterns: [(String, (String) -> String)] = [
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
