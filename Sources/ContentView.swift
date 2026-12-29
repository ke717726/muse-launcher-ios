import SwiftUI
import UIKit

/// Owns the auxiliary stores without publishing anything itself.
/// ContentView used to @StateObject all three directly, so every
/// task-board poll, shared-space import tick and workflow
/// transition redrew the entire root view (toolbar, web-view
/// representables, account bar, sheet wrappers). Now only the
/// small subviews that display their state observe them
/// (badges, workflow banner, save-error alert, the sheets);
/// ContentView reads them imperatively in handlers, which does
/// not subscribe.
@MainActor
final class ContentAuxStores: ObservableObject {
    let taskBoard = TaskBoardStore()
    let sharedSpaceStore = SharedSpaceStore()
    let workflowStore = WorkflowStore()
}

/// Owns the in-flight identity/avatar/quota probe chain so an
/// account switch can cancel it (68 audit P2-5): the chain used
/// to be an unstructured Task nobody could reach, so a hidden
/// page kept running DOM scans after the user moved on. A
/// reference box because onPageFinished is a stored closure
/// that cannot write ContentView @State. Main-actor touched
/// only (page-finish, select, onChange all run there); the
/// generation fences a superseded chain even where an await
/// inside WebViewStore does not observe cancellation.
final class PageProbeTaskBox {
    var task: Task<Void, Never>?
    var accountID: UUID?
    var generation = 0

    func cancel(ifNot accountID: UUID?) {
        guard self.accountID != accountID else { return }
        task?.cancel()
        task = nil
        self.accountID = nil
        generation += 1
    }
}

struct ContentView: View {
    @ObservedObject var accountStore: AccountStore
    @ObservedObject var webViewStore: WebViewStore
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var auxStores = ContentAuxStores()
    private var taskBoard: TaskBoardStore { auxStores.taskBoard }
    private var sharedSpaceStore: SharedSpaceStore {
        auxStores.sharedSpaceStore
    }
    private var workflowStore: WorkflowStore { auxStores.workflowStore }

    @State private var activatedAccountIDs: Set<UUID> = []
    // T1: toolbar sheet flags live in ToolbarSheetState, held
    // by @State (not @StateObject) so flipping one does NOT
    // invalidate ContentView's whole tree; only the tiny
    // ToolbarSheetHost observing it re-renders.
    @State private var sheetState = ToolbarSheetState()
    @State private var showingAddAccount = false
    @State private var editingAccount: Account?
    @State private var deletingAccount: Account?
    @State private var showingCreateGroup = false
    @State private var openedGroupID: UUID?
    /// Fences the delayed onOpenGroup presentation: a newer
    /// open (or a dismiss/direct open) supersedes a pending one
    /// instead of the stale asyncAfter reopening/retargeting.
    @State private var openGroupGeneration = 0
    /// A8: accounts whose login prompt was dismissed this
    /// session (per account; cleared when login succeeds).
    @State private var loginPromptDismissedIDs: Set<UUID> = []
    /// A8 confirmation: the account whose signed-out state has
    /// survived a fresh probe + confirmation delay while still
    /// selected and not loading. The prompt shows only for
    /// this id, so a stale cached loggedOut (pending cookies
    /// not yet applied, page still loading after a switch)
    /// cannot flash it before the probe corrects the state.
    @State private var loginPromptConfirmedID: UUID?
    @State private var loginPromptTask: Task<Void, Never>?
    /// B1: cold-start snapshot, only for the empty-store
    /// fallback bar (the store loads synchronously, so the
    /// normal first frame already has real accounts).
    @State private var coldSnapshot: AccountListSnapshot?
    /// 1.5.7 (55) cold-start skeleton: the account whose first
    /// dynamic page is still loading behind a static cached
    /// first screen (account tile + placeholder bars). Armed
    /// once per process in onAppear, dismissed on first finish
    /// (+settle), on error/blocked/terminated, on account
    /// switch, or by a 3.5s hard timeout -- it can never wedge
    /// the page. Toolbar and account bar stay live above it.
    /// 1.5.7 (60): the old 8s cap matched the ~9s blank-card
    /// stall in the 真机录屏 -- isLoading can stay true long
    /// after first paint while subresources/avatar images
    /// trickle in, so waiting for it hid an already-usable
    /// page. 3.5s reveals the real page (its own loading UI
    /// included) instead of covering it.
    @State private var coldSkeletonAccountID: UUID?
    @State private var coldSkeletonArmed = true
    @State private var coldSkeletonTimeoutTask: Task<Void, Never>?
    @State private var coldSkeletonSettleTask: Task<Void, Never>?
    @State private var pendingColdSelectID: UUID?
    @State private var feedNotice: FeedNotice?
    @State private var feedNoticeTask: Task<Void, Never>?
    @State private var feedNoticeGeneration = 0
    /// Switch-delayed work handles: a rapid re-switch cancels
    /// the previous account's delayed probe/refresh instead
    /// of stacking sleeping tasks that each wake and bail.
    @State private var switchProbeTask: Task<Void, Never>?
    @State private var switchRefreshTask: Task<Void, Never>?
    @State private var prewarmTask: Task<Void, Never>?
    @State private var pageProbeBox = PageProbeTaskBox()
    @State private var prewarmScheduledID: UUID?
    /// handleAppear runs once the account store has loaded
    /// (it may be deferred past first frame, see
    /// AccountStore.init); this fences the onAppear +
    /// isLoaded-onChange pair to a single run.
    @State private var didHandleAppear = false
    @State private var lastEnsuredAccountID: UUID?
    /// Keyboard state is deliberately NOT observed here.
    /// KeyboardActivityCenter is the single source (shared with
    /// WebViewStore's deferral checks), but observing it in
    /// ContentView re-ran this whole body on every keyboard
    /// show/hide — toolbar, every activated BrowserWebView's
    /// updateUIView, all account buttons/avatars, and the
    /// type-erased sheet/dialog wrappers — landing a main-thread
    /// hitch exactly as the keyboard animation started. Only
    /// KeyboardCollapsibleBar (the account-bar slot) observes it,
    /// so a keyboard flip re-renders that slot alone. Imperative
    /// reads of `KeyboardActivityCenter.shared.isVisible` in
    /// event handlers below are fine; they don't subscribe.

