import Combine
import SwiftUI
import UIKit

/// Launch-chain deferrals (P3-8): named so the stagger can
/// be tuned in one place. Each step keeps one piece of
/// launch work (heavy root content, first WKWebView,
/// auxiliary stores, cookie-store login refresh) out of
/// the frame before it; none of them is user-visible
/// latency beyond the placeholder spinner.
private enum LaunchTiming {
    /// Placeholder frame -> heavy root content.
    static let heavyContentDeferral: TimeInterval = 0.05
    /// First heavy frame -> first WKWebView creation.
    static let firstWebViewDeferral: TimeInterval = 0.05
    /// First heavy frame -> staggered aux-store activation.
    static let auxActivationDeferral: TimeInterval = 0.05
    /// First heavy frame -> per-account login-state refresh,
    /// after the first page has had time to start loading.
    static let loginRefreshDeferral: TimeInterval = 2.0
    /// Foreground return -> identity probe, letting the page
    /// recover from WebContent restart first (P1-1).
    static let foregroundIdentityProbeDelay: TimeInterval = 3.0
    /// Root onAppear -> task-board polling start, after the
    /// deferred aux activation has had its slot to create
    /// the store (first poll is one interval later anyway).
    static let taskBoardPollingStartDeferral: TimeInterval = 0.15
}

/// Owns the auxiliary stores without publishing anything
/// itself. ContentView used to @StateObject all three
/// directly, so every task-board poll, shared-space import
/// tick and workflow transition redrew the entire root view
/// (toolbar, web-view representables, account bar, sheet
/// wrappers). Now only the small subviews that display their
/// state observe them (badges, workflow banner, save-error
/// alert, the sheets); ContentView reads them imperatively
/// in handlers, which does not subscribe.
@MainActor
final class ContentAuxStores: ObservableObject {
    /// Auxiliary stores are built lazily, on first actual use,
    /// not synchronously in ContentView's init: WorkflowStore
    /// and SharedSpaceStore both start disk loads in `init`,
    /// and building all three before the first frame was part
    /// of the launch-crash surface. The `…IfCreated` peeks let
    /// view bodies render (badge/banner/button absent) without
    /// forcing construction; the `make…()` accessors are for
    /// handlers/sheets/deferred activation, where creating the
    /// store is the point. Plain vars, deliberately not
    /// @Published: a sheet that creates its store does so
    /// while its content body is evaluating, and publishing
    /// into the root view from there is exactly the
    /// view-update mutation SwiftUI warns about. Deferred
    /// activation bumps a ContentView @State tick after each
    /// creation so the badge/banner/button appear; a store
    /// created by a sheet is picked up by the root redraw
    /// that sheet's dismissal already causes.
    private(set) var taskBoardIfCreated: TaskBoardStore?
    private(set) var sharedSpaceStoreIfCreated: SharedSpaceStore?
    private(set) var workflowStoreIfCreated: WorkflowStore?

    func makeTaskBoard() -> TaskBoardStore {
        if let taskBoardIfCreated { return taskBoardIfCreated }
        let store = TaskBoardStore()
        taskBoardIfCreated = store
        return store
    }

    func makeSharedSpaceStore() -> SharedSpaceStore {
        if let sharedSpaceStoreIfCreated {
            return sharedSpaceStoreIfCreated
        }
        let store = SharedSpaceStore()
        sharedSpaceStoreIfCreated = store
        return store
    }

    func makeWorkflowStore() -> WorkflowStore {
        if let workflowStoreIfCreated { return workflowStoreIfCreated }
        let store = WorkflowStore()
        workflowStoreIfCreated = store
        return store
    }

    /// Deferred post-first-frame activation has been scheduled
    /// (see ContentView.scheduleDeferredAuxActivation); also
    /// guards workflow configure() to exactly once. Plain
    /// vars: publishing them would redraw the root view.
    var deferredActivationScheduled = false
    var workflowConfigured = false
    /// Latest identity/avatar probe chain. Rapid account
    /// switching used to stack one chain per switch (plus
    /// page-finish chains), all evaluating DOM scans in
    /// pages the user had already left; now a new chain
    /// cancels the previous one. Plain vars: publishing
    /// them would redraw the root view.
    var probeTask: Task<Void, Never>?
    /// In-flight shared-space feed, cancellable when the
    /// user switches away from the target account.
    var feedTask: Task<Void, Never>?
    var feedNoticeTask: Task<Void, Never>?
    /// Deferred theme sync while keyboard/modal gates the
    /// page-theme JS (see scheduleDeferredThemeSync).
    var themeSyncTask: Task<Void, Never>?
}

/// Defers sheet-content construction until the sheet
/// actually renders: the wrapped builder (which may create
/// an auxiliary store) runs in this view's body, not when
/// the `.sheet` closure is evaluated.
private struct LazySheetContent<Content: View>: View {
    private let make: () -> Content

    init(@ViewBuilder make: @escaping () -> Content) {
        self.make = make
    }

    var body: some View {
        make()
    }
}

struct ContentView: View {
    @ObservedObject var accountStore: AccountStore
    @ObservedObject var webViewStore: WebViewStore

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var auxStores = ContentAuxStores()
    /// Creating accessors: handlers, sheets and deferred
    /// activation only. View bodies must use the `…IfCreated`
    /// peeks below so rendering never constructs a store.
    private var taskBoard: TaskBoardStore { auxStores.makeTaskBoard() }
    private var sharedSpaceStore: SharedSpaceStore {
        auxStores.makeSharedSpaceStore()
    }
    private var workflowStore: WorkflowStore {
        auxStores.makeWorkflowStore()
    }

    @State private var activatedAccountIDs: Set<UUID> = []
    /// Activation recency for pruning: the set alone only
    /// ever grew (every account opened this launch stayed
    /// "activated" for task-board dormant rows). Capped at
    /// the 24 most recent; live web views are capped at 2
    /// by WebViewStore regardless, and re-selecting an
    /// account re-activates it.
    @State private var activatedAccountOrder: [UUID] = []
    /// SwiftUI account/group context menus currently up,
    /// by menu identity; counted into anyModalPresented
    /// so injected scanners pause behind them like a
    /// sheet. A set, not a counter: onAppear can fire
    /// twice for one menu (rebuild) while onDisappear
    /// fires once, and a counter then stuck above zero
    /// paused scanners / blocked external import for the
    /// launch.
    @State private var presentedContextMenuIDs: Set<String> = []
    /// Add-account Menu up (tap-detected, see addAccountMenu).
    @State private var addAccountMenuPresented = false
    /// Whether the workflow save-error alert is actually
    /// presented (reported by WorkflowSaveErrorAlert);
    /// counted into anyModalPresented so it cannot race
    /// sheets/external import or run scanners behind it.
    @State private var workflowSaveErrorPresented = false
    /// A shared-space feed is in flight (performFeed).
    @State private var feedInFlight = false
    @State private var feedTargetAccountID: UUID?
    /// Bumped when a modal dismisses / the app returns to
    /// foreground so Equatable account-bar buttons re-derive
    /// their proxy-health dot: a test outcome recorded in
    /// the edit sheet changes no Account value, and the
    /// 24h outcome freshness expiry changes nothing at all.
    @State private var statusRefreshTick = 0
    /// Heavy root content (toolbar, account bar, web-view
    /// area, the full sheet/dialog/lifecycle modifier chain)
    /// is only attached after a lightweight placeholder frame
    /// has committed, so store construction, first body
    /// evaluation and first WKWebView creation never share
    /// the launch frame. See `body`.
    @State private var isHeavyContentReady = false
    @State private var loginRefreshScheduled = false
    /// Bumped by deferred auxiliary-store activation after
    /// each store lands, so the root re-renders and the
    /// workflow banner/badge, shared-spaces button and
    /// task-board badge appear. Read in `body`.
    @State private var auxStoresVersion = 0
    @State private var showingAccountList = false
    @State private var showingSettings = false
    @State private var showingAddAccount = false
    @State private var editingAccount: Account?
    @State private var deletingAccount: Account?
    @State private var showingTaskBoard = false
    @State private var showingCreateGroup = false
    @State private var showingManualContinue = false
    @State private var openedGroupID: UUID?
    @State private var showingSharedSpaces = false
    @State private var showingWorkflows = false
    @State private var feedNotice: FeedNotice?
    /// URL awaiting the Safari proxy-bypass warning confirm.
    @State private var safariWarningURL: URL?
    /// Account awaiting pending-cookie bypass confirm (fixed9).
    @State private var pendingCookieBypassAccount: Account?
    /// Externally opened .musecred waiting to be imported, and
    /// whether its import sheet is up. The sheet is only
    /// presented when no other modal is, so a file opened while
    /// Settings (or any sheet) is up waits instead of having
    /// its presentation silently dropped.
    // CredentialImportInbox is deliberately NOT observed
    // here: its publishes redrew the whole root view.
    // CredentialInboxObserver (below) owns that observation
    // and only calls back into presentExternalImportIfPossible.
    @State private var showingExternalImport = false
    @Namespace private var accountBarNamespace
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

    init(accountStore: AccountStore, webViewStore: WebViewStore) {
        // Do not touch @MainActor-isolated store state here; seeding of
        // activated accounts happens in onAppear on the main actor.
        _accountStore = ObservedObject(wrappedValue: accountStore)
        _webViewStore = ObservedObject(wrappedValue: webViewStore)
    }

    private var selectedAccount: Account? {
        accountStore.selectedAccount
    }

    /// Only the selected account's state is @Published in the
    /// store, so background progress ticks no longer redraw
    /// this whole view; syncWebViewStore/selectAccount keep
    /// webViewStore.selectedAccountID on the visible account.
    private var selectedNavigationState: BrowserNavigationState {
        webViewStore.selectedNavigationState
    }

    /// Settings whose change re-syncs the web-view store,
    /// combined so the lifecycle chain carries one onChange
    /// for all three instead of three identical ones.
    private struct WebViewSyncKey: Equatable {
        var autoApproveLevel: Int
        var taskBoardEnabled: Bool
        var languageMode: LanguageMode
    }

    private var webViewSyncKey: WebViewSyncKey {
        WebViewSyncKey(
            autoApproveLevel: accountStore.autoApproveLevel,
            taskBoardEnabled: accountStore.taskBoardEnabled,
            languageMode: accountStore.languageMode
        )
    }