    /// Outcome of a shared-space feed, shown after the space sheet
    /// dismisses and the target account is in front.
    struct FeedNotice: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var stagedURL: URL?
        var stagedIsImage: Bool = false
    }

    /// Present a feed notice AFTER any sheet dismissal
    /// settles. performFeed closes the shared-spaces sheet
    /// and its synchronous error paths used to set feedNotice
    /// in the same turn: SwiftUI drops a confirmationDialog
    /// presented while a sheet is dismissing, so the failure
    /// was silent. 450ms covers the dismissal animation;
    /// generation-fenced so a newer notice supersedes.
    private func showFeedNotice(_ notice: FeedNotice) {
        feedNoticeGeneration += 1
        let generation = feedNoticeGeneration
        feedNoticeTask?.cancel()
        feedNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled,
                  generation == feedNoticeGeneration else {
                return
            }
            feedNotice = notice
        }
    }

    init(
        accountStore: AccountStore,
        webViewStore: WebViewStore,
        initialSnapshot: AccountListSnapshot? = nil
    ) {
        _accountStore = ObservedObject(wrappedValue: accountStore)
        _webViewStore = ObservedObject(wrappedValue: webViewStore)
        // Arm the skeleton before the first frame (56 P2-16):
        // onAppear arming could flash one dynamic frame. The
        // snapshot is read once by the App (F-04: this init
        // must not re-read it from disk on the main thread,
        // and must not touch the @MainActor stores).
        // Pending-open may retarget in handleAppear's
        // armColdSkeleton.
        _coldSkeletonAccountID = State(
            initialValue: initialSnapshot?.selectedAccountID
        )
        // Bounded (<=512KB) snapshot, designed for the
        // first frame: the skeleton below renders real
        // account tiles while AccountStore loads deferred.
        _coldSnapshot = State(initialValue: initialSnapshot)
    }

    private var selectedAccount: Account? {
        accountStore.selectedAccount
    }

    // P1-3: no selectedNavigationState shortcut here --
    // rendering reads go through NavigationStateStore
    // subviews; handlers read webViewStore imperatively.

    /// Light/dark always follows the system colour scheme.
    private var effectiveDark: Bool {
        systemColorScheme == .dark
    }

    var body: some View {
        // 1.5.7 (61): the sheet host is a full-size overlay
        // INSIDE the root view, not a 0x0 view in
        // .background outside it. Presenting from a degenerate
        // 0x0 frame made sheet open/close animate against the
        // chat page (overlap flicker) and left the sheet's
        // scroll edge / safe area miscomputed (settings text
        // ghosting under the bar).
        // The host itself is clear and hit-test-transparent, so
        // the page underneath keeps every touch.
        withDialogs(withSheets(withLifecycle(rootContent)))
            .overlay {
                ToolbarSheetHost(
                    state: sheetState,
                    accountStore: accountStore,
                    webViewStore: webViewStore,
                    taskBoard: taskBoard,
                    sharedSpaceStore: sharedSpaceStore,
                    workflowStore: workflowStore,
                    activatedIDs: activatedAccountIDs,
                    selectedAccount: selectedAccount,
                    onSelect: { selectAccount($0) },
                    onDelete: { deleteAccount($0) },
                    onOpenGroup: { group in
                        openGroupGeneration += 1
                        let generation = openGroupGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            guard generation == openGroupGeneration
                            else { return }
                            openedGroupID = group.id
                        }
                    },
                    onOpenThread: { account, url in
                        openThread(account: account, url: url)
                    },
                    onFeed: { spaceID, entryIDs, target in
                        performFeed(
                            spaceID: spaceID, entryIDs: entryIDs, target: target
                        )
                    }
                )
            }
            .background(
                Color(uiColor: .systemBackground)
                    .ignoresSafeArea()
            )
            // Login-state changes publish on the narrow
            // signal, not the store (1.5.8 (69)): this tiny
            // observer is the only ContentView-side
            // subscriber, so a cookie-probe result no longer
            // redraws the whole root tree. It only re-arms /
            // re-checks the A8 prompt; the prompt overlay
            // itself appears via loginPromptConfirmedID.
            .background {
                LoginStateObserverView(
                    signal: accountStore.loginStateSignal
                ) { states in
                    for (id, state) in states
                    where state == .loggedIn {
                        loginPromptDismissedIDs.remove(id)
                    }
                    scheduleLoginPromptConfirmation()
                }
            }
    }

    private var rootContent: some View {
        Group {
            if !accountStore.isLoaded {
                coldStartSkeleton
            } else if let loadFailure = accountStore.loadFailure {
                loadFailureView(message: loadFailure)
            } else if accountStore.accounts.isEmpty {
                emptyView
            } else {
                mainView
            }
        }
    }

    /// First frame while AccountStore loads deferred:
    /// snapshot account bar (taps queue the selection for
    /// when the real account lands) over the static
    /// skeleton. No toolbar/sheets/web view exist yet, so
    /// nothing can act on the placeholder state.
    private var coldStartSkeleton: some View {
        let entry = coldSnapshot?.entries.first {
            $0.id == coldSnapshot?.selectedAccountID
        } ?? coldSnapshot?.entries.first
        return VStack(spacing: 0) {
            if let coldSnapshot, !coldSnapshot.entries.isEmpty {
                ColdStartAccountBarView(
                    snapshot: coldSnapshot,
                    onSelect: { pendingColdSelectID = $0 }
                )
            }
            ColdSkeletonView(
                accountName: entry?.name ?? "MuseLauncher",
                avatarDisplayText: entry?.avatarDisplayText ?? "m",
                color: entry?.color ?? .accentColor,
                dark: effectiveDark,
                loadingText: accountStore.t("cold_start_loading")
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func withLifecycle<V: View>(_ view: V) -> some View {
        view
            .onAppear {
                // F-06: the root view appearing (first frame
                // committed) is the deferred-load trigger,
                // replacing AccountStore.init's 50ms timer
                // guess. Idempotent; the load itself runs on
                // the next main-queue turn.
                accountStore.beginInitialLoadIfNeeded()
                handleAppear()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: PendingAccountOpen.notification
                )
            ) { _ in
                // F-01: never destructively consume a pending
                // open before the store loads (accounts is
                // still the empty placeholder, so the target
                // lookup would drop it). handleAppear, re-run
                // by the isLoaded onChange below, consumes it
                // once real state exists.
                guard accountStore.isLoaded else { return }
                consumePendingAccountOpen()
            }
            // Deferred store load landed: run the one-time
            // appear work (pending open, skeleton arm, first
            // web view, workflow configure) now that real
            // state exists. handleAppear fences itself.
            .onChange(of: accountStore.isLoaded) { _, loaded in
                if loaded { handleAppear() }
            }
            // P1-3: navigation flips are observed by this
            // tiny background view, not ContentView itself.
            .background {
                NavigationStateObserverView(
                    store: webViewStore.navigationStore
                ) {
                    scheduleLoginPromptConfirmation()
                    updateColdSkeleton()
                }
            }
            // Blocked/terminated are set without a navigation
            // publish; watch them directly so the skeleton
            // yields to their overlay immediately.
            .onChange(of: webViewStore.loadBlockedReasons) { _, _ in
                updateColdSkeleton()
            }
            .onChange(of: webViewStore.terminatedAccountIDs) { _, _ in
                updateColdSkeleton()
            }
            // F-05: keyed on isLoaded so the sweep restarts
            // when the deferred load lands; a plain .task
            // started over the skeleton ran into
            // refreshLoginStates' isLoaded fence and never
            // retried, leaving login dots stale.
            .task(id: accountStore.isLoaded) {
                guard accountStore.isLoaded else { return }
                await refreshLoginStatesAfterFirstLoad()
            }
            .onChange(of: accountStore.selectedAccountID) { _, newID in
                // Pre-load selection flips are the deferred
                // load applying state; handleAppear (via
                // isLoaded) does the sync/ensure once.
                guard accountStore.isLoaded, didHandleAppear
                else { return }
                pageProbeBox.cancel(ifNot: newID)
                // A pending prewarm for the outgoing selection
                // must not start a page after the switch;
                // ensureActivatedWebViews re-arms for the new
                // selection below.
                prewarmTask?.cancel()
                prewarmTask = nil
                prewarmScheduledID = nil
                if let skeletonID = coldSkeletonAccountID,
                   newID != skeletonID {
                    dismissColdSkeleton()
                }
                if let newID {
                    activatedAccountIDs.insert(newID)
                }
                syncWebViewStore()
                ensureActivatedWebViews()
                scheduleLoginPromptConfirmation()
                if let newID {
                    // Defer the identity/avatar DOM scans past the
                    // switch + account-bar animation: running them
                    // in the same turn as the tap competed with the
                    // page swap for the main thread and the new
                    // page's JS. A rapid re-switch supersedes this
                    // probe (selection re-checked after the wait).
                    switchProbeTask?.cancel()
                    switchProbeTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        if !Task.isCancelled,
                           accountStore.selectedAccountID == newID,
                           scenePhase == .active {
                            probeIdentity(accountID: newID)
                        }
                    }
                }
            }
            .onChange(of: accountStore.accounts.map(\.id)) { _, _ in
                guard accountStore.isLoaded, didHandleAppear
                else { return }
                ensureActivatedWebViews()
                if let pendingColdSelectID,
                   let account = accountStore.accounts.first(
                       where: { $0.id == pendingColdSelectID }
                   ) {
                    self.pendingColdSelectID = nil
                    selectAccount(account)
                }
            }
            .onChange(of: effectiveDark) { _, _ in
                // Pre-load flips are the deferred load
                // applying state; handleAppear syncs once.
                if didHandleAppear { syncWebViewStore() }
            }
            .onChange(of: accountStore.autoApproveLevel) { _, _ in
                // Pre-load flips are the deferred load
                // applying state; handleAppear syncs once.
                if didHandleAppear { syncWebViewStore() }
            }
            .onChange(of: accountStore.taskBoardEnabled) { _, _ in
                // Pre-load flips are the deferred load
                // applying state; handleAppear syncs once.
                if didHandleAppear { syncWebViewStore() }
            }
            .onChange(of: accountStore.languageMode) { _, _ in
                // Pre-load flips are the deferred load
                // applying state; handleAppear syncs once.
                if didHandleAppear { syncWebViewStore() }
            }
            .onChange(of: scenePhase) { _, phase in
                // Keyboard state is owned by KeyboardActivityCenter:
                // it resets on resign/background (willHide is not
                // guaranteed there) and recalibrates here, so a
                // keyboard still up on return keeps the account bar
                // hidden even without a fresh willShow.
                if phase == .active {
                    KeyboardActivityCenter.shared
                        .recalibrateAfterForeground()
                    // Foreground again: the blob-write grace
                    // (if taken) has served its purpose.
                    webViewStore.endBackgroundGrace()
                }
                // Workflow scheduling pauses in the background and
                // resumes on return; nothing runs while frozen.
                workflowStore.setForeground(phase == .active)
                if phase == .background {
                    webViewStore.pauseAllMedia()
                    // Background convergence (1.5.8 (69)):
                    // probe/prewarm/login-confirm work is
                    // foreground-only; cancel it instead of
                    // letting sleeping tasks wake into a
                    // frozen process and fire DOM scans on
                    // return. Only a real background does this:
                    // a transient .inactive (Control Center,
                    // notification banner, app-switcher peek,
                    // system alert) must not cancel in-flight
                    // probes. On return the identity probe is
                    // re-armed below; prewarm is re-armed on the
                    // next selection.
                    pageProbeBox.cancel(ifNot: nil)
                    switchProbeTask?.cancel()
                    switchProbeTask = nil
                    switchRefreshTask?.cancel()
                    switchRefreshTask = nil
                    prewarmTask?.cancel()
                    prewarmTask = nil
                    prewarmScheduledID = nil
                    loginPromptTask?.cancel()
                    loginPromptTask = nil
                    // Drop the WebContent processes the user is
                    // not looking at (hidden Meta probe, prewarm
                    // pages) before iOS suspends us: they only
                    // raise the chance that jetsam reclaims the
                    // selected page or the app itself.
                    webViewStore.handleEnterBackground()
                }
                if phase == .active {
                    consumePendingAccountOpen()
                    consumePendingShare()
                }
                if phase == .active, accountStore.isLoaded,
                   let selectedID = accountStore.selectedAccountID {
                    // Re-warm the most likely next account
                    // shed on backgrounding (5s gate inside).
                    scheduleAdaptivePrewarm(selectedID: selectedID)
                    // Let the page recover first; probing immediately
                    // competes with WebContent restart after backgrounding.
                    // Owned by switchProbeTask so a switch or
                    // re-background cancels it (was unstructured).
                    switchProbeTask?.cancel()
                    switchProbeTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if !Task.isCancelled, scenePhase == .active,
                           accountStore.selectedAccountID == selectedID {
                            probeIdentity(accountID: selectedID)
                        }
                    }
                }
            }
            .task(id: accountStore.taskBoardEnabled) {
                await pollTaskBoard()
            }
    }

    @MainActor
    private func pollTaskBoard() async {

            // Foreground-only task-board polling. Single owner:
            // TaskBoardView does not poll (it refreshes once on
            // open), so accounts are probed once per cycle
            // whether or not the sheet is up.
            guard accountStore.taskBoardEnabled else { return }
            // P2-2: status changes push from the page
            // (debounced, change-only), so polling is a
            // fallback for transitions with no fetch
            // activity: 15s while anything runs/waits,
            // backing off to 30s then 45s idle.
            var idleCycles = 0
            while !Task.isCancelled {
                // Low Power Mode: floor the poll at 45s
                // even while tasks run.
                let interval: UInt64 =
                    ProcessInfo.processInfo.isLowPowerModeEnabled
                    ? 45_000_000_000
                    : (idleCycles >= 5
                        ? 45_000_000_000
                        : (idleCycles >= 2
                            ? 30_000_000_000 : 15_000_000_000))
                try? await Task.sleep(nanoseconds: interval)
                if accountStore.taskBoardEnabled, scenePhase == .active,
                   !KeyboardActivityCenter.shared.isBusyForPageWork {
                    await taskBoard.refresh(
                        accounts: accountStore.accounts,
                        activatedIDs: activatedAccountIDs,
                        webViewStore: webViewStore
                    )
                    let active: Bool = taskBoard.snapshots.values
                        .contains {
                            $0.status == .running
                                || $0.status == .waitingApproval
                        }
                    idleCycles = active ? 0 : idleCycles + 1
                }
            }
        
    }

    @MainActor
    private func refreshLoginStatesAfterFirstLoad() async {
            // F-05: entry fence (the .task(id:) above also
            // gates); refreshLoginStates itself refuses
            // pre-load, and a sweep that ran empty here was
            // never retried.
            guard accountStore.isLoaded else { return }
            // Let the first web view finish creating/loading before
            // touching per-account cookie stores for login dots.
            // 1.5.7 (55): a fixed 2s still landed mid-first-load
            // on slow networks, and the sweep reads every
            // account's cookie store; wait for the selected
            // page to finish (bounded ~12s) instead. Login
            // dots are cosmetic; the first page is not.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            var waited = 0
            while webViewStore.selectedNavigationState.isLoading,
                  waited < 10 {
                try? await Task.sleep(
                    nanoseconds: 1_000_000_000
                )
                waited += 1
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, accountStore.isLoaded
            else { return }
            accountStore.refreshLoginStates()
        
    }

    @MainActor
    private func handleAppear() {
            // Deferred load: onAppear may fire over the
            // skeleton before real state exists; the
            // isLoaded onChange re-invokes this. Once only.
            guard accountStore.isLoaded, !didHandleAppear
            else { return }
            didHandleAppear = true
            // B3/C4 rule lists compile on demand at first
            // web-view creation (makeWebView), not at
            // launch: domain lock is opt-in (default off)
            // and tracker blocking must not tax cold start
            // before the first page even exists.
            // C5: consume a pending App-Intent account open
            // BEFORE the first web view is created, so cold
            // start builds the requested account's page
            // instead of building the previously selected
            // account's page and then switching (two web
            // views, two loads, for one launch).
            if let pending = pendingAccountOpenTarget() {
                activatedAccountIDs.insert(pending.id)
                webViewStore.selectedAccountID = pending.id
                accountStore.selectAccount(id: pending.id)
            } else if let pendingColdSelectID,
                      let tapped = accountStore.accounts.first(
                          where: { $0.id == pendingColdSelectID }
                      ) {
                // Skeleton account-bar tap queued before the
                // store loaded: honour it as the selection.
                self.pendingColdSelectID = nil
                activatedAccountIDs.insert(tapped.id)
                webViewStore.selectedAccountID = tapped.id
                accountStore.selectAccount(id: tapped.id)
            } else if let selected = accountStore.selectedAccount {
                activatedAccountIDs.insert(selected.id)
            }
            // Arm the skeleton BEFORE the first web view
            // is created/mounted, so the first rendered
            // frame of the page area is the static first
            // screen, never a blank/half-laid-out dynamic
            // page. Selection (incl. pending open) is
            // already settled above.
            armColdSkeleton()
            syncWebViewStore()
            ensureActivatedWebViews()
            workflowStore.configure(
                accountStore: accountStore,
                webViewStore: webViewStore,
                onActivateAccounts: { ids in
                    for id in ids { activatedAccountIDs.insert(id) }
                    ensureActivatedWebViews()
                },
                onSelectAccount: { id in
                    activatedAccountIDs.insert(id)
                    // Sync the web-view store first so its
                    // selection side effects (stop old probe/
                    // auto-approve, publish nav state) target
                    // the new account before anything creates
                    // or loads its web view.
                    webViewStore.selectedAccountID = id
                    accountStore.selectAccount(id: id)
                    ensureActivatedWebViews()
                }
            )
            workflowStore.setForeground(scenePhase == .active)
            let store = accountStore
            let webStore = webViewStore
            let probeBox = pageProbeBox
            webViewStore.onPageFinished = { [weak store, weak webStore] accountID in
                store?.refreshLoginState(id: accountID)
                // Detect the registered email/phone for display,
                // then the assistant avatar -- serially, in one
                // task. They used to run as two parallel tasks
                // evaluating heavy DOM scans in the same page at
                // the same time, competing with each other (and
                // the keyboard) on page finish. Rate limiting
                // lives in WebViewStore.
                // Supersede any probe chain still running for
                // a previous page/account; a switch cancels
                // this one via pageProbeBox (P2-5).
                probeBox.task?.cancel()
                probeBox.generation += 1
                let probeGeneration = probeBox.generation
                probeBox.accountID = accountID
                probeBox.task = Task { @MainActor in
                    guard let store, let webStore else { return }
                    // 1.5.7 (60): let the page hydrate and its
                    // images land before the DOM scans below
                    // compete for the main thread / WebContent
                    // CPU -- on first load they ran at the exact
                    // moment the dynamic page was still painting
                    // its skeleton and avatars (真机录屏).
                    try? await Task.sleep(
                        nanoseconds: 700_000_000
                    )
                    guard !Task.isCancelled else { return }
                    // Prewarm (non-selected) pages do not
                    // probe: identity/avatar DOM scans run
                    // when the account is actually selected.
                    guard store.selectedAccountID == accountID
                    else { return }
                    await Self.probeAndApplyIdentity(
                        accountID: accountID, store: store, webStore: webStore
                    )
                    // Re-check after every await: the user may
                    // have switched (cancelling this task)
                    // while the identity scan was in flight;
                    // the avatar/quota scans must not then run
                    // on the now-hidden page.
                    guard !Task.isCancelled,
                          probeBox.generation == probeGeneration,
                          store.selectedAccountID == accountID
                    else { return }
                    await Self.probeAndApplyAvatar(
                        accountID: accountID, store: store, webStore: webStore
                    )
                    guard !Task.isCancelled,
                          probeBox.generation == probeGeneration
                    else { return }
                    // A3 quota probe, last and throttled: it
                    // is a DOM scan, so it runs only for the
                    // selected account, only when the cached
                    // quota is missing/stale (>15 min), never
                    // under the keyboard, and serially after
                    // the identity/avatar probes above.
                    // Group-chat picking reads this cache;
                    // accounts never opened keep unknown
                    // quota and fall back to round-robin.
                    guard !Task.isCancelled,
                          probeBox.generation == probeGeneration,
                          store.selectedAccountID == accountID,
                          !KeyboardActivityCenter.shared
                              .isBusyForPageWork,
                          let account = store.accounts.first(
                              where: { $0.id == accountID }
                          ),
                          let webView = webStore
                              .existingWebView(for: accountID)
                    else { return }
                    if let cached = AccountQuotaStore.shared
                        .quota(for: accountID),
                       Date().timeIntervalSince(cached.updatedAt)
                           < 900 {
                        return
                    }
                    try? await Task.sleep(
                        nanoseconds: 1_500_000_000
                    )
                    guard !Task.isCancelled,
                          probeBox.generation == probeGeneration,
                          store.selectedAccountID == accountID,
                          !KeyboardActivityCenter.shared
                              .isBusyForPageWork,
                          webStore.existingWebView(
                              for: accountID
                          ) === webView
                    else { return }
                    await AccountQuotaProbe.refresh(
                        account: account, webView: webView,
                        into: .shared
                    )
                }
            }
            checkUpdatesIfDue()
            // B6: consume a share-extension payload that
            // arrived before the UI existed. (The C5
            // pending account open was consumed above,
            // before the first web view was created.)
            consumePendingShare()
            // B1: load the snapshot + pre-decode avatars
            // off the first-frame path.
            Task { @MainActor in
                let snapshot = await Task.detached(
                    priority: .utility
                ) { ColdStartCache.load() }.value
                coldSnapshot = snapshot
                try? await Task.sleep(
                    nanoseconds: 1_200_000_000
                )
                // Wait for the first screen (66): avatar
                // decode is utility-priority but still CPU;
                // starting it mid-first-load competed with
                // the visible page. Bounded like the login
                // sweep; letter tiles cover the wait.
                var avatarWaited = 0
                while webViewStore.selectedNavigationState
                        .isLoading,
                      avatarWaited < 10 {
                    try? await Task.sleep(
                        nanoseconds: 1_000_000_000
                    )
                    avatarWaited += 1
                    if Task.isCancelled { return }
                }
                await AvatarPredecodeCache.shared.prewarm(
                    snapshot: snapshot
                )
                accountStore.noteAvatarPrewarmLanded()
            }
        
    }

    private func withSheets<V: View>(_ view: V) -> some View {
        view
            .sheet(isPresented: $showingCreateGroup) {
                WorkGroupEditView(store: accountStore, group: nil)
                    .opaqueSheetBackground()
            }
            .sheet(item: groupBinding) { group in
                WorkGroupDetailView(
                    store: accountStore,
                    webViewStore: webViewStore,
                    groupID: group.id,
                    activatedIDs: activatedAccountIDs,
                    onActivateMembers: { members in
                        for member in members {
                            activatedAccountIDs.insert(member.id)
                        }
                        ensureActivatedWebViews()
                    },
                    onSelectAccount: { selectAccount($0) },
                    onOpenThread: { account, url in openThread(account: account, url: url) }
                )
                .opaqueSheetBackground()
            }
            .sheet(item: feedShareBinding) { box in
                NavigationStack {
                    VStack(spacing: 16) {
                        Image(systemName: "doc")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text(box.url.lastPathComponent)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        ShareLink(item: box.url) {
                            Label(accountStore.t("space_share"), systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .prominentButton()
                        Spacer()
                    }
                    .padding()
                    .navigationTitle(accountStore.t("space_share"))
                    .navigationBarTitleDisplayMode(.inline)
                }
                .presentationDetents([.medium])
                .opaqueSheetBackground()
            }
            .sheet(isPresented: $showingAddAccount) {
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: nil)
                    .opaqueSheetBackground()
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: account)
                    .opaqueSheetBackground()
            }
    }

    private func withDialogs<V: View>(_ view: V) -> some View {
        view
            .confirmationDialog(
                accountStore.t("delete_account_title"),
                isPresented: Binding(
                    get: { deletingAccount != nil },
                    set: { if !$0 { deletingAccount = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(accountStore.t("delete"), role: .destructive) {
                    if let deletingAccount {
                        deleteAccount(deletingAccount)
                    }
                    deletingAccount = nil
                }
                Button(accountStore.t("cancel"), role: .cancel) {
                    deletingAccount = nil
                }
            } message: {
                Text(accountStore.t("delete_account_message"))
            }
            .alert(
                accountStore.t("settings"),
                isPresented: Binding(
                    get: {
                        accountStore.isLoaded
                            && accountStore.recoveryNotice != nil
                    },
                    set: { if !$0 { accountStore.recoveryNotice = nil } }
                )
            ) {
                if accountStore.backupRotationFrozen {
                    // Explicit unfreeze exit: only the user's
                    // confirmation that the current list is
                    // complete resumes backup rotation. Keeping
                    // it paused leaves the old backups untouched
                    // and the notice returns next launch.
                    Button(accountStore.t("backup_unfreeze_confirm")) {
                        accountStore
                            .acceptCurrentAccountsAndUnfreezeBackups()
                    }
                    Button(
                        accountStore.t("backup_keep_frozen"),
                        role: .cancel
                    ) {
                        accountStore.recoveryNotice = nil
                    }
                } else {
                    Button(accountStore.t("ok"), role: .cancel) {
                        accountStore.recoveryNotice = nil
                    }
                }
            } message: {
                Text(accountStore.recoveryNotice ?? "")
            }
            .confirmationDialog(
                feedNotice?.title ?? "",
                isPresented: Binding(
                    get: { feedNotice != nil },
                    set: { if !$0 { feedNotice = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let staged = feedNotice?.stagedURL {
                    Button(accountStore.t("space_share_file")) {
                        feedShareBox = FeedShareBox(url: staged)
                        feedNotice = nil
                    }
                    if feedNotice?.stagedIsImage == true {
                        Button(accountStore.t("space_copy_image")) {
                            // Staged files can be large; decode off
                            // the main thread instead of hitching
                            // the dialog dismissal on a full-size
                            // image load + pasteboard encode.
                            let path = staged.path
                            Task.detached(priority: .userInitiated) {
                                guard let image = UIImage(
                                    contentsOfFile: path
                                ) else { return }
                                await MainActor.run {
                                    LocalPasteboard.setImage(image)
                                }
                            }
                            feedNotice = nil
                        }
                    }
                }
                Button(accountStore.t("ok"), role: .cancel) {
                    feedNotice = nil
                }
            } message: {
                Text(feedNotice?.message ?? "")
            }
            .alert(
                accountStore.t("settings"),
                isPresented: Binding(
                    get: {
                        accountStore.isLoaded
                            && accountStore.saveError != nil
                    },
                    set: { if !$0 { accountStore.saveError = nil } }
                )
            ) {
                Button(accountStore.t("ok"), role: .cancel) {
                    accountStore.saveError = nil
                }
            } message: {
                Text(accountStore.saveError ?? "")
            }
            .modifier(WorkflowSaveErrorAlert(
                workflowStore: workflowStore, accountStore: accountStore
            ))
    }

    private var groupBinding: Binding<WorkGroup?> {
        Binding(
            get: {
                openedGroupID.flatMap { id in
                    accountStore.workGroups.first { $0.id == id }
                }
            },
            set: {
                openGroupGeneration += 1
                openedGroupID = $0?.id
            }
        )
    }

    // MARK: - Main layout

    private var mainView: some View {
        VStack(spacing: 0) {
            toolbar
            WorkflowBannerView(
                workflowStore: workflowStore,
                accountStore: accountStore,
                onOpen: { sheetState.showingWorkflows = true }
            )
            ExternalBarHost(
                store: webViewStore.navigationStore,
                accountStore: accountStore,
                onBack: { goBack() },
                onReturn: { returnToClaude() },
                onOpenInSafari: { openInSafari() }
            )
            Divider()
            // Keyboard safe area is not ignored: avoidance
            // keeps the page composer above the keyboard; hiding
            // the account bar reclaims its height instead.
            webViewArea
            // The account bar stays resident in the view tree while
            // the keyboard is up: conditionally removing it destroyed
            // the ScrollView's offset and rebuilt the whole bar on
            // every keyboard show/hide. KeyboardCollapsibleBar
            // collapses its slot height instead, animated with the
            // keyboard notification's own duration/curve and scoped
            // to that slot alone (never an animation on this whole
            // VStack): the bar shrinking 76→0 while the keyboard
            // safe area grows keeps the net bottom inset monotonic,
            // so the composer tracks the keyboard in one motion
            // instead of jumping down by the bar height and then
            // riding back up.
            KeyboardCollapsibleBar(height: Self.accountBarHeight) {
                accountBar
            }
        }
    }

    /// Account-bar height: 48pt items + 6pt inner vertical
    /// padding x2 + 6pt outer vertical padding x2 (see
    /// `accountBar`). 1.5.7 (61): items 52->48 so the capsule
    /// rhythm matches the toolbar row (48pt, 36pt circles,
    /// 6pt spacing; 62: toolbar inset 15.5pt so its first
    /// circle edge aligns this bar's first capsule edge).
    private static let accountBarHeight: CGFloat = 72

    /// Top toolbar: ONE row, everything visible, no scrolling
    /// strip. 1.5.7 (60): the old layout fixed back/forward/
    /// reload on the left and hid the rest in a horizontal
    /// ScrollView whose next button peeked in half-cut at the
    /// trailing edge -- on iPhone 15 (393pt) the rightmost icon
    /// read as truncated (真机录屏). Buttons are now a
    /// deterministic 36pt circle (see SurfaceStyle), the two
    /// least-used actions (manual continue, open in Safari)
    /// moved into the tools menu, and the maximum row --
    /// back/forward/reload + task board + workflows + spaces +
    /// accounts + tools + settings = 9 buttons -- fits 393pt
    /// whole. No scroll view, no edge-fade overlay, nothing
    /// half-cut.
    ///
    /// 1.5.7 (61): buttons are equal flexible cells across
    /// the full row (36pt circle centred in a ~41pt cell at
    /// 393pt with 12pt insets, cell = hit area), instead of
    /// fixed 36pt buttons packed left with 5pt spacing, 8pt
    /// insets and a trailing Spacer. The old row read crowded
    /// and its first button sat 12pt left of the account
    /// bar's first capsule; now both bars share the 12pt
    /// horizontal inset, 48pt row height and 6pt rhythm, and
    /// fewer buttons (task board / spaces off) spread evenly
    /// instead of bunching at the leading edge.
    private var toolbar: some View {
        // Group-wrapped segments (68 audit P3): keeps the
        // HStack's child tuple small so type-checking this
        // body keeps headroom instead of nearing the limit.
        HStack(spacing: 0) {
          Group {
            Button(action: goBack) {
                toolbarIcon("chevron.left")
            }
            // Never disabled: an in-page message menu/dialog
            // has no WK history entry, so canGoBack is false
            // exactly when back is needed to close it.
            .toolbarIconButton()
            .accessibilityLabel(accountStore.t("back"))

            ForwardToolbarButton(
                store: webViewStore.navigationStore,
                label: accountStore.t("forward"),
                action: goForward
            )

            Button(action: reload) {
                toolbarIcon("arrow.clockwise")
            }
            .toolbarIconButton()
            .accessibilityLabel(accountStore.t("reload"))

            Divider()
                .frame(height: 24)
          }
          Group {
            if accountStore.taskBoardEnabled {
                Button {
                    sheetState.showingTaskBoard = true
                } label: {
                    toolbarIcon("list.bullet.rectangle")
                        .overlay(alignment: .topTrailing) {
                            TaskBoardBadgeView(taskBoard: taskBoard)
                        }
                }
                .toolbarIconButton()
                .accessibilityLabel(accountStore.t("task_board"))
            }

            Button {
                sheetState.showingWorkflows = true
            } label: {
                toolbarIcon("arrow.triangle.branch")
                    .overlay(alignment: .topTrailing) {
                        WorkflowBadgeView(workflowStore: workflowStore)
                    }
            }
            .toolbarIconButton()
            .accessibilityLabel(accountStore.t("workflows"))

            if sharedSpaceStore.isEnabled {
                Button {
                    sheetState.showingSharedSpaces = true
                } label: {
                    toolbarIcon("folder")
                }
                .toolbarIconButton()
                .accessibilityLabel(accountStore.t("shared_spaces"))
            }

            Button {
                sheetState.showingAccountList = true
            } label: {
                toolbarIcon("person.2")
            }
            .toolbarIconButton()
            .accessibilityLabel(accountStore.t("account_list"))

          }
          Group {
            // Tools menu: find/bookmarks/drafts plus (60) manual
            // continue and open-in-Safari, moved off the row so
            // the row fits whole. Sheets build only when opened.
            Menu {
                if accountStore.accounts.count >= 2 {
                    Button {
                        sheetState.showingManualContinue = true
                    } label: {
                        Label(
                            accountStore.t("manual_continue"),
                            systemImage: "arrowshape.turn.up.right"
                        )
                    }
                }
                Button {
                    if let selectedAccount,
                       let webView = webViewStore
                           .existingWebView(
                               for: selectedAccount.id
                           ) {
                        FindInPage.present(on: webView)
                    }
                } label: {
                    Label(
                        accountStore.t(
                            "feature_find_in_page"
                        ),
                        systemImage: "magnifyingglass"
                    )
                }
                Button {
                    sheetState.showingBookmarks = true
                } label: {
                    Label(
                        accountStore.t(
                            "fd_bookmarks_title"
                        ),
                        systemImage: "bookmark"
                    )
                }
                Button {
                    sheetState.showingDrafts = true
                } label: {
                    Label(
                        accountStore.t("fd_drafts_title"),
                        systemImage: "note.text"
                    )
                }
                Button(action: openInSafari) {
                    Label(
                        accountStore.t("open_in_safari"),
                        systemImage: "safari"
                    )
                }
            } label: {
                // Menu does not reliably take a custom
                // ButtonStyle, so the label carries the same
                // fixed 36pt circle the buttons get from
                // toolbarIconButton().
                toolbarIcon("ellipsis")
                    .frame(width: 36, height: 36)
                    .background(
                        Color(uiColor: .secondarySystemFill),
                        in: Circle()
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(
                accountStore.t("feature_tools")
            )

            Button {
                sheetState.showingSettings = true
            } label: {
                toolbarIcon("gearshape")
                    .overlay(alignment: .topTrailing) {
                        if accountStore.updateInfo != nil {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                                .offset(x: 6, y: -6)
                        }
                    }
            }
            .toolbarIconButton()
            .accessibilityLabel(accountStore.t("settings"))
          }
        }
        .font(.body)
        // 1.5.7 (62): 15.5pt (was 12) so the first/last 36pt
        // circle's edge lines up with the account bar's first
        // capsule edge (12 outer + 6 inner = 18pt; at 9
        // buttons the centred circle sat ~3.5pt inside it).
        .padding(.horizontal, 15.5)
        .frame(height: 48)
        .background(LegacySurface.fill)
        .overlay(alignment: .bottom) {
            NavigationProgressBar(model: webViewStore.progressModel)
        }
    }

    /// Fixed-size toolbar glyph inside the 36pt circle.
    private func toolbarIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .frame(width: 18, height: 18)
    }

    private var webViewArea: some View {
        // Body must stay side-effect free: web views are created from
        // onAppear/onChange (ensureActivatedWebViews), never here.
        // Creating a WKWebView + KVO observers during a SwiftUI update
        // pass risks state mutation mid-update and re-entrant layout.
        //
        // Only the SELECTED account's web view is in the view
        // tree. Non-selected live web views stay owned by
        // WebViewStore (page state, JS probes and workflow reads
        // keep working off-tree) but are not mounted: mounting
        // every activated page at opacity 0 made SwiftUI lay out
        // and composite each one on every resize -- including
        // every frame of the keyboard animation -- and kept
        // their renderers competing with the visible page.
        // Switching accounts mounts the newly selected instance
        // (identity follows the WKWebView, see below) and
        // dismantles the outgoing one, which resigns its text
        // input and pauses media in BrowserWebView.unhost.
        ZStack {
            if let account = selectedAccount {
                if let webView = webViewStore.existingWebView(
                    for: account.id
                ) {
                    BrowserWebView(webView: webView, isActive: true)
                        // Identity follows the WKWebView instance:
                        // a rebuild (blocked retry, eviction)
                        // must remount the representable
                        // so the replacement enters the view tree
                        // instead of the detached old page staying
                        // on screen. The container in
                        // BrowserWebView also swaps subviews on
                        // instance change, covering address reuse
                        // after the old instance deallocates.
                        .id(ObjectIdentifier(webView))
                } else {
                    ProgressView()
                }
                // 1.5.7 (55): static skeleton over the first
                // dynamic page while it loads in the
                // background; error/blocked overlays below
                // still render above it.
                if coldSkeletonAccountID == account.id {
                    ColdSkeletonView(
                        accountName: account.displayName,
                        avatarDisplayText: account.avatarDisplayText,
                        color: account.color,
                        dark: effectiveDark,
                        loadingText: accountStore.t(
                            "cold_start_loading"
                        )
                    )
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                // P1-2: last-frame snapshot while the live
                // page (re)loads; hit-test transparent and
                // gone the moment the page commits.
                LastFrameSnapshotView(
                    store: webViewStore.navigationStore,
                    accountID: account.id
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            PageOverlayHost(
                store: webViewStore.navigationStore,
                accountStore: accountStore,
                account: selectedAccount,
                blockedReason: selectedAccount.flatMap {
                    webViewStore.loadBlockedReasons[$0.id]
                },
                isTerminated: selectedAccount.map {
                    webViewStore.terminatedAccountIDs
                        .contains($0.id)
                } ?? false,
                loginPromptConfirmedID: loginPromptConfirmedID,
                loginPromptDismissedIDs: loginPromptDismissedIDs,
                onRebuild: { account in
                    _ = webViewStore.rebuildWebView(for: account)
                },
                onRecover: { account in
                    webViewStore.recoverWebView(for: account)
                },
                onLoginContinue: { account in
                    loginPromptDismissedIDs.insert(account.id)
                    loginPromptConfirmedID = nil
                    webViewStore.load(
                        accountID: account.id,
                        url: WebViewStore.homeURL
                    )
                },
                onLoginDismiss: { account in
                    loginPromptDismissedIDs.insert(account.id)
                    loginPromptConfirmedID = nil
                }
            )
        }
    }

    /// Auth-flow pages where the A8 prompt must not cover the
    /// sign-in form underneath.
    static func isAuthPage(_ url: URL?) -> Bool {
        guard let url else { return false }
        let segments = url.path.lowercased()
            .split(separator: "/").map(String.init)
        let auth: Set<String> = [
            "login", "logout", "signin", "sign-in", "signup",
            "sign-up", "auth", "oauth", "oauth2", "callback", "sso"
        ]
        return segments.contains { auth.contains($0) }
            || !(url.host.map { URLPolicy.isMuseHost($0) } ?? false)
    }

    /// Floating account bar. Each item is a capsule with the
    /// avatar centred inside it: unselected items show only the
    /// circular avatar, the selected item expands to avatar +
    /// display name (email) inside the same capsule. The pill
    /// is per-capsule (no shared-geometry morph -- see
    /// SurfaceStyle.selectionPill for the ghosting it caused).
    /// Nothing hangs below the capsule, so names are never
    /// clipped by it.
    private var accountBar: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                // Lazy: only on-screen capsules are built, so a
                // long account list no longer constructs every
                // avatar button up front. IDs are unchanged,
                // so scrollTo(selected) and the resident bar's
                // preserved offset (KeyboardCollapsibleBar never
                // removes this content) behave as before.
                LazyHStack(spacing: 6) {
                    ForEach(accountStore.workGroups) { group in
                        groupButton(for: group)
                            .id("group-\(group.id.uuidString)")
                    }
                    ForEach(accountStore.ungroupedAccounts) { account in
                        accountButton(for: account)
                            .id("account-\(account.id.uuidString)")
                    }
                    addAccountMenu
                        .id("add-account")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .onChange(of: accountStore.selectedAccountID) { _, newID in
                guard let newID else { return }
                // Grouped accounts have no account-<id> capsule
                // in the bar (only their group capsule), so
                // scroll to the group; ungrouped accounts keep
                // their own capsule ID.
                let targetID = accountStore.group(forAccountID: newID)
                    .map { "group-\($0.id.uuidString)" }
                    ?? "account-\(newID.uuidString)"
                // No spring on scrollTo: a springy scroll
                // fighting the selection-pill morph dropped
                // frames on iOS 17. A short ease lands the
                // same place deterministically.
                //
                // While the keyboard is up the bar is collapsed
                // and invisible, so re-centre instantly instead:
                // an animated scrollTo there burned frames
                // nobody could see, and the old extra scrollTo
                // on keyboard-hide then animated the bar's
                // content offset in lockstep with the keyboard
                // dismissal — a second animation competing with
                // it. Instant re-centring here makes that
                // hide-time scroll unnecessary: the resident
                // bar's offset already points at the selected
                // account when it reappears.
                if KeyboardActivityCenter.shared.isVisible {
                    scroller.scrollTo(targetID, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        scroller.scrollTo(targetID, anchor: .center)
                    }
                }
            }
        }
        .clipShape(Capsule())
        .surfaceCapsule()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // No whole-bar .animation(value: selectedAccountID): it
        // put every capsule in the animation transaction on
        // each switch. The ease hangs off each capsule's own
        // selected flag in groupButton/accountButton, so only
        // the two capsules whose flag flips animate; the
        // scrollTo ease above still moves with them.
    }

    private var addAccountMenu: some View {
        Menu {
            Button {
                showingAddAccount = true
            } label: {
                Label(accountStore.t("add_account"), systemImage: "person.badge.plus")
            }
            Button {
                showingCreateGroup = true
            } label: {
                Label(accountStore.t("group_create"), systemImage: "person.2")
            }
            .disabled(accountStore.accounts.count < 2)
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(
                        Color.secondary.opacity(0.55),
                        style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                    )
                    .frame(width: 40, height: 40)
                Image(systemName: "plus")
                    .font(.headline)
                    .foregroundColor(.secondary)
            }
            .frame(width: 48, height: 48)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accountStore.t("add_account"))
    }

    private func groupButton(for group: WorkGroup) -> some View {
        let containsSelected = group.memberIDs.contains(
            accountStore.selectedAccountID ?? UUID()
        )
        return Button {
            openGroupGeneration += 1
            openedGroupID = group.id
        } label: {
            HStack(spacing: containsSelected ? 8 : 0) {
                WorkGroupAvatarView(group: group, size: 40, circular: true)
                if containsSelected {
                    Text(group.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 180, alignment: .leading)
                        .transition(.opacity)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, containsSelected ? 14 : 4)
            .frame(height: 48)
            // 1.5.7 (61): clip to the capsule while its width
            // animates. Unclipped, the inserted name text kept
            // its full width during the 0.18s expansion and
            // painted over the neighbouring capsule -- the
            // switch-instant ghost image.
            .clipShape(Capsule())
            .contentShape(Capsule())
            .selectionPill(
                isSelected: containsSelected,
                tint: Color(hex: group.colorHex)
            )
        }
        // Per-capsule ease (was whole-bar): only the capsules
        // whose selected flag flips enter the transaction, which
        // is exactly the pill morph + label expansion pair.
        .animation(.easeInOut(duration: 0.18), value: containsSelected)
        .buttonStyle(.plain)
        .accessibilityLabel(group.name)
        .contextMenu {
            ForEach(accountStore.members(of: group)) { account in
                Button {
                    selectAccount(account)
                } label: {
                    Label(account.displayName, systemImage: "person")
                }
            }
        }
    }

    private func accountButton(for account: Account) -> some View {
        let isSelected = account.id == accountStore.selectedAccountID
        return Button {
            selectAccount(account)
        } label: {
            HStack(spacing: isSelected ? 8 : 0) {
                AccountAvatarView(
                    store: accountStore, account: account,
                    size: 40, circular: true
                )
                if isSelected {
                    Text(account.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 220, alignment: .leading)
                        .transition(.opacity)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, isSelected ? 14 : 4)
            .frame(height: 48)
            .clipShape(Capsule())
            .contentShape(Capsule())
            .selectionPill(
                isSelected: isSelected,
                tint: account.color
            )
        }
        .animation(.easeInOut(duration: 0.18), value: isSelected)
        .buttonStyle(.plain)
        .accessibilityLabel(account.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            if sharedSpaceStore.isEnabled {
                Button {
                    sheetState.showingSharedSpaces = true
                } label: {
                    Label(accountStore.t("shared_spaces"), systemImage: "folder")
                }
            }
            Button {
                editingAccount = account
            } label: {
                Label(accountStore.t("edit_account"), systemImage: "pencil")
            }
            Button(role: .destructive) {
                deletingAccount = account
            } label: {
                Label(accountStore.t("delete_account"), systemImage: "trash")
            }
        }
    }

    // MARK: - Empty / failure states

    private var emptyView: some View {
        VStack(spacing: 18) {
            // B1 fallback: a snapshot with accounts while the
            // store is empty (e.g. first frame after an
            // interrupted migration) still shows who was here;
            // tapping queues the selection for when the account
            // appears. Normally unreachable: the store loads
            // synchronously and the snapshot is refreshed on
            // every commit, including delete-all.
            if let coldSnapshot, !coldSnapshot.entries.isEmpty {
                ColdStartAccountBarView(
                    snapshot: coldSnapshot,
                    onSelect: { pendingColdSelectID = $0 }
                )
            }
            Image(systemName: "person.2.slash")
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            Text(accountStore.t("empty_title"))
                .font(.title3.weight(.semibold))
            Text(accountStore.t("empty_message"))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                showingAddAccount = true
            } label: {
                Label(accountStore.t("add_account"), systemImage: "plus")
                    .frame(maxWidth: 280)
            }
            .prominentButton()
            CredentialActionsView(store: accountStore, showExport: false) { created in
                if let first = created.first {
                    activatedAccountIDs.insert(first.id)
                }
            }
            Button {
                sheetState.showingSettings = true
            } label: {
                Label(accountStore.t("settings"), systemImage: "gearshape")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func loadFailureView(message: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundColor(.orange)
            Text(accountStore.t("load_failed_title"))
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button(role: .destructive) {
                accountStore.startFreshAfterCorruption()
            } label: {
                Text(accountStore.t("start_fresh"))
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    // MARK: - Actions

    private func syncWebViewStore() {
        webViewStore.themeDark = effectiveDark
        webViewStore.autoApproveLevel = accountStore.autoApproveLevel
        // Visible account (selectedAccount falls back to the
        // first account), so published navigation state and
        // probe/auto-approve targeting match what is on screen.
        webViewStore.selectedAccountID = accountStore.selectedAccount?.id
        webViewStore.taskBoardEnabled = accountStore.taskBoardEnabled
        webViewStore.languageMode = accountStore.languageMode
        // P2-2: probe status pushes land in the task board;
        // polling below is only the low-frequency fallback.
        let board = taskBoard
        let accounts = accountStore
        webViewStore.onTaskBoardEvent = { accountID, json in
            // F-11: a push already queued in WebKit (or from
            // a probe whose stop was deferred for the
            // keyboard) can land after the board is switched
            // off; it must not write snapshots/history for a
            // feature the user disabled.
            guard accounts.taskBoardEnabled,
                  let account = accounts.accounts.first(
                where: { $0.id == accountID }
            ) else { return }
            board.ingestPushed(
                accountID: accountID,
                accountName: account.displayName,
                json: json
            )
        }
    }

    private func openThread(account: Account, url: URL?) {
        selectAccount(account)
        if let url {
            webViewStore.load(accountID: account.id, url: url)
        }
    }


    // MARK: - Cold-start skeleton (1.5.7 (55))

    /// Arm the skeleton for the account cold start is opening.
    /// Once per process: a later onAppear (sheet, foreground)
    /// never re-covers a page the user is already reading.
    private func armColdSkeleton() {
        guard coldSkeletonArmed else { return }
        coldSkeletonArmed = false
        // Init may have pre-armed for the stored selection; a
        // pending-open switch retargets below.
        guard let account = selectedAccount,
              webViewStore.loadBlockedReasons[account.id] == nil
        else { return }
        // Page already finished before first frame (restored
        // state): nothing to cover.
        let state = webViewStore.selectedNavigationState
        if state.currentURL != nil, state.hasCommitted,
           state.loadError == nil {
            return
        }
        coldSkeletonAccountID = account.id
        // Hard timeout: a page that never finishes (hung
        // WebContent, captive portal) must reveal itself --
        // and its own error UI -- instead of hiding behind
        // the skeleton forever.
        coldSkeletonTimeoutTask?.cancel()
        coldSkeletonTimeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            dismissColdSkeleton()
        }
    }

    /// Re-evaluate the skeleton on navigation-state flips.
    /// Ready = first commit (68 audit P1-7): didCommit +
    /// a short settle, NOT didFinish -- subresources keep
    /// isLoading up long after the page first paints, and
    /// waiting for finish hid a usable page behind the
    /// skeleton. The settle lets first layout land before
    /// the fade instead of revealing mid-hydration shift.
    private func updateColdSkeleton() {
        guard let skeletonID = coldSkeletonAccountID,
              selectedAccount?.id == skeletonID else { return }
        let state = webViewStore.selectedNavigationState
        if state.loadError != nil
            || webViewStore.loadBlockedReasons[skeletonID] != nil
            || webViewStore.terminatedAccountIDs
                .contains(skeletonID) {
            dismissColdSkeleton()
            return
        }
        guard state.currentURL != nil, state.hasCommitted else {
            return
        }
        // Settle is a SEPARATE task from the 3.5s hard
        // timeout: cancelling the timeout here would let a
        // redirect/SPA re-load that then hangs keep the
        // skeleton forever.
        coldSkeletonSettleTask?.cancel()
        coldSkeletonSettleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled,
                  coldSkeletonAccountID == skeletonID,
                  selectedAccount?.id == skeletonID,
                  webViewStore.selectedNavigationState
                      .hasCommitted
            else { return }
            dismissColdSkeleton()
        }
    }

    private func dismissColdSkeleton() {
        coldSkeletonTimeoutTask?.cancel()
        coldSkeletonTimeoutTask = nil
        coldSkeletonSettleTask?.cancel()
        coldSkeletonSettleTask = nil
        guard coldSkeletonAccountID != nil else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            coldSkeletonAccountID = nil
        }
    }

    /// Creates the selected account's web view outside of body
    /// evaluation. Creation publishes navigation state, which must not
    /// happen during a SwiftUI update pass.
    private func ensureActivatedWebViews() {
        // Only the selected account is created/rebuilt here.
        // Creating every activated account defeated the live
        // web-view cap (evicted accounts were recreated, evicting
        // another, on every call) and polluted LRU order via
        // touch(). Non-selected accounts keep any existing web
        // view; webView(for:) returns it as-is on selection.
        guard let selectedAccount else { return }
        // Dedupe (56 P1-7): onChange(selected)+onChange(ids)+
        // onAppear fire ensure in the same switch turn; a
        // live page for the same selection needs no re-touch.
        if lastEnsuredAccountID != selectedAccount.id
            || webViewStore.existingWebView(
                for: selectedAccount.id
            ) == nil {
            lastEnsuredAccountID = selectedAccount.id
            _ = webViewStore.webView(for: selectedAccount)
        }
        scheduleAdaptivePrewarm(selectedID: selectedAccount.id)
    }

    /// Adaptive account-switch prewarm (innovation): after the
    /// selected page is up, warm the single most likely next
    /// account (recent use, see WebViewStore.prewarmCandidates)
    /// in the spare live slot
    /// so switching to it is instant. Delayed and re-checked
    /// (selection unchanged, foreground, keyboard idle) so it
    /// never competes with the switch animation or typing;
    /// Low Power Mode / single-slot devices prewarm nothing.
    private func scheduleAdaptivePrewarm(selectedID: UUID) {
        // ensureActivatedWebViews runs on many UI events; one
        // pending prewarm per selection is enough.
        guard prewarmScheduledID != selectedID else { return }
        prewarmTask?.cancel()
        prewarmScheduledID = selectedID
        let store = accountStore
        let webStore = webViewStore
        prewarmTask = Task { @MainActor in
            // Prewarm gate (68 audit P2): at least 5s after
            // selection before any second WebContent starts.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            // 1.5.7 (55) prewarm review: never start the
            // second WebContent process while the selected
            // (cold-start) page is still loading -- on a slow
            // first load the old fixed 2.5s delay landed
            // mid-navigation and the two pages competed for
            // CPU/network exactly when the visible one needed
            // both. Wait for finish, bounded at ~12s.
            var waited = 0
            while webStore.selectedNavigationState.isLoading,
                  waited < 12 {
                try? await Task.sleep(
                    nanoseconds: 1_000_000_000
                )
                waited += 1
                guard !Task.isCancelled,
                      store.selectedAccountID == selectedID
                else { break }
            }
            // Timed out with the selected page still loading
            // (66): abandon this round instead of starting
            // the second WebContent process against a slow
            // first load -- exactly the competition the wait
            // exists to avoid. The next selection re-arms.
            guard !webStore.selectedNavigationState.isLoading
            else {
                if prewarmScheduledID == selectedID {
                    prewarmScheduledID = nil
                }
                return
            }
            // Remaining prewarm gates (68 audit P2): no
            // interaction (no sheet, keyboard idle and quiet
            // for 5s), thermal nominal/fair only, and not on
            // a constrained (Low Data Mode) path.
            let thermal = ProcessInfo.processInfo.thermalState
            guard !Task.isCancelled,
                  store.selectedAccountID == selectedID,
                  scenePhase == .active,
                  !sheetState.anySheetShowing,
                  !KeyboardActivityCenter.shared.isBusyForPageWork,
                  Date().timeIntervalSince(
                      KeyboardActivityCenter.shared.lastChangeAt
                  ) >= 5,
                  thermal == .nominal || thermal == .fair,
                  !(await ColdStartPreconnect.isConstrainedPath())
            else {
                if prewarmScheduledID == selectedID {
                    prewarmScheduledID = nil
                }
                return
            }
            // Non-streaming gate: a reply generating on the
            // selected page owns the CPU/network. Lightweight
            // status only (68 audit P2-1): the full workflow
            // snapshot scanned up to 2000 message candidates
            // and read ~160k chars of message/code text just
            // to answer this, on the page the user is using.
            let replyStatus = await selectedPageReplyStatus(
                accountID: selectedID
            )
            if replyStatus == "running"
                || replyStatus == "waitingApproval" {
                if prewarmScheduledID == selectedID {
                    prewarmScheduledID = nil
                }
                return
            }
            guard !Task.isCancelled,
                  store.selectedAccountID == selectedID,
                  scenePhase == .active,
                  !sheetState.anySheetShowing,
                  !KeyboardActivityCenter.shared.isBusyForPageWork,
                  let candidate = webStore.prewarmCandidates(
                      accounts: store.accounts
                  ).first,
                  store.accounts.contains(where: {
                      $0.id == candidate.id
                  })
            else {
                if prewarmScheduledID == selectedID {
                    prewarmScheduledID = nil
                }
                return
            }
            activatedAccountIDs.insert(candidate.id)
            _ = webStore.webView(for: candidate, recordUse: false)
            if prewarmScheduledID == selectedID {
                prewarmScheduledID = nil
            }
        }
    }

    /// A8 prompt confirmation (debounce): a cached loggedOut
    /// alone never shows the prompt. On selection / login-state
    /// / navigation changes this re-probes the selected
    /// account's cookies and, only if it is STILL selected,
    /// still loggedOut, not loading and not on an auth page
    /// after the delay, confirms the prompt for that account
    /// id. Any switch or state correction cancels/replaces the
    /// pending confirmation, so results are bound to the
    /// account they were probed for.
    private func scheduleLoginPromptConfirmation() {
        loginPromptTask?.cancel()
        loginPromptTask = nil
        guard let account = selectedAccount,
              accountStore.loginStates[account.id] == .loggedOut,
              !loginPromptDismissedIDs.contains(account.id),
              !webViewStore.selectedNavigationState.isLoading,
              !Self.isAuthPage(
                  webViewStore.selectedNavigationState.currentURL
              ) else {
            // Clear a confirmation that no longer applies:
            // another account is selected, or this one signed
            // in / was dismissed (a future sign-out must go
            // through confirmation again). Loading/auth-page
            // transients keep it, so returning home does not
            // re-delay a prompt already confirmed.
            if let confirmed = loginPromptConfirmedID,
               confirmed != selectedAccount?.id
                || accountStore.loginStates[confirmed] != .loggedOut
                || loginPromptDismissedIDs.contains(confirmed) {
                loginPromptConfirmedID = nil
            }
            return
        }
        if loginPromptConfirmedID == account.id { return }
        let accountID = account.id
        // Fresh cookie probe first: pending-cookie apply or a
        // just-finished page load may already have restored
        // the session behind the cached loggedOut.
        loginPromptTask = Task { @MainActor in
            // Wait for the fresh probe itself, not a guessed
            // fixed delay (56 P2-15), then a short settle.
            _ = await accountStore.refreshLoginStateAwait(
                id: accountID
            )
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled,
                  selectedAccount?.id == accountID,
                  accountStore.loginStates[accountID] == .loggedOut,
                  !loginPromptDismissedIDs.contains(accountID),
                  !webViewStore.selectedNavigationState.isLoading,
                  !Self.isAuthPage(
                      webViewStore.selectedNavigationState.currentURL
                  ) else { return }
            loginPromptConfirmedID = accountID
        }
    }

    /// Identity detection trigger shared by page-finish, account
    /// switch and return-to-foreground. Rate limiting lives in
    /// WebViewStore; a detected identity is applied and persisted
    /// by the store.
    private func probeIdentity(accountID: UUID) {
        let store = accountStore
        let webStore = webViewStore
        let probeBox = pageProbeBox
        // Serial, not parallel: identity and avatar probes both
        // run heavy DOM scans in the same page (see onPageFinished).
        // Registered in the same box as the page-finish chain
        // so a switch cancels/supersedes it (P2-5).
        probeBox.task?.cancel()
        probeBox.generation += 1
        let probeGeneration = probeBox.generation
        probeBox.accountID = accountID
        probeBox.task = Task { @MainActor in
            await Self.probeAndApplyIdentity(
                accountID: accountID, store: store, webStore: webStore
            )
            guard !Task.isCancelled,
                  probeBox.generation == probeGeneration,
                  store.selectedAccountID == accountID
            else { return }
            await Self.probeAndApplyAvatar(
                accountID: accountID, store: store, webStore: webStore
            )
        }
    }

    /// Status-only page script for the prewarm gate: asks the
    /// already-installed task probe for its status and returns
    /// just that string -- no message text, no code scan, no
    /// composer walk crosses the bridge. Null when the probe
    /// is not installed yet.
    private static let workflowStatusScript = """
    (function () {
      try {
        // Lightweight status-only read (800 ms cached
        // in-page); the full snapshot is only a fallback
        // for a probe installed by an older script.
        if (typeof window.__mlTaskProbeStatus === "function") {
          var s = window.__mlTaskProbeStatus();
          return s ? String(s) : "unknown";
        }
        if (typeof window.__mlTaskProbeSnapshot === "function") {
          var probe = JSON.parse(window.__mlTaskProbeSnapshot());
          return probe && probe.status
            ? String(probe.status) : "unknown";
        }
      } catch (e) {}
      return null;
    })();
    """

    /// Reply status ("running" / "waitingApproval" / "idle" /
    /// "unknown") of the selected page, or nil when it cannot
    /// be read (no live page, non-Muse host, JS failure) --
    /// the same proceed-anyway signal the old full-snapshot
    /// gate had for nil/invalid snapshots. Installs the task
    /// probe once if missing, exactly as workflowSnapshot
    /// did, but never runs the snapshot script itself.
    private func selectedPageReplyStatus(
        accountID: UUID
    ) async -> String? {
        guard let webView = webViewStore.existingWebView(
                  for: accountID
              ),
              URLPolicy.isMuseHost(webView.url?.host)
        else { return nil }
        func readStatus() async -> String? {
            (try? await webView.evaluateJavaScript(
                Self.workflowStatusScript, timeout: 5
            )) as? String
        }
        if let status = await readStatus() { return status }
        guard !Task.isCancelled,
              !KeyboardActivityCenter.shared.isBusyForPageWork,
              webViewStore.existingWebView(for: accountID)
                  === webView
        else { return nil }
        _ = try? await webView.evaluateJavaScript(
            InjectedScripts.taskProbeStartScript, timeout: 5
        )
        guard webViewStore.existingWebView(for: accountID)
                  === webView
        else { return nil }
        return await readStatus()
    }

    /// Automatic Muse avatar refresh, sharing the identity
    /// probe's triggers (page finish, account switch, return to
    /// foreground). Custom avatars are never probed; rate
    /// limiting lives in WebViewStore.
    @MainActor
    private static func probeAndApplyAvatar(
        accountID: UUID, store: AccountStore, webStore: WebViewStore
    ) async {
        guard let account = store.accounts.first(where: { $0.id == accountID }),
              account.avatarImageSource == .auto else {
            return
        }
        let hasCachedImage = account.avatarImageFileName.map {
            store.avatarImageFileExists(fileName: $0)
        } ?? false
        guard store.selectedAccountID == accountID,
              let fetched = await webStore.probeAssistantAvatar(
            account: account,
            knownURLHash: account.autoAvatarURLHash,
            hasCachedImage: hasCachedImage,
            identityKnown: account.identity != nil,
            currentAccount: {
                store.accounts.first(where: { $0.id == accountID })
            }
        ) else {
            return
        }
        // Switched away (probe cancelled) mid-fetch: do not
        // apply from the hidden page; re-probed on return.
        guard !Task.isCancelled,
              store.selectedAccountID == accountID
        else { return }
        store.applyAutoAvatar(
            id: accountID,
            imageData: fetched.imageData,
            imageExtension: fetched.imageExtension,
            sourceURLHash: fetched.sourceURLHash
        )
    }

    @MainActor
    private static func probeAndApplyIdentity(
        accountID: UUID, store: AccountStore, webStore: WebViewStore
    ) async {
        guard store.selectedAccountID == accountID,
              let account = store.accounts.first(where: { $0.id == accountID })
        else { return }
        let outcome = await webStore.probeIdentity(
            accountID: accountID,
            alreadyKnown: account.identity != nil
        )
        guard !Task.isCancelled,
              store.selectedAccountID == accountID
        else { return }
        if case .detected(let identity) = outcome {
            store.applyDetectedIdentity(id: accountID, identity: identity)
        }
    }

    private func selectAccount(_ account: Account) {
        // The tapped account may have been deleted since the
        // view that captured it was built (context menu, group
        // sheet, pending-open): never select a ghost id, which
        // would point the web-view store at an account with no
        // page and strand the UI on a blank area.
        guard accountStore.accounts.contains(
            where: { $0.id == account.id }
        ) else { return }
        pageProbeBox.cancel(ifNot: account.id)
        activatedAccountIDs.insert(account.id)
        // Web-view store first (see workflow onSelectAccount),
        // then the account store, then create/load.
        webViewStore.selectedAccountID = account.id
        accountStore.selectAccount(id: account.id)
        ensureActivatedWebViews()
        // 1.5.7 (60): entering an account opens the chat
        // (message-box) page, never the feed/spaces page the
        // account was left on. A live page sitting on a
        // non-chat muse.ai route is sent home; chat, root,
        // auth and external pages are left exactly as they are
        // (an explicit openThread/bookmark load issued after
        // this call still wins). Evicted/cold pages are
        // filtered at creation in WebViewStore.webView(for:).
        if let url = webViewStore
            .existingWebView(for: account.id)?.url,
           LastChatURLStore.isNonChatMusePage(url) {
            webViewStore.load(
                accountID: account.id,
                url: WebViewStore.homeURL
            )
        }
        // Deferred like the identity probe (66): the cookie
        // sweep ran synchronously in the switch turn,
        // competing with page creation/teardown. 450ms,
        // still-selected + foreground re-checked.
        let refreshID = account.id
        switchRefreshTask?.cancel()
        switchRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            if !Task.isCancelled,
               accountStore.selectedAccountID == refreshID,
               scenePhase == .active {
                accountStore.refreshLoginState(id: refreshID)
            }
        }
    }

    private func deleteAccount(_ account: Account) {
        // Delete first, clear feature data only on success: a
        // failed commit leaves the account alive, and clearing
        // drafts/bookmarks/quota beforehand would destroy them
        // for an account that still exists.
        guard accountStore.deleteAccount(id: account.id) else {
            return
        }
        if webViewStore.selectedAccountID == account.id {
            if let replacement = accountStore.selectedAccount {
                activatedAccountIDs.insert(replacement.id)
                webViewStore.selectedAccountID = replacement.id
            } else {
                // No account left: clear the store selection
                // too, instead of leaving it pointed at the
                // deleted id until the next sync.
                webViewStore.selectedAccountID = nil
            }
        }
        activatedAccountIDs.remove(account.id)
        // Full teardown, not just the live web view: resume/
        // recent/identity/avatar traces go too.
        webViewStore.forgetAccount(id: account.id)
        // Feature data for the deleted account: drafts,
        // bookmarks, cached quota, last chat URL (also cleared
        // in forgetAccount), login-prompt dismissal.
        DraftBoxStore.clear(accountID: account.id)
        BookmarkStore.removeAll(accountID: account.id)
        AccountQuotaStore.shared.purge(accountID: account.id)
        LastChatURLStore.clear(accountID: account.id)
        loginPromptDismissedIDs.remove(account.id)
        ensureActivatedWebViews()
    }

    private func goBack() {
        guard let selectedAccount else { return }
        webViewStore.navigateBack(accountID: selectedAccount.id)
    }

    private func goForward() {
        guard let selectedAccount else { return }
        webViewStore.existingWebView(for: selectedAccount.id)?.goForward()
    }

    private func reload() {
        guard let selectedAccount else { return }
        webViewStore.existingWebView(for: selectedAccount.id)?.reload()
    }

    private func returnToClaude() {
        guard let selectedAccount else { return }
        // Via the store so a load-blocked account stays blocked.
        webViewStore.load(accountID: selectedAccount.id, url: WebViewStore.homeURL)
    }

    private func openInSafari() {
        let url = selectedAccount
            .flatMap { webViewStore.existingWebView(for: $0.id)?.url }
            ?? WebViewStore.homeURL
        openURL(url)
    }

    private struct FeedShareBox: Identifiable {
        let id = UUID()
        let url: URL
    }

    @State private var feedShareBox: FeedShareBox?

    private var feedShareBinding: Binding<FeedShareBox?> {
        Binding(
            get: { feedShareBox },
            set: { feedShareBox = $0 }
        )
    }

    /// Shared-space feed: re-validate the locked binding, switch to
    /// the target account, attach via JS (never auto-send), and fall
    /// back to share/clipboard/manual picking with the file staged in
    /// Documents/SharedSpaceFeed for the page's own file picker.
    /// The locked-binding gate every feed stage re-checks:
    /// the target account must still be bound to a space that
    /// still exists. Checked before building the payload and
    /// again after the await, since either can change meanwhile.
    private func feedBindingValid(spaceID: UUID, targetID: UUID) -> Bool {
        sharedSpaceStore.canUse(spaceID: spaceID, accountID: targetID)
            && sharedSpaceStore.space(id: spaceID) != nil
    }

    private func performFeed(spaceID: UUID, entryIDs: [UUID], target: Account) {
        sheetState.showingSharedSpaces = false
        guard feedBindingValid(spaceID: spaceID, targetID: target.id) else {
            showFeedNotice(FeedNotice(
                title: accountStore.t("shared_spaces"),
                message: accountStore.t("space_not_bound")
            ))
            return
        }
        let entries = sharedSpaceStore.entries(for: spaceID)
            .filter { entryIDs.contains($0.id) }
        // Full-set check (68 audit P2): feeding a silent
        // subset of the picked entries is a failure.
        guard !entries.isEmpty,
              entries.count == Set(entryIDs).count else {
            showFeedNotice(FeedNotice(
                title: accountStore.t("shared_spaces"),
                message: accountStore.t("space_feed_unavailable")
            ))
            return
        }
        let prompt = accountStore.t("space_handoff_prompt")
            + "\n"
            + entries.map(\.fileName).joined(separator: "\n")
        // Payload build (file reads / ZIP) runs off the main thread;
        // account switch and UI updates stay on the main actor.
        Task { @MainActor in
            guard let payload = await sharedSpaceStore.prepareFeedPayloadAsync(
                spaceID: spaceID,
                entryIDs: entryIDs,
                handoffPrompt: prompt
            ) else {
                showFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_unavailable")
                ))
                return
            }
            // The payload build awaited: the target account may
            // have been deleted, the space unbound/deleted, or
            // its entries removed meanwhile. Re-validate the
            // whole binding before switching accounts or
            // feeding anything into a page.
            guard accountStore.accounts.contains(
                      where: { $0.id == target.id }
                  ),
                  feedBindingValid(spaceID: spaceID, targetID: target.id),
                  sharedSpaceStore.entries(for: spaceID)
                      .filter({ entryIDs.contains($0.id) }).count
                      == Set(entryIDs).count
            else {
                showFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_not_bound")
                ))
                return
            }
            selectAccount(target)
            let isImage = entries.count == 1 && entries.first?.kind == .image
            guard let data = payload.data else {
                // Over the in-page limit: manual path with staged file.
                LocalPasteboard.setString(prompt)
                showFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_too_large"),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                ))
                return
            }
            // Let the target account page settle after the switch.
            try? await Task.sleep(nanoseconds: 800_000_000)
            // Re-check after the settle wait: if the user
            // switched away (or the target was deleted) the
            // file must not be attached to a background page
            // the user is not looking at.
            guard accountStore.selectedAccountID == target.id,
                  accountStore.accounts.contains(
                      where: { $0.id == target.id }
                  ) else {
                LocalPasteboard.setString(prompt)
                showFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_failed"),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                ))
                return
            }
            let verdict = await webViewStore.feedFile(
                accountID: target.id,
                fileName: payload.fileName,
                mimeType: payload.mimeType,
                data: data,
                stillSelected: {
                    accountStore.selectedAccountID == target.id
                }
            )
            // Handoff prompt goes to the clipboard for the user to
            // paste; feeding itself never fills or sends text.
            // A target deleted during the feed gets the failure
            // notice, never a success claim for a gone account.
            LocalPasteboard.setString(prompt)
            if verdict != nil,
               accountStore.accounts.contains(
                   where: { $0.id == target.id }
               ) {
                showFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_attached")
                ))
            } else {
                showFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_failed"),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                ))
            }
        }
    }

    /// C5: an App Intent asked to open a specific account.
    /// Selection goes through the normal tap path; a stale or
    /// deleted id is dropped by PendingAccountOpen/account
    /// lookup, never guessed.
    /// Read-and-clear the pending App-Intent open, resolved
    /// to a live account. A stale or deleted id is dropped by
    /// PendingAccountOpen/account lookup, never guessed.
    private func pendingAccountOpenTarget() -> Account? {
        guard let id = PendingAccountOpen.consume() else {
            return nil
        }
        return accountStore.accounts.first(where: { $0.id == id })
    }

    private func consumePendingAccountOpen() {
        // F-01: PendingAccountOpen.consume() is read-and-
        // delete; before the deferred load lands the account
        // lookup cannot succeed and the deep link would be
        // lost. Leave it pending: handleAppear consumes it
        // when isLoaded flips.
        guard accountStore.isLoaded,
              let account = pendingAccountOpenTarget() else {
            return
        }
        selectAccount(account)
    }

    /// B6: a share-extension payload (optional overlay build
    /// only; in the default build the app-group suite is
    /// empty and this is a no-op). Fills the selected
    /// account's composer, never auto-sends; falls back to
    /// the clipboard with a notice when there is no account
    /// or the composer would not take the text.
    private func consumePendingShare() {
        // F-01: same read-and-delete fence as the pending
        // open: pre-load selectedAccount is nil, so a share
        // consumed over the skeleton would be misrouted to
        // the clipboard instead of the composer.
        // handleAppear consumes it once loaded.
        guard accountStore.isLoaded,
              let share = PendingShareInbox.consume() else {
            return
        }
        let text = share.composerText
        guard let account = selectedAccount else {
            LocalPasteboard.setString(text, sensitive: true)
            showFeedNotice(FeedNotice(
                title: accountStore.t("feature_share_received"),
                message: accountStore.t(
                    "feature_share_fill_failed"
                )
            ))
            return
        }
        activatedAccountIDs.insert(account.id)
        ensureActivatedWebViews()
        Task { @MainActor in
            // Let the page/composer settle after foregrounding.
            try? await Task.sleep(nanoseconds: 800_000_000)
            // Re-check after the wait: the account may have
            // been deleted, or the user may have switched to
            // another account -- shared text must only land in
            // the composer the user is actually looking at,
            // never silently in a background account's draft.
            guard accountStore.selectedAccountID == account.id,
                  accountStore.accounts.contains(
                      where: { $0.id == account.id }
                  ) else {
                LocalPasteboard.setString(text, sensitive: true)
                showFeedNotice(FeedNotice(
                    title: accountStore.t(
                        "feature_share_received"
                    ),
                    message: accountStore.t(
                        "feature_share_fill_failed"
                    )
                ))
                return
            }
            let filled = await webViewStore.fillComposer(
                accountID: account.id, text: text,
                stillSelected: {
                    accountStore.selectedAccountID == account.id
                }
            )
            if filled,
               accountStore.accounts.contains(
                   where: { $0.id == account.id }
               ) {
                showFeedNotice(FeedNotice(
                    title: accountStore.t(
                        "feature_share_received"
                    ),
                    message: accountStore.t("feature_share_filled")
                ))
            } else {
                LocalPasteboard.setString(text, sensitive: true)
                showFeedNotice(FeedNotice(
                    title: accountStore.t(
                        "feature_share_received"
                    ),
                    message: accountStore.t(
                        "feature_share_fill_failed"
                    )
                ))
            }
        }
    }

    private func checkUpdatesIfDue() {
        guard accountStore.updateCheckDue else { return }
        // Deferred past first frame / first page load: the
        // GitHub request and its settings persist must not
        // compete with cold start. Due-ness is re-checked
        // after the wait so a check that landed meanwhile
        // (e.g. from Settings) is not repeated.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled,
                  accountStore.updateCheckDue else { return }
            let info = await UpdateChecker.check()
            accountStore.noteUpdateCheck(info: info)
        }
    }
}

/// Sole ContentView-side subscriber to login-state
/// publishes (see body background): re-renders only itself
/// (clear, hit-test transparent) and forwards changes to
/// the A8 prompt logic.
private struct LoginStateObserverView: View {
    @ObservedObject var signal: LoginStateSignal
    var onChange: ([UUID: LoginState]) -> Void

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: signal.states) { _, states in
                onChange(states)
            }
    }
}

// MARK: - Isolated status subviews
//
// Each observes exactly one auxiliary store, so its publishes
// redraw only itself -- not ContentView's whole tree (see
// ContentAuxStores).

/// Thin load-progress bar; the only observer of progress ticks.
private struct NavigationProgressBar: View {
    @ObservedObject var model: NavigationProgressModel

    var body: some View {
        if let value = model.value {
            ProgressView(value: value)
                .progressViewStyle(.linear)
        }
    }
}

private struct TaskBoardBadgeView: View {
    @ObservedObject var taskBoard: TaskBoardStore

    var body: some View {
        if let badge = taskBoard.badgeStatus {
            Circle()
                .fill(color(for: badge))
                .frame(width: 8, height: 8)
                .offset(x: 6, y: -6)
        }
    }

    private func color(for status: AccountTaskStatus) -> Color {
        switch status {
        case .waitingApproval: return .orange
        case .running: return .blue
        case .idle: return .green
        case .unknown, .notActivated, .dormant: return .secondary
        }
    }
}

private struct WorkflowBadgeView: View {
    @ObservedObject var workflowStore: WorkflowStore

    var body: some View {
        if workflowStore.activeRun?.status == .needsAttention
            || workflowStore.activeRun?.status == .planReview {
            Circle()
                .fill(Color.orange)
                .frame(width: 8, height: 8)
                .offset(x: 6, y: -6)
        } else if workflowStore.isEngineRunning {
            Circle()
                .fill(Color.blue)
                .frame(width: 8, height: 8)
                .offset(x: 6, y: -6)
        }
    }
}

/// Running-workflow banner: current step + account, pause/resume
/// and cancel without leaving the page. Tapping opens the detail.
/// Renders nothing when no run is active.
private struct WorkflowBannerView: View {
    @ObservedObject var workflowStore: WorkflowStore
    /// Read imperatively for localization only; language changes
    /// redraw ContentView, which rebuilds this view's value.
    let accountStore: AccountStore
    var onOpen: () -> Void

    var body: some View {
        if let run = workflowStore.activeRun, run.status.isActive {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 0) {
                    Text(run.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(run.currentStepText.isEmpty
                        ? accountStore.t(run.status.localizationKey)
                        : run.currentStepText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { onOpen() }
                Text(run.progressText)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                if run.status == .running || run.status == .planning {
                    Button {
                        workflowStore.pauseRun(id: run.id)
                    } label: {
                        Image(systemName: "pause.fill")
                    }
                    .accessibilityLabel(accountStore.t("workflow_pause"))
                } else if run.status == .paused || run.status == .planReview {
                    Button {
                        onOpen()
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .accessibilityLabel(accountStore.t("workflow_resume"))
                }
                Button(role: .destructive) {
                    workflowStore.cancelRun(id: run.id)
                } label: {
                    Image(systemName: "stop.fill")
                }
                .accessibilityLabel(accountStore.t("workflow_cancel_run"))
            }
            .font(.subheadline)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .surfaceCapsule(tint: Color.accentColor.opacity(0.55))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

private struct WorkflowSaveErrorAlert: ViewModifier {
    @ObservedObject var workflowStore: WorkflowStore
    let accountStore: AccountStore

    func body(content: Content) -> some View {
        content.alert(
            accountStore.t("workflows"),
            isPresented: Binding(
                get: { workflowStore.saveError != nil },
                set: { if !$0 { workflowStore.saveError = nil } }
            )
        ) {
            Button(accountStore.t("ok"), role: .cancel) {
                workflowStore.saveError = nil
            }
        } message: {
            Text(accountStore.t(workflowStore.saveError ?? "save_failed"))
        }
    }
}

// MARK: - Toolbar sheet host (T1)

/// Toolbar-triggered sheet flags. Kept out of ContentView
/// @State so a toolbar tap re-renders only ToolbarSheetHost,
/// not the toolbar + web-view ZStack + account bar tree.
@MainActor
final class ToolbarSheetState: ObservableObject {
    @Published var showingAccountList = false
    @Published var showingSettings = false
    @Published var showingTaskBoard = false
    @Published var showingManualContinue = false
    @Published var showingSharedSpaces = false
    @Published var showingWorkflows = false
    @Published var showingBookmarks = false
    @Published var showingDrafts = false

    var anySheetShowing: Bool {
        showingAccountList || showingSettings
            || showingTaskBoard || showingManualContinue
            || showingSharedSpaces || showingWorkflows
            || showingBookmarks || showingDrafts
    }
}

private struct ToolbarSheetHost: View {
    @ObservedObject var state: ToolbarSheetState
    let accountStore: AccountStore
    let webViewStore: WebViewStore
    let taskBoard: TaskBoardStore
    let sharedSpaceStore: SharedSpaceStore
    let workflowStore: WorkflowStore
    let activatedIDs: Set<UUID>
    let selectedAccount: Account?
    var onSelect: (Account) -> Void
    var onDelete: (Account) -> Void
    var onOpenGroup: (WorkGroup) -> Void
    var onOpenThread: (Account, URL?) -> Void
    var onFeed: (UUID, [UUID], Account) -> Void

    var body: some View {
        // Full-size presenter (see ContentView.body): sheets
        // animate from the real screen geometry, and the
        // clear host never takes a touch from the page.
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .sheet(isPresented: $state.showingAccountList) {
                AccountListView(
                    store: accountStore,
                    webViewStore: webViewStore,
                    onSelect: onSelect,
                    onDelete: onDelete,
                    onOpenGroup: onOpenGroup
                )
                .opaqueSheetBackground()
            }
            .sheet(isPresented: $state.showingTaskBoard) {
                TaskBoardView(
                    store: accountStore,
                    taskBoard: taskBoard,
                    webViewStore: webViewStore,
                    activatedIDs: activatedIDs,
                    onOpen: onOpenThread
                )
                .opaqueSheetBackground()
            }
            .sheet(isPresented: $state.showingManualContinue) {
                if let source = selectedAccount {
                    ManualContinuationView(
                        store: accountStore,
                        webViewStore: webViewStore,
                        sourceAccount: source,
                        candidates: accountStore.accounts.filter {
                            $0.id != source.id
                        },
                        onSwitchTarget: onSelect
                    )
                    .opaqueSheetBackground()
                }
            }
            .sheet(isPresented: $state.showingSharedSpaces) {
                SharedSpaceListView(
                    store: accountStore,
                    spaceStore: sharedSpaceStore,
                    onFeed: onFeed,
                    onSelectAccount: onSelect
                )
                .opaqueSheetBackground()
            }
            .sheet(isPresented: $state.showingWorkflows) {
                WorkflowListView(
                    store: accountStore, workflowStore: workflowStore
                )
                .opaqueSheetBackground()
            }
            .onReceive(NotificationCenter.default.publisher(
                for: ExternalCredentialInbox.arrived)) { _ in
                state.showingSettings = true
            }
            .sheet(isPresented: $state.showingSettings) {
                SettingsView(
                    store: accountStore, spaceStore: sharedSpaceStore,
                    webViewStore: webViewStore
                )
                .opaqueSheetBackground()
            }
            // C3: bookmarks (own + global), bookmark-current
            // page, open navigates the selected account.
            .sheet(isPresented: $state.showingBookmarks) {
                BookmarkListView(
                    accountID: selectedAccount?.id,
                    currentURL: selectedAccount.flatMap {
                        webViewStore.existingWebView(for: $0.id)?.url
                    },
                    currentTitle: selectedAccount.flatMap {
                        webViewStore.existingWebView(for: $0.id)?.title
                    } ?? "",
                    language: accountStore.languageMode,
                    onOpen: { url in
                        state.showingBookmarks = false
                        if let selectedAccount {
                            webViewStore.load(
                                accountID: selectedAccount.id, url: url
                            )
                        }
                    }
                )
                .opaqueSheetBackground()
            }
            // B8: per-account drafts; use fills the composer,
            // never auto-sends.
            .sheet(isPresented: $state.showingDrafts) {
                if let account = selectedAccount {
                    DraftBoxView(
                        accountID: account.id,
                        accountName: account.displayName,
                        language: accountStore.languageMode,
                        onUse: { text in
                            Task { @MainActor in
                                _ = await webViewStore.fillComposer(
                                    accountID: account.id, text: text,
                                    stillSelected: {
                                        accountStore
                                            .selectedAccountID
                                            == account.id
                                    }
                                )
                            }
                        }
                    )
                    .opaqueSheetBackground()
                }
            }
    }
}


// MARK: - P1-3 navigation-state subviews
//
// The only ContentView-side subscribers to NavigationStateStore.
// Each re-renders alone on a navigation flip; ContentView's
// root tree (toolbar, account bar, web-view representable)
// no longer re-evaluates for back/forward/loading/URL changes.

private struct NavigationStateObserverView: View {
    @ObservedObject var store: NavigationStateStore
    var onChange: () -> Void

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: store.state) { _, _ in onChange() }
    }
}

private struct ForwardToolbarButton: View {
    @ObservedObject var store: NavigationStateStore
    let label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right")
                .frame(width: 18, height: 18)
        }
        .disabled(!store.state.canGoForward)
        .toolbarIconButton()
        .accessibilityLabel(label)
    }
}

private struct ExternalBarHost: View {
    @ObservedObject var store: NavigationStateStore
    let accountStore: AccountStore
    var onBack: () -> Void
    var onReturn: () -> Void
    var onOpenInSafari: () -> Void

    var body: some View {
        if store.state.isExternalPage {
            HStack(spacing: 14) {
                Image(systemName: "globe")
                    .foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(accountStore.t("external_site"))
                        .font(.caption.weight(.semibold))
                    Text(store.state.currentURL?.host ?? "")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(accountStore.t("back"), action: onBack)
                Button(
                    accountStore.t("return_to_claude"),
                    action: onReturn
                )
                .fontWeight(.semibold)
                Button(
                    accountStore.t("open_in_safari"),
                    action: onOpenInSafari
                )
            }
            .font(.subheadline)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .surfaceCapsule(tint: Color.orange.opacity(0.55))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

/// P1-2: paints the account's last-frame snapshot while its
/// live page has not committed yet. Never intercepts touches;
/// disappears on commit, error, or when no snapshot exists
/// (the spinner/skeleton paths underneath are unchanged).
private struct LastFrameSnapshotView: View {
    @ObservedObject var store: NavigationStateStore
    let accountID: UUID

    var body: some View {
        if store.state.isLoading,
           !store.state.hasCommitted,
           store.state.loadError == nil,
           let image = store.snapshots[accountID] {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .allowsHitTesting(false)
        }
    }
}

private struct PageOverlayHost: View {
    @ObservedObject var store: NavigationStateStore
    let accountStore: AccountStore
    let account: Account?
    let blockedReason: WebViewStore.LoadBlockedReason?
    let isTerminated: Bool
    let loginPromptConfirmedID: UUID?
    let loginPromptDismissedIDs: Set<UUID>
    var onRebuild: (Account) -> Void
    var onRecover: (Account) -> Void
    var onLoginContinue: (Account) -> Void
    var onLoginDismiss: (Account) -> Void

    var body: some View {
        if let account, let blockedReason {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                Text(accountStore.t(blockedReason.localizationKey))
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                Button(accountStore.t("retry")) {
                    onRebuild(account)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)
            .background(
                LegacySurface.fill,
                in: RoundedRectangle(cornerRadius: 16)
            )
        } else if let account,
                  let loadError = store.state.loadError,
                  !store.state.isLoading {
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.largeTitle)
                Text(accountStore.t("page_load_failed"))
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                Text(loadError)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button(accountStore.t("retry")) {
                    onRebuild(account)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)
            .background(
                LegacySurface.fill,
                in: RoundedRectangle(cornerRadius: 16)
            )
        } else if let account, isTerminated {
            VStack(spacing: 12) {
                Image(systemName: "arrow.clockwise.circle")
                    .font(.largeTitle)
                Text(accountStore.t("page_recycled"))
                    .font(.subheadline)
                Button(accountStore.t("reload_now")) {
                    onRecover(account)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)
            .background(
                LegacySurface.fill,
                in: RoundedRectangle(cornerRadius: 16)
            )
        } else if let account,
                  accountStore.loginStates[account.id] == .loggedOut,
                  loginPromptConfirmedID == account.id,
                  !loginPromptDismissedIDs.contains(account.id),
                  !store.state.isLoading,
                  !ContentView.isAuthPage(store.state.currentURL) {
            LoginPromptOverlay(
                language: accountStore.languageMode,
                accountName: account.displayName,
                onContinue: { onLoginContinue(account) },
                onDismiss: { onLoginDismiss(account) }
            )
        }
    }
}