    private var effectiveDark: Bool {
        switch accountStore.themeMode {
        case .dark: return true
        case .light: return false
        case .system: return systemColorScheme == .dark
        }
    }

    var body: some View {
        // Dependency read for deferred aux-store activation
        // (see auxStoresVersion); the value itself is unused.
        let _ = auxStoresVersion
        return Group {
            if isHeavyContentReady {
                // The sheet/dialog/lifecycle modifier chain is
                // attached only from this frame on: delaying it
                // past the placeholder keeps ~30 modifiers (and
                // their bindings/closures) out of the launch
                // update pass without changing presentation
                // behaviour once attached. A .musecred opened
                // during the placeholder waits in the inbox and
                // presents from onAppear below.
                withDialogs(withSheets(withLifecycle(rootContent)))
            } else {
                launchPlaceholder
                    .onAppear {
                        // GCD, not Task/sleep: cold-launch
                        // chain stays off Swift Concurrency.
                        DispatchQueue.main.asyncAfter(
                            deadline: .now()
                                + LaunchTiming.heavyContentDeferral
                        ) {
                            MainActor.assumeIsolated {
                                isHeavyContentReady = true
                            }
                        }
                    }
            }
        }
        .environment(\.liquidGlassEnabled, accountStore.liquidGlassEnabled)
    }

    /// Lightweight first frame: system background + spinner,
    /// honouring the saved theme. No glass, no account-bar /
    /// avatar / proxy-health work, no web view.
    private var launchPlaceholder: some View {
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()
            ProgressView()
        }
        .preferredColorScheme(preferredScheme)
        .accessibilityLabel("Muse")
    }

    private var rootContent: some View {
        Group {
            if let loadFailure = accountStore.loadFailure {
                loadFailureView(message: loadFailure)
            } else if accountStore.accounts.isEmpty {
                emptyView
            } else {
                mainView
            }
        }
        .preferredColorScheme(preferredScheme)
    }

    private func withLifecycle<V: View>(_ view: V) -> some View {
        view
            .onAppear {
                if let selected = accountStore.selectedAccount {
                    activateAccountID(selected.id)
                }
                webViewStore.reconcileKnownAccounts(
                    accountStore.accounts
                )
                syncWebViewStore()
                // First WKWebView creation is deferred past
                // this first heavy frame (the web area shows
                // its ProgressView slot meanwhile): chrome,
                // account bar and page creation no longer share
                // one launch turn. An account switch before
                // this lands creates its page via onChange, and
                // this call then finds it already built.
                DispatchQueue.main.asyncAfter(
                    deadline: .now()
                        + LaunchTiming.firstWebViewDeferral
                ) {
                    MainActor.assumeIsolated {
                        ensureActivatedWebViews()
                    }
                }
                // Auxiliary stores are NOT built here: they are
                // created staggered after this first heavy frame
                // (workflow first, for banner/badge/save-error
                // and run resume; then shared spaces; task
                // board only when enabled). A sheet opened
                // before its deferred slot creates+configures
                // its store on use instead.
                scheduleDeferredAuxActivation()
                let store = accountStore
                let webStore = webViewStore
                let aux = auxStores
                webViewStore.onPageFinished = { [weak store, weak webStore, weak aux] accountID in
                    store?.refreshLoginState(id: accountID)
                    // Detect the registered email/phone for
                    // display, then the assistant avatar --
                    // serially, one chain at a time (a new
                    // chain cancels the previous; see
                    // ContentAuxStores.probeTask). Rate
                    // limiting lives in WebViewStore.
                    guard let store, let webStore, let aux
                    else { return }
                    // Delegate finish callbacks arrive on
                    // the main thread (see InputStability).
                    MainActor.assumeIsolated {
                        Self.scheduleProbe(
                            accountID: accountID,
                            store: store, webStore: webStore,
                            aux: aux
                        )
                    }
                }
                checkUpdatesIfDue()
                if !loginRefreshScheduled {
                    loginRefreshScheduled = true
                    // Let the first web view finish creating/
                    // loading before touching per-account
                    // cookie stores for login dots. GCD timer,
                    // not .task/sleep (cold-launch chain).
                    DispatchQueue.main.asyncAfter(
                        deadline: .now()
                            + LaunchTiming.loginRefreshDeferral
                    ) {
                        MainActor.assumeIsolated {
                            accountStore.refreshLoginStates()
                        }
                    }
                }
                // Cold launch from Files: the inbox may already
                // hold the opened .musecred.
                presentExternalImportIfPossible()
                // Task-board polling is GCD-scheduled by the
                // store (P1-2), not a SwiftUI .task. Deferred
                // past aux activation so the store is created
                // in its staggered slot, not here; the first
                // poll lands one interval after the start
                // either way.
                DispatchQueue.main.asyncAfter(
                    deadline: .now()
                        + LaunchTiming.taskBoardPollingStartDeferral
                ) {
                    MainActor.assumeIsolated {
                        updateTaskBoardPolling()
                    }
                }
            }
            .onDisappear {
                auxStores.taskBoardIfCreated?.stopPolling()
            }
            .modifier(CredentialInboxObserver {
                presentExternalImportIfPossible()
            })
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication
                        .didReceiveMemoryWarningNotification
                )
            ) { _ in
                // WebViewStore sheds non-selected web views
                // on memory warning; the activated slots
                // for those pages are stale weight (and
                // stale task-board dormant rows) until the
                // account is selected again.
                if let selectedID =
                    accountStore.selectedAccountID {
                    activatedAccountOrder = [selectedID]
                    activatedAccountIDs = [selectedID]
                } else {
                    activatedAccountOrder = []
                    activatedAccountIDs = []
                }
            }
            .onChange(of: anyModalPresented) { _, presented in
                // Modal up: pause injected scanners and收键盘;
                // dismissed: resume them, and a waiting
                // external .musecred can present now.
                if !presented {
                    // A proxy test in the dismissed sheet may
                    // have recorded a new outcome: refresh
                    // the account-bar status dots.
                    statusRefreshTick += 1
                }
                updatePageInteractionSuspension()
                presentExternalImportIfPossible()
            }
            .onChange(of: showingExternalImport) { _, showing in
                updatePageInteractionSuspension()
                // A second file opened while the import sheet
                // was up is still in the inbox; present it now
                // that the sheet is gone.
                if !showing {
                    presentExternalImportIfPossible()
                }
            }
            .onChange(of: accountStore.loadFailure == nil) { _, _ in
                presentExternalImportIfPossible()
            }
            .onChange(of: accountStore.selectedAccountID) { _, newID in
                // Switching away from a feed target cancels
                // the feed: attaching a file to an account
                // the user just left (and then clobbering
                // the clipboard) is never what they meant.
                // performFeed sets feedTargetAccountID
                // before its own selectAccount, so its
                // switch does not cancel itself.
                if feedInFlight,
                   let feedTargetAccountID,
                   newID != feedTargetAccountID {
                    auxStores.feedTask?.cancel()
                }
                if let newID {
                    activateAccountID(newID)
                }
                syncWebViewStore()
                ensureActivatedWebViews()
                if let newID {
                    probeIdentity(accountID: newID)
                }
            }
            .onChange(of: accountStore.accounts.map(\.id)) { _, ids in
                // Recycle activated slots of deleted accounts:
                // the set only ever grew, so every account ever
                // opened kept a slot (and a task-board dormant
                // row) for the rest of the launch.
                activatedAccountOrder.removeAll {
                    !ids.contains($0)
                }
                activatedAccountIDs = Set(activatedAccountOrder)
                // Forget pages/state for IDs that left the
                // list (delete, add/import rollback orphan)
                // instead of leaving them loading, then
                // re-sync selection (rollback may have
                // restored a different selected account).
                webViewStore.reconcileKnownAccounts(
                    accountStore.accounts
                )
                syncWebViewStore()
                ensureActivatedWebViews()
            }
            .onChange(of: effectiveDark) { _, _ in
                // Theme sync evaluates the theme script in
                // every live page. While typing / behind a
                // modal / backgrounded that JS competes with
                // the input session for a change nobody can
                // see yet; defer until the gate clears. The
                // SwiftUI chrome (preferredColorScheme)
                // still flips immediately.
                if KeyboardActivityCenter.shared
                        .shouldDeferPageWork
                    || anyModalPresented
                    || showingExternalImport {
                    scheduleDeferredThemeSync()
                } else {
                    syncWebViewStore()
                }
            }
            // One combined key instead of three onChange
            // modifiers all doing the same sync: any of the
            // three settings flipping re-syncs the web-view
            // store exactly as before.
            .onChange(of: webViewSyncKey) { _, _ in
                syncWebViewStore()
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
                }
                // Brief inactive (Control Centre, Face ID, a
                // system prompt) is not backgrounding: pausing
                // media + workflow scheduling there made a
                // sub-second interruption churn recovery and
                // probe state. Only .background pauses.
                if phase == .inactive {
                    // Scene inactive without the app
                    // resigning (split view / second window):
                    // page work defers exactly as on resign.
                    KeyboardActivityCenter.shared
                        .noteResignActive()
                }
                if phase == .background {
                    auxStores.workflowStoreIfCreated?
                        .setForeground(false)
                    webViewStore.pauseAllMedia()
                    // Menus do not survive backgrounding, but
                    // their onDisappear is not guaranteed:
                    // clear the modal accounting so scanners
                    // and external import are not stuck
                    // behind a menu that no longer exists.
                    presentedContextMenuIDs.removeAll()
                    addAccountMenuPresented = false
                } else if phase == .active {
                    auxStores.workflowStoreIfCreated?
                        .setForeground(true)
                    statusRefreshTick += 1
                    // Resume a WebContent recovery deferred
                    // while backgrounded/inactive.
                    syncWebViewStore()
                    ensureActivatedWebViews()
                    webViewStore.noteForeground()
                    // An external .musecred that arrived
                    // while inactive/backgrounded waited for
                    // foreground; present it now.
                    presentExternalImportIfPossible()
                }
                if phase == .active, let selectedID = accountStore.selectedAccountID {
                    // Let the page recover first; probing immediately
                    // competes with WebContent restart after backgrounding.
                    // GCD, not Task/sleep (P1-1).
                    DispatchQueue.main.asyncAfter(
                        deadline: .now()
                            + LaunchTiming.foregroundIdentityProbeDelay
                    ) {
                        MainActor.assumeIsolated {
                            // Not `scenePhase`: this closure captures
                            // the view value, whose environment
                            // snapshot is stale by the time it fires
                            // (it would still read .active after
                            // backgrounding, or .background after
                            // returning). KeyboardActivityCenter
                            // tracks the live foreground state.
                            if KeyboardActivityCenter.shared.isForeground,
                               accountStore.selectedAccountID == selectedID {
                                probeIdentity(accountID: selectedID)
                            }
                        }
                    }
                }
            }
            .onChange(of: accountStore.proxyRevision) { _, _ in
                // Proxy endpoint/password/forceProxy changed: tear
                // down stale non-selected live pages immediately
                // (they must not keep loading under the old
                // configuration), then webView(for:) rebuilds the
                // selected account if its fingerprint differs.
                webViewStore.invalidateStaleProxyWebViews(
                    accounts: accountStore.accounts
                )
                // Rollback may have restored a different
                // selection than the optimistic edit's.
                syncWebViewStore()
                ensureActivatedWebViews()
            }
            .onChange(of: accountStore.taskBoardEnabled) { _, _ in
                updateTaskBoardPolling()
            }
    }

    /// Start/stop the task board's GCD polling (P1-2).
    /// Single owner: TaskBoardView does not poll (it
    /// refreshes once on open), so accounts are probed once
    /// per cycle whether or not the sheet is up. The
    /// context provider is re-evaluated on every tick and
    /// reads live state (@State storage, the stores), never
    /// a captured scenePhase snapshot: returning nil skips
    /// that tick. The modal gate matters because refresh
    /// installs the task probe in pages, so polling behind
    /// a sheet/menu/alert would re-install the probe the
    /// modal suspension had just stopped; native modals
    /// (JS alert/confirm, download notice, picker) never
    /// flip anyModalPresented -- they suspend via
    /// WebViewStore's counted path.
    private func updateTaskBoardPolling() {
        guard accountStore.taskBoardEnabled else {
            auxStores.taskBoardIfCreated?.stopPolling()
            return
        }
        taskBoard.startPolling {
            guard accountStore.taskBoardEnabled,
                  !anyModalPresented,
                  !showingExternalImport,
                  !webViewStore.isPageInteractionSuspended,
                  !KeyboardActivityCenter.shared
                      .shouldDeferPageWork else {
                return nil
            }
            return TaskBoardStore.PollContext(
                accounts: accountStore.accounts,
                activatedIDs: activatedAccountIDs,
                webViewStore: webViewStore
            )
        }
    }

    private func withSheets<V: View>(_ view: V) -> some View {
        view
            .sheet(isPresented: $showingAccountList) {
                AccountListView(
                    store: accountStore,
                    webViewStore: webViewStore,
                    onSelect: { selectAccount($0) },
                    onDelete: { deleteAccount($0) },
                    onOpenGroup: { group in
                        // Let the account-list sheet finish dismissing first.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            openedGroupID = group.id
                        }
                    }
                )
            }
            .sheet(isPresented: $showingTaskBoard) {
                // Lazy wrapper: the store is created when the
                // sheet content renders, never if SwiftUI
                // evaluates the sheet closure early.
                LazySheetContent {
                    TaskBoardView(
                        store: accountStore,
                        taskBoard: taskBoard,
                        webViewStore: webViewStore,
                        activatedIDs: activatedAccountIDs,
                        onOpen: { account, url in
                            openThread(account: account, url: url)
                        }
                    )
                }
            }
            .sheet(isPresented: $showingCreateGroup) {
                WorkGroupEditView(store: accountStore, group: nil)
            }
            .sheet(item: groupBinding) { group in
                WorkGroupDetailView(
                    store: accountStore,
                    webViewStore: webViewStore,
                    groupID: group.id,
                    activatedIDs: activatedAccountIDs,
                    onActivateMembers: { members in
                        for member in members {
                            activateAccountID(member.id)
                        }
                        ensureActivatedWebViews()
                    },
                    onSelectAccount: { selectAccount($0) },
                    onOpenThread: { account, url in openThread(account: account, url: url) }
                )
            }
            .sheet(isPresented: $showingManualContinue) {
                if let source = selectedAccount {
                    ManualContinuationView(
                        store: accountStore,
                        webViewStore: webViewStore,
                        sourceAccount: source,
                        candidates: accountStore.accounts.filter { $0.id != source.id },
                        onSwitchTarget: { selectAccount($0) }
                    )
                }
            }
            .sheet(isPresented: $showingSharedSpaces) {
                LazySheetContent {
                    SharedSpaceListView(
                        store: accountStore,
                        spaceStore: sharedSpaceStore,
                        onFeed: { spaceID, entryIDs, target in
                            performFeed(
                                spaceID: spaceID,
                                entryIDs: entryIDs, target: target
                            )
                        },
                        onSelectAccount: { selectAccount($0) }
                    )
                }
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
                        .glassProminentButton()
                        Spacer()
                    }
                    .padding()
                    .navigationTitle(accountStore.t("space_share"))
                    .navigationBarTitleDisplayMode(.inline)
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showingWorkflows) {
                LazySheetContent {
                    WorkflowListView(
                        store: accountStore,
                        workflowStore: configuredWorkflowStore()
                    )
                }
            }
            .sheet(isPresented: $showingSettings) {
                LazySheetContent {
                    SettingsView(
                        store: accountStore,
                        spaceStore: sharedSpaceStore
                    )
                }
            }
            .sheet(isPresented: $showingAddAccount) {
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: nil)
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: account)
            }
            .sheet(isPresented: $showingExternalImport) {
                NavigationStack {
                    Form {
                        CredentialActionsView(
                            store: accountStore,
                            showExport: false,
                            externalImport: true
                        ) { created in
                            if let first = created.first {
                                activateAccountID(first.id)
                            }
                        }
                    }
                    .navigationTitle(accountStore.t("import_credentials"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(accountStore.t("done")) {
                                showingExternalImport = false
                            }
                        }
                    }
                }
            }
    }

    /// Any sheet/dialog currently presented from ContentView,
    /// excluding the workflow save-error alert. The alert
    /// itself presents only when this (plus the external
    /// import sheet) is clear, so it queues behind sheets
    /// instead of racing their presentation.
    private var otherModalPresented: Bool {
        showingAccountList || showingSettings || showingAddAccount
            || editingAccount != nil || deletingAccount != nil
            || showingTaskBoard || showingCreateGroup
            || showingManualContinue || openedGroupID != nil
            || showingSharedSpaces || showingWorkflows
            || feedNotice != nil || feedShareBox != nil
            || safariWarningURL != nil
            || pendingCookieBypassAccount != nil
            || !presentedContextMenuIDs.isEmpty
            || addAccountMenuPresented
            || accountStore.recoveryNotice != nil
            || accountStore.saveError != nil
    }

    /// Any modal including the workflow save-error alert.
    /// The external-import sheet waits for this to clear;
    /// it is deliberately not counted itself
    /// (presentExternalImport guards on
    /// showingExternalImport separately). The imperative
    /// saveError read covers the queued-but-not-yet-
    /// presented window (sheet dismissing): anyModal
    /// never flickers false between the sheet and the
    /// alert, so scanners do not resume and external
    /// import cannot slip in between. When saveError
    /// first appears with no modal up, the alert's
    /// presented callback flips workflowSaveErrorPresented,
    /// which re-renders and fires the onChange.
    private var anyModalPresented: Bool {
        otherModalPresented
            || workflowSaveErrorPresented
            || auxStores.workflowStoreIfCreated?.saveError != nil
    }

    private func presentExternalImportIfPossible() {
        // Foreground only: presenting while inactive/
        // backgrounded (inbox arrived, or a modal dismissed
        // behind a system prompt) either fails silently or
        // surprises on return; scenePhase .active retries.
        guard CredentialImportInbox.shared.pendingURL != nil,
              !showingExternalImport, !anyModalPresented,
              scenePhase == .active,
              accountStore.loadFailure == nil else {
            return
        }
        showingExternalImport = true
    }

    /// User-triggered modal presentation: dismiss the
    /// keyboard in the same transaction, before the sheet
    /// state flips, instead of waiting for the
    /// anyModalPresented onChange a frame later (keyboard
    /// still up over the presenting sheet, then snapping
    /// away mid-animation).
    private func presentModal(_ action: () -> Void) {
        webViewStore.dismissKeyboard()
        action()
    }

    private func updatePageInteractionSuspension() {
        webViewStore.setPageInteractionSuspended(
            anyModalPresented || showingExternalImport
        )
    }

    /// Workflow store, created and configured on first use.
    /// Every creation path that can drive the engine (deferred
    /// activation, the workflows sheet) goes through here so
    /// configure() runs exactly once and never before the
    /// store is actually needed.
    private func configuredWorkflowStore() -> WorkflowStore {
        let store = workflowStore
        if !auxStores.workflowConfigured {
            auxStores.workflowConfigured = true
            store.configure(
                accountStore: accountStore,
                webViewStore: webViewStore,
                onActivateAccounts: { ids in
                    activateAccountIDs(ids)
                    ensureActivatedWebViews()
                },
                onSelectAccount: { id in
                    activateAccountID(id)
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
            // Live foreground state, not a captured scenePhase
            // snapshot: deferred activation may land after a
            // backgrounding, and the scenePhase handler only
            // touches an already-created store.
            store.setForeground(
                KeyboardActivityCenter.shared.isForeground
            )
        }
        return store
    }

    /// Staggered auxiliary-store activation after the first
    /// heavy frame: one store per runloop turn, workflow
    /// first (active-run banner/badge, save-error alert and
    /// engine resume are launch-visible), then shared spaces
    /// (toolbar button / context-menu entry), then the task
    /// board only when enabled (its badge; polling already
    /// waits 4s). Anything the user opens before its slot
    /// creates the store on use, and this sequence then finds
    /// it already built.
    private func scheduleDeferredAuxActivation() {
        guard !auxStores.deferredActivationScheduled else { return }
        auxStores.deferredActivationScheduled = true
        // GCD chain, one store per runloop turn; cold-launch
        // chain stays off Swift Concurrency.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + LaunchTiming.auxActivationDeferral
        ) {
            MainActor.assumeIsolated {
                _ = configuredWorkflowStore()
                auxStoresVersion += 1
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        _ = sharedSpaceStore
                        auxStoresVersion += 1
                        if accountStore.taskBoardEnabled {
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    _ = taskBoard
                                    auxStoresVersion += 1
                                }
                            }
                        }
                    }
                }
            }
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
                    get: { accountStore.recoveryNotice != nil },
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
                            if let image = UIImage(contentsOfFile: staged.path) {
                                UIPasteboard.general.image = image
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
                    get: { accountStore.saveError != nil },
                    set: { if !$0 { accountStore.saveError = nil } }
                )
            ) {
                Button(accountStore.t("ok"), role: .cancel) {
                    accountStore.saveError = nil
                }
            } message: {
                Text(accountStore.saveError ?? "")
            }
            .modifier(WorkflowSaveErrorAlertGate(
                workflowStore: auxStores.workflowStoreIfCreated,
                accountStore: accountStore,
                canPresent: !otherModalPresented
                    && !showingExternalImport,
                onPresentedChanged: { presented in
                    workflowSaveErrorPresented = presented
                }
            ))
            .confirmationDialog(
                accountStore.t("safari_proxy_warning_title"),
                isPresented: Binding(
                    get: { safariWarningURL != nil },
                    set: { if !$0 { safariWarningURL = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(
                    accountStore.t("safari_open_anyway"),
                    role: .destructive
                ) {
                    if let url = safariWarningURL {
                        openURL(url)
                    }
                    safariWarningURL = nil
                }
                Button(accountStore.t("cancel"), role: .cancel) {
                    safariWarningURL = nil
                }
            } message: {
                Text(accountStore.t("safari_proxy_warning_message"))
            }
            .confirmationDialog(
                accountStore.t("cookie_bypass_title"),
                isPresented: Binding(
                    get: { pendingCookieBypassAccount != nil },
                    set: { if !$0 { pendingCookieBypassAccount = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(
                    accountStore.t("cookie_bypass_confirm"),
                    role: .destructive
                ) {
                    if let account = pendingCookieBypassAccount {
                        webViewStore.bypassPendingCookieCleanup(
                            for: account
                        )
                    }
                    pendingCookieBypassAccount = nil
                }
                Button(accountStore.t("cancel"), role: .cancel) {
                    pendingCookieBypassAccount = nil
                }
            } message: {
                Text(accountStore.t("cookie_bypass_message"))
            }
    }

    private var groupBinding: Binding<WorkGroup?> {
        Binding(
            get: {
                openedGroupID.flatMap { id in
                    accountStore.workGroups.first { $0.id == id }
                }
            },
            set: { openedGroupID = $0?.id }
        )
    }

    private var preferredScheme: ColorScheme? {
        switch accountStore.themeMode {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    // MARK: - Main layout

    private var mainView: some View {
        VStack(spacing: 0) {
            toolbar
            // Peek, not create: the banner appears once
            // deferred activation builds the workflow store.
            if let workflowStore = auxStores.workflowStoreIfCreated {
                WorkflowBannerView(
                    workflowStore: workflowStore,
                    accountStore: accountStore,
                    onOpen: { presentModal { showingWorkflows = true } }
                )
            }
            if selectedNavigationState.isExternalPage {
                externalBar
            }
            Divider()
            // Keyboard safe area is not ignored: avoidance
            // keeps the page composer above the keyboard; hiding
            // the account bar reclaims its height instead.
            webViewArea
            // The account bar stays resident in the view tree while
            // the keyboard is up: conditionally removing it destroyed
            // the ScrollView's offset and rebuilt the whole bar on
            // every keyboard show/hide. KeyboardCollapsibleBar
            // collapses its slot height instead — instantly, with
            // no animation anywhere in this VStack. The old
            // `.animation(easeInOut, value: keyboardVisible)` on the
            // whole stack interpolated the bar height 76→0 over the
            // keyboard's duration, so every frame re-laid-out the
            // stack, resized the WKWebView (page relayout/repaint
            // per frame, on top of the safe-area resize the system
            // already animates), and re-clipped/re-composited the
            // glass capsule and its shadow. One instant height
            // change leaves the system's keyboard safe-area
            // animation as the only per-frame layout work, which
            // is what keeps the composer tracking the keyboard.
            KeyboardCollapsibleBar(height: Self.accountBarHeight) {
                accountBar
            }
        }
    }

    /// Account-bar height: 52pt items + 6pt inner vertical padding
    /// + 6pt outer vertical padding (see `accountBar`).
    private static let accountBarHeight: CGFloat = 76

    /// Top toolbar: back/forward/reload stay fixed on the left;
    /// every other action lives in a horizontally scrollable
    /// strip (the glass buttons overflowed the screen width when
    /// laid out in one row). The strip fades at both ends to hint
    /// that it scrolls, and the next button peeks in half-cut at
    /// the trailing edge on first layout.
    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: goBack) {
                    toolbarIcon("chevron.left")
                }
                .disabled(!selectedNavigationState.canGoBack)
                .glassIconButton()
                .accessibilityLabel(accountStore.t("back"))

                Button(action: goForward) {
                    toolbarIcon("chevron.right")
                }
                .disabled(!selectedNavigationState.canGoForward)
                .glassIconButton()
                .accessibilityLabel(accountStore.t("forward"))

                Button(action: reload) {
                    toolbarIcon("arrow.clockwise")
                }
                .glassIconButton()
                .accessibilityLabel(accountStore.t("reload"))
            }

            Divider()
                .frame(height: 28)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if accountStore.accounts.count >= 2 {
                        Button {
                            presentModal { showingManualContinue = true }
                        } label: {
                            toolbarIcon("arrowshape.turn.up.right")
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("manual_continue"))
                    }

                    if accountStore.taskBoardEnabled {
                        Button {
                            presentModal { showingTaskBoard = true }
                        } label: {
                            toolbarIcon("list.bullet.rectangle")
                                .overlay(alignment: .topTrailing) {
                                    if let taskBoard =
                                        auxStores.taskBoardIfCreated {
                                        TaskBoardBadgeView(
                                            taskBoard: taskBoard
                                        )
                                    }
                                }
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("task_board"))
                    }

                    Button {
                        presentModal { showingWorkflows = true }
                    } label: {
                        toolbarIcon("arrow.triangle.branch")
                            .overlay(alignment: .topTrailing) {
                                if let workflowStore =
                                    auxStores.workflowStoreIfCreated {
                                    WorkflowBadgeView(
                                        workflowStore: workflowStore
                                    )
                                }
                            }
                    }
                    .glassIconButton()
                    .accessibilityLabel(accountStore.t("workflows"))

                    if auxStores.sharedSpaceStoreIfCreated?.isEnabled == true {
                        Button {
                            presentModal { showingSharedSpaces = true }
                        } label: {
                            toolbarIcon("folder")
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("shared_spaces"))
                    }

                    Button {
                        presentModal { showingAccountList = true }
                    } label: {
                        toolbarIcon("person.2")
                    }
                    .glassIconButton()
                    .accessibilityLabel(accountStore.t("account_list"))

                    Button(action: openInSafari) {
                        toolbarIcon("safari")
                    }
                    .glassIconButton()
                    .accessibilityLabel(accountStore.t("open_in_safari"))

                    Button {
                        presentModal { showingSettings = true }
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
                    .glassIconButton()
                    .accessibilityLabel(accountStore.t("settings"))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            // Edge fade as an overlay gradient to the toolbar's
            // solid background colour instead of a .mask: a mask
            // forces an offscreen render pass over the scrolling
            // strip every frame on iOS 17; two static gradient
            // quads composite for free and look identical over
            // LegacySurface.fill.
            .overlay {
                HStack(spacing: 0) {
                    LinearGradient(
                        colors: [LegacySurface.fill, .clear],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: 18)
                    Spacer()
                    LinearGradient(
                        colors: [.clear, LegacySurface.fill],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: 18)
                }
                .allowsHitTesting(false)
            }
        }
        .font(.body)
        .padding(.horizontal, 10)
        .frame(height: 56)
        .background(LegacySurface.fill)
        .overlay(alignment: .bottom) {
            NavigationProgressBar(model: webViewStore.progressModel)
        }
    }

    /// Fixed-size toolbar glyph so every glass button renders as
    /// the same circle instead of stretching into an oval.
    private func toolbarIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .frame(width: 20, height: 20)
    }

    private var externalBar: some View {
        HStack(spacing: 14) {
            Image(systemName: "globe")
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(accountStore.t("external_site"))
                    .font(.caption.weight(.semibold))
                Text(selectedNavigationState.currentURL?.host ?? "")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(accountStore.t("back")) {
                goBack()
            }
            .disabled(!selectedNavigationState.canGoBack)
            Button(accountStore.t("return_to_claude")) {
                returnToClaude()
            }
            .fontWeight(.semibold)
            Button(accountStore.t("open_in_safari")) {
                openInSafari()
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassCapsule(tint: Color.orange.opacity(0.55))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var webViewArea: some View {
        // Visible (fallback-resolved) selection, not the raw
        // stored ID: stale/empty stored ID hid the page while
        // the chrome showed the fallback account (fixed8).
        let visibleSelectedID = selectedAccount?.id
        // Read so creation/removal always remounts slots.
        let _ = webViewStore.webViewRevision
        // Body must stay side-effect free: web views are created from
        // onAppear/onChange (ensureActivatedWebViews), never here.
        // Creating a WKWebView + KVO observers during a SwiftUI update
        // pass risks state mutation mid-update and re-entrant layout.
        ZStack {
            // Only accounts with a live page (plus the selected
            // one, which shows progress while creating) get a
            // view slot: the activated set itself is kept for
            // task-board dormant semantics, but mounting a
            // representable slot for every account ever opened
            // made this ZStack grow for the whole launch.
            ForEach(accountStore.accounts.filter {
                activatedAccountIDs.contains($0.id)
                    && (webViewStore.existingWebView(for: $0.id) != nil
                        || $0.id == visibleSelectedID)
            }) { account in
                if let webView = webViewStore.existingWebView(for: account.id) {
                    BrowserWebView(webView: webView,
                                   isActive: account.id == visibleSelectedID)
                        .equatable()
                        // Identity follows the WKWebView instance:
                        // a rebuild (blocked retry, proxy edit,
                        // eviction) must remount the representable
                        // so the replacement enters the view tree
                        // instead of the detached old page staying
                        // on screen. The container in
                        // BrowserWebView also swaps subviews on
                        // instance change, covering address reuse
                        // after the old instance deallocates.
                        .id(ObjectIdentifier(webView))
                        .opacity(account.id == visibleSelectedID ? 1 : 0)
                        .allowsHitTesting(account.id == visibleSelectedID)
                        .accessibilityHidden(account.id != visibleSelectedID)
                } else if account.id == visibleSelectedID {
                    ProgressView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if let account = selectedAccount,
               let blockedReason = webViewStore.loadBlockedReasons[account.id] {
                // First load was withheld fail-closed (unusable
                // proxy / pending-cookie cleanup failure): say
                // why instead of showing a silent blank page.
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text(accountStore.t(blockedReason.localizationKey))
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button(accountStore.t("retry")) {
                            _ = webViewStore.rebuildWebView(for: account)
                        }
                        .buttonStyle(.borderedProminent)
                        Button(accountStore.t("edit_proxy")) {
                            presentModal {
                                editingAccount = account
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    if blockedReason == .cookieCleanupFailed {
                        Button(
                            accountStore.t("cookie_bypass_button"),
                            role: .destructive
                        ) {
                            pendingCookieBypassAccount = account
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .background(LegacySurface.fill, in: RoundedRectangle(cornerRadius: 16))
            } else if let account = selectedAccount,
               webViewStore.terminatedAccountIDs.contains(account.id) {
                // Manual recovery entry. Also shown (with the
                // recovering indicator) when the delegate's
                // watchdog expires on a hung recovery reload,
                // so a stuck blank page always has a way out.
                VStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise.circle").font(.largeTitle)
                    Text(accountStore.t("page_recycled")).font(.subheadline)
                    if webViewStore.recoveringAccountIDs.contains(account.id) {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(accountStore.t("page_recovering"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Button(accountStore.t("reload_now")) { webViewStore.recoverWebView(for: account) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .background(LegacySurface.fill, in: RoundedRectangle(cornerRadius: 16))
            } else if let account = selectedAccount,
               webViewStore.existingWebView(for: account.id) != nil,
               webViewStore.navigationState(for: account.id).currentURL == nil {
                // First navigation still gated/loading: show
                // progress instead of a silent blank page.
                ProgressView()
            } else if let account = selectedAccount,
               webViewStore.recoveringAccountIDs.contains(account.id) {
                // Automatic recovery reload in flight: say so
                // instead of leaving a silent blank page. Small
                // capsule, no buttons -- the watchdog escalates
                // to the manual entry above if it hangs.
                HStack(spacing: 8) {
                    ProgressView()
                    Text(accountStore.t("page_recovering"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(LegacySurface.fill, in: Capsule())
            }
        }
        .overlay(alignment: .bottom) {
            if let account = selectedAccount,
               webViewStore.loadBlockedReasons[account.id] == nil,
               !webViewStore.terminatedAccountIDs.contains(account.id),
               let failure = webViewStore.pageLoadFailures[account.id] {
                // Ordinary navigation failure: a bottom banner,
                // not a centred card, so a page that is still
                // readable underneath (provisional failure keeps
                // the previous page) is not covered; on the blank
                // page a failed first load leaves, the banner is
                // the visible explanation plus retry entry.
                // Dismissible, and cleared by the next navigation
                // start/finish in the store.
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(accountStore.t("page_load_failed"))
                            .font(.subheadline.weight(.semibold))
                        Text(failure.message)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button(accountStore.t("retry")) {
                        webViewStore.retryPageLoad(for: account)
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        webViewStore.dismissPageLoadFailure(
                            accountID: account.id
                        )
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(accountStore.t("dismiss"))
                }
                .padding(12)
                .background(
                    LegacySurface.fill,
                    in: RoundedRectangle(cornerRadius: 16)
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
    }

    /// Floating glass account bar. Each item is a capsule with the
    /// avatar centred inside it: unselected items show only the
    /// circular avatar, the selected item expands to avatar +
    /// display name (email) inside the same capsule, morphing via
    /// the glass selection pill. Nothing hangs below the capsule,
    /// so names are never clipped by it.
    private var accountBar: some View {
        GlassContainer(spacing: 12) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    // HStack, not LazyHStack, for ordinary
                    // account counts: lazy off-screen capsules
                    // are not materialised, so
                    // scrollTo(selected) silently failed when
                    // selection jumped to a far account
                    // (workflow/group switch). Buttons are
                    // Equatable, so building them all does not
                    // re-run their bodies on root redraws.
                    // Very long lists keep LazyHStack and rely
                    // on the scroll retry below.
                    Group {
                        if accountStore.workGroups.count
                            + accountStore.ungroupedAccounts.count
                            <= 32 {
                            HStack(spacing: 6) {
                                accountBarItems
                            }
                        } else {
                            LazyHStack(spacing: 6) {
                                accountBarItems
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .onAppear {
                    if let selectedID =
                        accountStore.selectedAccountID {
                        proxy.scrollTo(
                            "account-\(selectedID.uuidString)",
                            anchor: .center
                        )
                    }
                }
                .onChange(of: accountStore.selectedAccountID) { _, newID in
                    guard let newID else { return }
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
                        proxy.scrollTo(
                            "account-\(newID.uuidString)", anchor: .center
                        )
                    } else {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(
                                "account-\(newID.uuidString)", anchor: .center
                            )
                        }
                    }
                    // LazyHStack (>32 items): the target may
                    // not exist on the first pass; retry once
                    // after it materialises, only if the
                    // selection has not moved on.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.35
                    ) {
                        if accountStore.selectedAccountID == newID,
                           !KeyboardActivityCenter.shared.isVisible {
                            proxy.scrollTo(
                                "account-\(newID.uuidString)",
                                anchor: .center
                            )
                        }
                    }
                }
            }
            .clipShape(Capsule())
            .glassCapsule()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // No bar-wide animation on selection: the scrollTo
        // ease already animates the pill morph in the same
        // transaction, and stacking a second animation on
        // the whole bar made capsules jump/overshoot as the
        // selected item expanded.
    }

    private var addAccountMenu: some View {
        Menu {
            Button {
                addAccountMenuPresented = false
                presentModal { showingAddAccount = true }
            } label: {
                Label(accountStore.t("add_account"), systemImage: "person.badge.plus")
            }
            Button {
                addAccountMenuPresented = false
                presentModal { showingCreateGroup = true }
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
                    .frame(width: 44, height: 44)
                Image(systemName: "plus")
                    .font(.headline)
                    .foregroundColor(.secondary)
            }
            .frame(width: 52, height: 52)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accountStore.t("add_account"))
        // Count the Menu as a modal (scanners pause,
        // external import waits) like the context menus.
        // SwiftUI Menu has no presentation callback, and
        // onAppear inside menu content is unreliable, so
        // detection is tap-based with a bounded self-heal:
        // choosing an item clears it immediately (the
        // sheet takes over the modal accounting), tapping
        // outside clears it within 20s, and backgrounding
        // clears it at once. A menu held open past 20s
        // resumes scanners behind it -- the bounded
        // trade-off for never sticking modal-true.
        .simultaneousGesture(
            TapGesture().onEnded {
                addAccountMenuPresented = true
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 20
                ) {
                    addAccountMenuPresented = false
                }
            }
        )
    }

    @ViewBuilder
    private var accountBarItems: some View {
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

    private func noteContextMenuPresented(
        id: String, _ presented: Bool
    ) {
        if presented {
            presentedContextMenuIDs.insert(id)
        } else {
            presentedContextMenuIDs.remove(id)
        }
    }

    private func groupButton(for group: WorkGroup) -> some View {
        GroupBarButtonView(
            group: group,
            members: accountStore.members(of: group),
            containsSelected: group.memberIDs.contains(
                accountStore.selectedAccountID ?? UUID()
            ),
            namespace: accountBarNamespace,
            onOpen: { presentModal { openedGroupID = group.id } },
            onSelect: { selectAccount($0) },
            onContextMenuPresentedChanged: {
                noteContextMenuPresented(
                    id: "group-\(group.id.uuidString)", $0
                )
            }
        )
        .equatable()
    }

    private func accountButton(for account: Account) -> some View {
        AccountBarButtonView(
            store: accountStore,
            account: account,
            isSelected: account.id
                == accountStore.selectedAccountID,
            loadBlocked: webViewStore
                .loadBlockedReasons[account.id] != nil,
            proxyRevision: accountStore.proxyRevision,
            outcomeRevision: ProxyOutcomeStore.revision,
            statusRefreshTick: statusRefreshTick,
            terminated: webViewStore
                .terminatedAccountIDs.contains(account.id),
            recovering: webViewStore
                .recoveringAccountIDs.contains(account.id),
            pageLoadFailed: webViewStore
                .pageLoadFailures[account.id] != nil,
            loginState: accountStore.loginStates[account.id]
                ?? .unknown,
            avatarCacheVersion: accountStore.avatarCacheVersion,
            languageMode: accountStore.languageMode,
            sharedSpacesEnabled: auxStores.sharedSpaceStoreIfCreated?.isEnabled ?? false,
            namespace: accountBarNamespace,
            onSelect: { selectAccount(account) },
            onOpenSharedSpaces: {
                presentModal { showingSharedSpaces = true }
            },
            onEdit: {
                presentModal { editingAccount = account }
            },
            onDelete: {
                presentModal { deletingAccount = account }
            },
            onContextMenuPresentedChanged: {
                noteContextMenuPresented(
                    id: "account-\(account.id.uuidString)", $0
                )
            }
        )
        .equatable()
    }

    // MARK: - Empty / failure states

    private var emptyView: some View {
        VStack(spacing: 18) {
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
                presentModal { showingAddAccount = true }
            } label: {
                Label(accountStore.t("add_account"), systemImage: "plus")
                    .frame(maxWidth: 280)
            }
            .glassProminentButton()
            CredentialActionsView(store: accountStore, showExport: false) { created in
                if let first = created.first {
                    activateAccountID(first.id)
                }
            }
            Button {
                presentModal { showingSettings = true }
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

    /// Waits for the keyboard/modal/foreground gate to
    /// clear, then syncs (theme included). Replaced on
    /// every theme change; bounded at ~2 minutes so a
    /// modal left up indefinitely does not park the sync
    /// forever -- the next sync trigger (selection,
    /// foreground, modal dismissal) re-derives it anyway.
    private func scheduleDeferredThemeSync() {
        auxStores.themeSyncTask?.cancel()
        auxStores.themeSyncTask = Task { @MainActor in
            for _ in 0..<240 {
                if Task.isCancelled { return }
                if !KeyboardActivityCenter.shared
                        .shouldDeferPageWork,
                   !anyModalPresented,
                   !showingExternalImport {
                    syncWebViewStore()
                    return
                }
                try? await Task.sleep(
                    nanoseconds: 500_000_000
                )
            }
        }
    }

    private func syncWebViewStore() {
        webViewStore.themeDark = effectiveDark
        webViewStore.autoApproveLevel = accountStore.autoApproveLevel
        // Visible account (selectedAccount falls back to the
        // first account), so published navigation state and
        // probe/auto-approve targeting match what is on screen.
        webViewStore.selectedAccountID = accountStore.selectedAccount?.id
        webViewStore.taskBoardEnabled = accountStore.taskBoardEnabled
        webViewStore.languageMode = accountStore.languageMode
    }

    private func activateAccountID(_ id: UUID) {
        activatedAccountOrder.removeAll { $0 == id }
        activatedAccountOrder.append(id)
        if activatedAccountOrder.count > 24 {
            activatedAccountOrder.removeFirst(
                activatedAccountOrder.count - 24
            )
        }
        activatedAccountIDs = Set(activatedAccountOrder)
    }

    private func activateAccountIDs(_ ids: [UUID]) {
        for id in ids { activateAccountID(id) }
    }

    private func openThread(account: Account, url: URL?) {
        selectAccount(account)
        if let url {
            webViewStore.load(accountID: account.id, url: url)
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
        // view unless a proxy change tore it down as stale (see
        // invalidateStaleProxyWebViews); webView(for:) still
        // checks the proxy fingerprint on selection as a backstop.
        guard let selectedAccount else { return }
        _ = webViewStore.webView(for: selectedAccount)
    }

    /// Identity detection trigger shared by page-finish, account
    /// switch and return-to-foreground. Rate limiting lives in
    /// WebViewStore; a detected identity is applied and persisted
    /// by the store.
    private func probeIdentity(accountID: UUID) {
        Self.scheduleProbe(
            accountID: accountID,
            store: accountStore, webStore: webViewStore,
            aux: auxStores
        )
    }

    /// One identity+avatar probe chain at a time, latest
    /// wins: rapid account switching (or a page finish
    /// landing mid-chain) cancels the previous chain
    /// instead of stacking DOM scans in pages the user
    /// already left. Cancellation is checked between the
    /// phases and before applying results; JS already
    /// evaluated may finish, but its result is dropped.
    @MainActor
    private static func scheduleProbe(
        accountID: UUID,
        store: AccountStore,
        webStore: WebViewStore,
        aux: ContentAuxStores
    ) {
        aux.probeTask?.cancel()
        aux.probeTask = Task { @MainActor in
            await probeAndApplyIdentity(
                accountID: accountID, store: store, webStore: webStore
            )
            guard !Task.isCancelled else { return }
            await probeAndApplyAvatar(
                accountID: accountID, store: store, webStore: webStore
            )
        }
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
        guard let fetched = await webStore.probeAssistantAvatar(
            account: account,
            knownURLHash: account.autoAvatarURLHash,
            hasCachedImage: hasCachedImage,
            currentAccount: {
                store.accounts.first(where: { $0.id == accountID })
            }
        ) else {
            return
        }
        guard !Task.isCancelled else { return }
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
        guard let account = store.accounts.first(where: { $0.id == accountID })
        else { return }
        let outcome = await webStore.probeIdentity(
            accountID: accountID,
            alreadyKnown: account.identity != nil
        )
        guard !Task.isCancelled else { return }
        if case .detected(let identity) = outcome {
            store.applyDetectedIdentity(id: accountID, identity: identity)
        }
    }

    private func selectAccount(_ account: Account) {
        activateAccountID(account.id)
        // Web-view store first (see workflow onSelectAccount),
        // then the account store, then create/load.
        webViewStore.selectedAccountID = account.id
        accountStore.selectAccount(id: account.id)
        ensureActivatedWebViews()
        accountStore.refreshLoginState(id: account.id)
    }

    private func deleteAccount(_ account: Account) {
        if accountStore.selectedAccountID == account.id,
           let replacement = accountStore.accounts.first(where: { $0.id != account.id }) {
            activateAccountID(replacement.id)
            webViewStore.selectedAccountID = replacement.id
        }
        activatedAccountOrder.removeAll { $0 == account.id }
        activatedAccountIDs = Set(activatedAccountOrder)
        // Full teardown, not just the live web view: resume/
        // recent/identity/avatar traces go too.
        webViewStore.forgetAccount(id: account.id)
        accountStore.deleteAccount(id: account.id)
        ensureActivatedWebViews()
    }

    private func goBack() {
        guard let selectedAccount else { return }
        webViewStore.existingWebView(for: selectedAccount.id)?.goBack()
    }

    private func goForward() {
        guard let selectedAccount else { return }
        webViewStore.existingWebView(for: selectedAccount.id)?.goForward()
    }

    private func reload() {
        guard let selectedAccount else { return }
        webViewStore.reloadPage(for: selectedAccount)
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
        // Safari has none of this account's proxy/cookie
        // isolation: opening there exposes the real egress IP
        // and lands signed-out. For a proxied, forceProxy, or
        // currently load-blocked account that silently undoes
        // the protection the account was configured with, so
        // warn and confirm first. Direct accounts open at once.
        if let account = selectedAccount,
           account.forceProxy || account.proxySettings != nil
            || webViewStore.loadBlockedReasons[account.id] != nil {
            safariWarningURL = url
        } else {
            openURL(url)
        }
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

    /// Feed authorization re-check, run at every stage
    /// boundary (start, payload built, before attach,
    /// after attach): the space/binding/entries/target
    /// account may all change while the payload builds
    /// off-main or the file streams into the page, and
    /// feeding a target that is no longer bound -- or
    /// whose account was deleted -- must not proceed.
    private func feedBindingStillValid(
        spaceID: UUID, entryIDs: [UUID], targetID: UUID
    ) -> Bool {
        guard sharedSpaceStore.canUse(
                  spaceID: spaceID, accountID: targetID
              ),
              sharedSpaceStore.space(id: spaceID) != nil,
              accountStore.accounts.contains(
                  where: { $0.id == targetID }
              ) else {
            return false
        }
        let presentIDs = Set(
            sharedSpaceStore.entries(for: spaceID).map(\.id)
        )
        return entryIDs.allSatisfy { presentIDs.contains($0) }
    }

    /// Shows a feed outcome notice once no other modal is
    /// up (and after the shared-spaces sheet's dismissal
    /// animation): setting feedNotice under a sheet raced
    /// its presentation and the outcome could be lost.
    /// Latest notice wins; bounded wait, then it sets
    /// anyway so the outcome is never silently dropped.
    private func presentFeedNotice(_ notice: FeedNotice) {
        auxStores.feedNoticeTask?.cancel()
        auxStores.feedNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            for _ in 0..<1200 {
                if Task.isCancelled { return }
                if !otherModalPresented,
                   !showingExternalImport,
                   auxStores.workflowStoreIfCreated?.saveError == nil {
                    feedNotice = notice
                    return
                }
                try? await Task.sleep(
                    nanoseconds: 500_000_000
                )
            }
            if !Task.isCancelled {
                feedNotice = notice
            }
        }
    }

    /// Shared-space feed: re-validate the locked binding, switch to
    /// the target account, attach via JS (never auto-send), and fall
    /// back to share/clipboard/manual picking with the file staged in
    /// Documents/SharedSpaceFeed for the page's own file picker.
    private func performFeed(spaceID: UUID, entryIDs: [UUID], target: Account) {
        showingSharedSpaces = false
        // One feed at a time: a second feed interleaving
        // account switches, clipboard writes and notices
        // with the first corrupted both outcomes.
        guard !feedInFlight else {
            presentFeedNotice(FeedNotice(
                title: accountStore.t("shared_spaces"),
                message: accountStore.t("space_feed_failed")
            ))
            return
        }
        guard feedBindingStillValid(
            spaceID: spaceID, entryIDs: entryIDs,
            targetID: target.id
        ) else {
            presentFeedNotice(FeedNotice(
                title: accountStore.t("shared_spaces"),
                message: accountStore.t("space_not_bound")
            ))
            return
        }
        let entries = sharedSpaceStore.entries(for: spaceID)
            .filter { entryIDs.contains($0.id) }
        guard !entries.isEmpty else { return }
        let prompt = accountStore.t("space_handoff_prompt")
            + "\n"
            + entries.map(\.fileName).joined(separator: "\n")
        // Clipboard ownership: only write the handoff
        // prompt if the user has not copied something else
        // while the payload built / file attached. Their
        // newer copy wins over our prompt.
        let pasteboardChangeCount =
            UIPasteboard.general.changeCount
        func writePromptToClipboardIfUnchanged() {
            if UIPasteboard.general.changeCount
                == pasteboardChangeCount {
                UIPasteboard.general.string = prompt
            }
        }
        feedInFlight = true
        feedTargetAccountID = target.id
        // Selection when the feed started. The payload build
        // below awaits off-main; if the user switches
        // accounts meanwhile, that switch is theirs -- the
        // feed must not yank them back to the target when
        // the payload lands.
        let selectionAtStart = accountStore.selectedAccountID
        // Payload build (file reads / ZIP) runs off the main thread;
        // account switch and UI updates stay on the main actor.
        auxStores.feedTask = Task { @MainActor in
            defer {
                feedInFlight = false
                feedTargetAccountID = nil
            }
            let payload: SharedSpaceStore.FeedPayload
            switch await sharedSpaceStore.prepareFeedPayloadOutcome(
                spaceID: spaceID,
                entryIDs: entryIDs,
                handoffPrompt: prompt
            ) {
            case .payload(let prepared):
                payload = prepared
            case .cancelled:
                // Cancelled is not a failure: no notice, no
                // account switch, no clipboard write.
                return
            case .unavailable:
                if !Task.isCancelled {
                    presentFeedNotice(FeedNotice(
                        title: accountStore.t("shared_spaces"),
                        message: accountStore.t("space_feed_unavailable")
                    ))
                }
                return
            }
            guard !Task.isCancelled else { return }
            // The binding/space/entries/target may have
            // changed while the payload was building
            // off-main: never feed a target that is no
            // longer bound to this space. Re-fetch the
            // target account value too -- the captured one
            // may carry a stale proxy/name.
            guard feedBindingStillValid(
                      spaceID: spaceID, entryIDs: entryIDs,
                      targetID: target.id
                  ),
                  let currentTarget = accountStore.accounts
                      .first(where: { $0.id == target.id })
            else {
                presentFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_not_bound"),
                    stagedURL: payload.stagedURL
                ))
                return
            }
            // The user moved while the payload built and is
            // not on the target: do not switch them back.
            // The staged file stays available for manual
            // picking; the notice says the feed did not run
            // (not "not bound" -- the binding is fine).
            // Staying put, or having moved onto the target
            // themselves, proceeds as before.
            guard accountStore.selectedAccountID
                    == selectionAtStart
                    || accountStore.selectedAccountID
                        == target.id
            else {
                presentFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_failed"),
                    stagedURL: payload.stagedURL
                ))
                return
            }
            selectAccount(currentTarget)
            let isImage = entries.count == 1 && entries.first?.kind == .image
            guard let data = payload.data else {
                // Over the in-page limit: manual path with staged file.
                writePromptToClipboardIfUnchanged()
                presentFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_too_large"),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                ))
                return
            }
            // Let the target account page settle after the switch.
            try? await Task.sleep(nanoseconds: 800_000_000)
            // Final gate immediately before attaching: not
            // cancelled, still bound, and the target is
            // still the account in front (the user did not
            // switch away during the settle).
            let bindingStillValid = feedBindingStillValid(
                spaceID: spaceID, entryIDs: entryIDs,
                targetID: target.id
            )
            guard !Task.isCancelled,
                  bindingStillValid,
                  accountStore.selectedAccountID == target.id
            else {
                if !Task.isCancelled {
                    // Accurate reason: binding revoked vs
                    // the user switching away during the
                    // settle are different failures.
                    presentFeedNotice(FeedNotice(
                        title: accountStore.t("shared_spaces"),
                        message: accountStore.t(
                            bindingStillValid
                                ? "space_feed_failed"
                                : "space_not_bound"
                        ),
                        stagedURL: payload.stagedURL,
                        stagedIsImage: isImage
                    ))
                }
                return
            }
            let urlBeforeFeed = webViewStore
                .existingWebView(for: target.id)?.url
            let verdict = await webViewStore.feedFile(
                accountID: target.id,
                fileName: payload.fileName,
                mimeType: payload.mimeType,
                data: data
            )
            guard !Task.isCancelled else { return }
            // Post-attach re-validation: a verdict is only
            // a success if the binding still holds, the
            // target is still in front, and the page did
            // not navigate away under the attachment (a
            // navigation after assemble loses the file
            // while feedFile still reports its verdict).
            // The file may already be attached in the page
            // if the binding was revoked mid-stream; that
            // cannot be undone from here (feedFile owns
            // the page side), but the clipboard is not
            // clobbered and success is not claimed.
            let urlAfterFeed = webViewStore
                .existingWebView(for: target.id)?.url
            let stillValid = feedBindingStillValid(
                    spaceID: spaceID, entryIDs: entryIDs,
                    targetID: target.id
                )
                && accountStore.selectedAccountID == target.id
                && (urlBeforeFeed == nil
                    || urlAfterFeed == urlBeforeFeed)
            if verdict != nil, stillValid {
                // Handoff prompt goes to the clipboard for
                // the user to paste; feeding itself never
                // fills or sends text.
                writePromptToClipboardIfUnchanged()
                // Staged copy no longer needed: remove it
                // now instead of leaving it for the staged
                // prune to find a day later.
                if let stagedURL = payload.stagedURL {
                    DispatchQueue.global(qos: .utility).async {
                        try? FileManager.default.removeItem(
                            at: stagedURL
                        )
                    }
                }
                presentFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_attached")
                ))
            } else {
                presentFeedNotice(FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t(
                        stillValid
                            ? "space_feed_failed"
                            : "space_not_bound"
                    ),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                ))
            }
        }
    }

    private func checkUpdatesIfDue() {
        guard accountStore.updateCheckDue else { return }
        let account = accountStore.selectedAccount
        // No selected account but a force-proxy account
        // exists: a direct check would bypass the proxy the
        // user forced (real-IP leak), and there is no
        // selected pairing to route through. Skip without
        // stamping the check time, so selecting an account
        // retries promptly. (No accounts at all is the one
        // direct case: nothing to honour, fresh install.)
        guard account != nil
                || !accountStore.accounts.contains(
                    where: \.forceProxy
                ) else { return }
        UpdateChecker.check(account: account) { [accountStore] info in
            MainActor.assumeIsolated {
                accountStore.noteUpdateCheck(info: info)
            }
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
            .glassCapsule(tint: Color.accentColor.opacity(0.55))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

/// Workflow save-error alert, counted into
/// ContentView.anyModalPresented and queued behind other
/// modals: previously it presented (or silently failed
/// to present) over sheets, external import could race
/// it, and injected scanners kept running behind it.
/// `canPresent` excludes this alert itself; when another
/// modal opens over it the binding drops, the error
/// stays queued, and it re-presents when the modal
/// clears.
///
/// The store is optional so the root dialog chain never
/// constructs it during body evaluation. The alert itself
/// is always attached (a conditional branch around the
/// whole root content would remount the web-view area when
/// the store lands); a zero-size background observer owns
/// the store subscription and reports presentation flips,
/// which re-render the root and re-derive the binding. A
/// save error already present at creation presents as
/// soon as the observer appears.
private struct WorkflowSaveErrorAlertGate: ViewModifier {
    var workflowStore: WorkflowStore?
    let accountStore: AccountStore
    var canPresent: Bool
    var onPresentedChanged: (Bool) -> Void

    private var isPresented: Bool {
        workflowStore?.saveError != nil && canPresent
    }

    func body(content: Content) -> some View {
        content
            .alert(
                accountStore.t("workflows"),
                isPresented: Binding(
                    get: { isPresented },
                    set: { if !$0 { workflowStore?.saveError = nil } }
                )
            ) {
                Button(accountStore.t("ok"), role: .cancel) {
                    workflowStore?.saveError = nil
                }
            } message: {
                Text(accountStore.t(
                    workflowStore?.saveError ?? "save_failed"
                ))
            }
            .background {
                if let workflowStore {
                    WorkflowSaveErrorObserver(
                        workflowStore: workflowStore,
                        canPresent: canPresent,
                        onPresentedChanged: onPresentedChanged
                    )
                }
            }
            .onChange(of: isPresented) { _, presented in
                onPresentedChanged(presented)
            }
    }
}

/// Zero-size observer for the workflow save error; see
/// WorkflowSaveErrorAlertGate.
private struct WorkflowSaveErrorObserver: View {
    @ObservedObject var workflowStore: WorkflowStore
    var canPresent: Bool
    var onPresentedChanged: (Bool) -> Void

    private var isPresented: Bool {
        workflowStore.saveError != nil && canPresent
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: isPresented) { _, presented in
                onPresentedChanged(presented)
            }
            .onAppear {
                if isPresented {
                    onPresentedChanged(true)
                }
            }
            .onDisappear {
                onPresentedChanged(false)
            }
    }
}

/// Account-bar capsule as an Equatable subview: ContentView
/// observes the whole AccountStore (selection, sheets,
/// dialogs all read it), so every publish re-ran every
/// account button's body. Now the body only re-runs when
/// this account's own inputs change, and it performs no
/// Keychain/outcome/avatar-file work at all: proxy health
/// is computed detached and cached (see displayedProxyHealth),
/// the avatar loads asynchronously behind a letter
/// placeholder (see AccountBarAvatarView).
/// Every value the body derives the status dot / avatar
/// from is an input -- proxy revision, test-outcome
/// revision, the status-refresh tick, load-blocked,
/// terminated / recovering / page-load-failed, login
/// state and the avatar cache version -- so a flip in any
/// of them re-derives the dot immediately instead of
/// waiting for an unrelated publish. Closures are
/// excluded from equality (they capture the same actions
/// every render). The avatar no longer observes the store
/// itself; loginState/avatarCacheVersion inputs are what
/// keep its dot/image live.
private struct AccountBarButtonView: View, Equatable {
    let store: AccountStore
    let account: Account
    let isSelected: Bool
    let loadBlocked: Bool
    let proxyRevision: Int
    let outcomeRevision: Int
    let statusRefreshTick: Int
    let terminated: Bool
    let recovering: Bool
    let pageLoadFailed: Bool
    let loginState: LoginState
    let avatarCacheVersion: Int
    let languageMode: LanguageMode
    let sharedSpacesEnabled: Bool
    let namespace: Namespace.ID
    var onSelect: () -> Void
    var onOpenSharedSpaces: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void
    var onContextMenuPresentedChanged: (Bool) -> Void

    /// Last asynchronously computed proxy health, keyed by
    /// the configuration it was computed for. Internal state,
    /// deliberately excluded from equality below.
    @State private var cachedHealth: CachedProxyHealth?
    /// Supersedes in-flight health computations (the old
    /// .task(id:) cancellation): only the latest
    /// generation may write cachedHealth, so a slow stale
    /// verdict never overwrites a fresher one.
    @State private var healthRefreshGeneration = 0

    private struct CachedProxyHealth {
        var configKey: String
        var health: ProxyHealth
    }

    static func == (
        lhs: AccountBarButtonView, rhs: AccountBarButtonView
    ) -> Bool {
        lhs.store === rhs.store
            && lhs.account == rhs.account
            && lhs.isSelected == rhs.isSelected
            && lhs.loadBlocked == rhs.loadBlocked
            && lhs.proxyRevision == rhs.proxyRevision
            && lhs.outcomeRevision == rhs.outcomeRevision
            && lhs.statusRefreshTick == rhs.statusRefreshTick
            && lhs.terminated == rhs.terminated
            && lhs.recovering == rhs.recovering
            && lhs.pageLoadFailed == rhs.pageLoadFailed
            && lhs.loginState == rhs.loginState
            && lhs.avatarCacheVersion == rhs.avatarCacheVersion
            && lhs.languageMode == rhs.languageMode
            && lhs.sharedSpacesEnabled == rhs.sharedSpacesEnabled
            && lhs.namespace == rhs.namespace
    }

    private func t(_ key: String) -> String {
        L10n.text(key, language: languageMode)
    }

    /// Identity of the proxy configuration health is derived
    /// from: account, endpoint, forceProxy and the proxy
    /// revision (which bumps on password-only changes the
    /// endpoint fields cannot see).
    private var healthConfigKey: String {
        [
            account.id.uuidString,
            String(proxyRevision),
            account.forceProxy ? "1" : "0",
            account.proxySettings?.scheme.rawValue ?? "-",
            account.proxySettings?.host ?? "-",
            String(account.proxySettings?.port ?? 0),
            account.proxySettings?.username ?? "-"
        ].joined(separator: "|")
    }

    /// Config identity plus the refresh triggers that do not
    /// change the configuration (a recorded test outcome, the
    /// foreground/modal-dismiss tick, a live load-block).
    private var healthRefreshKey: String {
        healthConfigKey
            + "|\(outcomeRevision)|\(statusRefreshTick)"
            + "|\(loadBlocked ? 1 : 0)"
    }

    /// Health shown by the dot, derived without touching the
    /// Keychain or the outcome store in body. Fail-closed
    /// display semantics are preserved: a live load-block and
    /// forceProxy-with-no-proxy are .blocked immediately; a
    /// configured proxy whose async verdict has not landed
    /// for the *current* configuration shows .blocked --
    /// never the gray "direct" dot and never a stale green
    /// from a previous endpoint/password. A refresh for the
    /// same configuration (outcome recorded, foreground tick)
    /// keeps showing the cached verdict until the new one
    /// lands, so the dot does not flash blocked on every
    /// foreground.
    private var displayedProxyHealth: ProxyHealth {
        if loadBlocked { return .blocked }
        guard account.proxySettings != nil else {
            return account.forceProxy ? .blocked : .notConfigured
        }
        if let cachedHealth,
           cachedHealth.configKey == healthConfigKey {
            return cachedHealth.health
        }
        return .blocked
    }

    /// Off-main health computation (P1-3, GCD not
    /// Task.detached): both credential/outcome stores are
    /// lock-guarded and designed for off-main reads, so the
    /// Keychain lookup never blocks a body pass. Called on
    /// appear and whenever healthRefreshKey flips; a
    /// superseded generation's result is dropped.
    private func refreshProxyHealth() {
        healthRefreshGeneration += 1
        let generation = healthRefreshGeneration
        guard !loadBlocked,
              let settings = account.proxySettings else {
            return
        }
        let accountID = account.id
        let forceProxy = account.forceProxy
        let configKey = healthConfigKey
        DispatchQueue.global(qos: .utility).async {
            let health = ProxySettings.health(
                settings: settings,
                forceProxy: forceProxy,
                passwordState: ProxyCredentialStore
                    .passwordState(for: accountID),
                outcomes: ProxyOutcomeStore
                    .outcomes(for: accountID)
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard healthRefreshGeneration == generation
                    else { return }
                    cachedHealth = CachedProxyHealth(
                        configKey: configKey, health: health
                    )
                }
            }
        }
    }

    var body: some View {
        // Proxy health drives the dot; see
        // displayedProxyHealth for the fail-closed,
        // no-Keychain-in-body derivation.
        let proxyHealth = displayedProxyHealth
        let proxyDotColor: Color
        switch proxyHealth {
        case .notConfigured:
            proxyDotColor = Color.gray.opacity(0.6)
        case .configuredUntested:
            proxyDotColor = .blue
        case .usable:
            proxyDotColor = Color(red: 0.20, green: 0.78, blue: 0.35)
        case .suspiciousDirectMatch:
            proxyDotColor = .orange
        case .unusable:
            proxyDotColor = .red
        case .blocked:
            proxyDotColor = Color(red: 0.55, green: 0.05, blue: 0.05)
        }
        let proxyDotLabel = t(proxyHealth.localizationKey)
        return Button(action: onSelect) {
            HStack(spacing: isSelected ? 8 : 0) {
                AccountBarAvatarView(
                    store: store, account: account,
                    loginState: loginState,
                    avatarCacheVersion: avatarCacheVersion,
                    size: 44
                )
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(proxyDotColor)
                        .frame(width: 10, height: 10)
                        .overlay(
                            Circle().stroke(
                                Color.black.opacity(0.35),
                                lineWidth: 1
                            )
                        )
                        .accessibilityLabel(proxyDotLabel)
                }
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
            .frame(height: 52)
            .contentShape(Capsule())
            .glassSelectionPill(
                isSelected: isSelected,
                tint: account.color,
                in: namespace
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(account.displayName), " + proxyDotLabel
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Group {
                if sharedSpacesEnabled {
                    Button(action: onOpenSharedSpaces) {
                        Label(
                            t("shared_spaces"),
                            systemImage: "folder"
                        )
                    }
                }
                Button(action: onEdit) {
                    Label(
                        t("edit_account"),
                        systemImage: "pencil"
                    )
                }
                Button(role: .destructive, action: onDelete) {
                    Label(
                        t("delete_account"),
                        systemImage: "trash"
                    )
                }
            }
            // Menu up: pause injected scanners behind it
            // (counted into ContentView.anyModalPresented).
            .onAppear { onContextMenuPresentedChanged(true) }
            .onDisappear { onContextMenuPresentedChanged(false) }
        }
        .onAppear { refreshProxyHealth() }
        .onChange(of: healthRefreshKey) { _, _ in
            refreshProxyHealth()
        }
    }
}

/// In-memory avatar images already loaded for the account
/// bar, keyed by the content-addressed avatar file name.
/// Body reads are dictionary lookups only -- no file stat,
/// read or decode -- so a re-created button shows the image
/// immediately instead of flashing the letter placeholder.
/// Main-actor confined like every view body that reads it.
@MainActor
private enum AccountBarAvatarCache {
    private static var images: [String: UIImage] = [:]

    static func image(for fileName: String) -> UIImage? {
        images[fileName]
    }

    static func store(_ image: UIImage?, for fileName: String) {
        guard let image else { return }
        if images.count >= 96 {
            images.removeAll()
        }
        images[fileName] = image
    }
}

/// Account-bar avatar with no synchronous file/decode work
/// in body: the letter placeholder (or the in-memory cached
/// image) renders first, then a task loads through the
/// store's existing cache/downsample path -- which itself
/// decodes large files off-main and bumps
/// avatarCacheVersion when they land, re-keying this load.
/// Login state is an input, not a store read, matching the
/// Equatable button that hosts this view.
private struct AccountBarAvatarView: View {
    let store: AccountStore
    let account: Account
    let loginState: LoginState
    let avatarCacheVersion: Int
    var size: CGFloat = 44

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String?

    private var loadKey: String {
        "\(account.id.uuidString)"
            + "|\(account.avatarImageFileName ?? "")"
            + "|\(avatarCacheVersion)"
    }

    private var displayedImage: UIImage? {
        if loadedKey == loadKey, let loadedImage {
            return loadedImage
        }
        if let fileName = account.avatarImageFileName {
            return AccountBarAvatarCache.image(for: fileName)
        }
        return nil
    }

    var body: some View {
        ZStack {
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                account.color
                Text(account.avatarDisplayText)
                    .font(.system(
                        size: size * 0.42, weight: .semibold
                    ))
                    .foregroundColor(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            loginDot
        }
        .onAppear { loadAvatar() }
        .onChange(of: loadKey) { _, _ in loadAvatar() }
    }

    /// GCD, not a per-tile .task (P1-4): N account tiles
    /// used to create N Tasks on the first frame. The
    /// main-queue hop keeps the placeholder/cache frame
    /// first, exactly as the old Task.yield did; the
    /// loadKey re-checks drop a load superseded by an
    /// account/avatar/cache-version change, as the old
    /// cancellation checks did.
    private func loadAvatar() {
        let key = loadKey
        guard let fileName = account.avatarImageFileName
        else {
            loadedImage = nil
            loadedKey = key
            return
        }
        let avatarStore = store
        let avatarAccount = account
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard loadKey == key else { return }
                let image = avatarStore.avatarImage(
                    for: avatarAccount
                )
                AccountBarAvatarCache.store(image, for: fileName)
                guard loadKey == key else { return }
                loadedImage = image
                loadedKey = key
            }
        }
    }

    @ViewBuilder
    private var loginDot: some View {
        switch loginState {
        case .loggedIn:
            Circle()
                .fill(Color(red: 0.20, green: 0.78, blue: 0.35))
                .frame(width: 11, height: 11)
                .overlay(
                    Circle().stroke(
                        Color(.systemBackground), lineWidth: 2
                    )
                )
        case .loggedOut:
            Circle()
                .fill(Color.secondary.opacity(0.55))
                .frame(width: 11, height: 11)
                .overlay(
                    Circle().stroke(
                        Color(.systemBackground), lineWidth: 2
                    )
                )
        case .unknown:
            Circle()
                .fill(Color.orange.opacity(0.85))
                .frame(width: 11, height: 11)
                .overlay(
                    Circle().stroke(
                        Color(.systemBackground), lineWidth: 2
                    )
                )
        }
    }
}

/// Group capsule, Equatable for the same reason as
/// AccountBarButtonView.
private struct GroupBarButtonView: View, Equatable {
    let group: WorkGroup
    let members: [Account]
    let containsSelected: Bool
    let namespace: Namespace.ID
    var onOpen: () -> Void
    var onSelect: (Account) -> Void
    var onContextMenuPresentedChanged: (Bool) -> Void

    static func == (
        lhs: GroupBarButtonView, rhs: GroupBarButtonView
    ) -> Bool {
        lhs.group == rhs.group
            && lhs.members == rhs.members
            && lhs.containsSelected == rhs.containsSelected
            && lhs.namespace == rhs.namespace
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: containsSelected ? 8 : 0) {
                WorkGroupAvatarView(
                    group: group, size: 44, circular: true
                )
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
            .frame(height: 52)
            .contentShape(Capsule())
            .glassSelectionPill(
                isSelected: containsSelected,
                tint: Color(hex: group.colorHex),
                in: namespace
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(group.name)
        .contextMenu {
            Group {
                ForEach(members) { account in
                    Button {
                        onSelect(account)
                    } label: {
                        Label(
                            account.displayName,
                            systemImage: "person"
                        )
                    }
                }
            }
            .onAppear { onContextMenuPresentedChanged(true) }
            .onDisappear { onContextMenuPresentedChanged(false) }
        }
    }
}


/// Owns the CredentialImportInbox observation so its
/// publishes do not redraw ContentView's whole tree; the
/// callback only presents the import sheet when possible.
private struct CredentialInboxObserver: ViewModifier {
    @ObservedObject private var inbox = CredentialImportInbox.shared
    var onPending: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: inbox.pendingURL) { _, _ in
            onPending()
        }
    }
}
