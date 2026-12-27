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
    @State private var feedNotice: FeedNotice?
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

    private var effectiveDark: Bool {
        switch accountStore.themeMode {
        case .dark: return true
        case .light: return false
        case .system: return systemColorScheme == .dark
        }
    }

    var body: some View {
        withDialogs(withSheets(withLifecycle(rootContent)))
            .environment(\.liquidGlassEnabled, accountStore.liquidGlassEnabled)
            .background {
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
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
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
                    activatedAccountIDs.insert(selected.id)
                }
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
                webViewStore.onPageFinished = { [weak store, weak webStore] accountID in
                    store?.refreshLoginState(id: accountID)
                    // Detect the registered email/phone for display,
                    // then the assistant avatar -- serially, in one
                    // task. They used to run as two parallel tasks
                    // evaluating heavy DOM scans in the same page at
                    // the same time, competing with each other (and
                    // the keyboard) on page finish. Rate limiting
                    // lives in WebViewStore.
                    Task { @MainActor in
                        guard let store, let webStore else { return }
                        await Self.probeAndApplyIdentity(
                            accountID: accountID, store: store, webStore: webStore
                        )
                        await Self.probeAndApplyAvatar(
                            accountID: accountID, store: store, webStore: webStore
                        )
                    }
                }
                checkUpdatesIfDue()
            }
            .task {
                // Let the first web view finish creating/loading before
                // touching per-account cookie stores for login dots.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                accountStore.refreshLoginStates()
            }
            .onChange(of: accountStore.selectedAccountID) { _, newID in
                if let newID {
                    activatedAccountIDs.insert(newID)
                }
                syncWebViewStore()
                ensureActivatedWebViews()
                if let newID {
                    // Defer the identity/avatar DOM scans past the
                    // switch + account-bar animation: running them
                    // in the same turn as the tap competed with the
                    // page swap for the main thread and the new
                    // page's JS. A rapid re-switch supersedes this
                    // probe (selection re-checked after the wait).
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        if accountStore.selectedAccountID == newID,
                           scenePhase == .active {
                            probeIdentity(accountID: newID)
                        }
                    }
                }
            }
            .onChange(of: accountStore.accounts.map(\.id)) { _, _ in
                ensureActivatedWebViews()
            }
            .onChange(of: effectiveDark) { _, _ in
                syncWebViewStore()
            }
            .onChange(of: accountStore.autoApproveLevel) { _, _ in
                syncWebViewStore()
            }
            .onChange(of: accountStore.taskBoardEnabled) { _, _ in
                syncWebViewStore()
            }
            .onChange(of: accountStore.languageMode) { _, _ in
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
                // Workflow scheduling pauses in the background and
                // resumes on return; nothing runs while frozen.
                workflowStore.setForeground(phase == .active)
                if phase != .active {
                    webViewStore.pauseAllMedia()
                }
                if phase == .active, let selectedID = accountStore.selectedAccountID {
                    // Let the page recover first; probing immediately
                    // competes with WebContent restart after backgrounding.
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if scenePhase == .active { probeIdentity(accountID: selectedID) }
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
                ensureActivatedWebViews()
            }
            .task(id: accountStore.taskBoardEnabled) {
                // Foreground-only task-board polling. Single owner:
                // TaskBoardView does not poll (it refreshes once on
                // open), so accounts are probed once per cycle
                // whether or not the sheet is up.
                guard accountStore.taskBoardEnabled else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    if accountStore.taskBoardEnabled, scenePhase == .active,
                       !KeyboardActivityCenter.shared.isBusyForPageWork {
                        await taskBoard.refresh(
                            accounts: accountStore.accounts,
                            activatedIDs: activatedAccountIDs,
                            webViewStore: webViewStore
                        )
                    }
                }
            }
    }

    private func withSheets<V: View>(_ view: V) -> some View {
        view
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
                            activatedAccountIDs.insert(member.id)
                        }
                        ensureActivatedWebViews()
                    },
                    onSelectAccount: { selectAccount($0) },
                    onOpenThread: { account, url in openThread(account: account, url: url) }
                )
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
            .sheet(isPresented: $showingAddAccount) {
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: nil)
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: account)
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
            WorkflowBannerView(
                workflowStore: workflowStore,
                accountStore: accountStore,
                onOpen: { sheetState.showingWorkflows = true }
            )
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
                // Never disabled: an in-page message menu/dialog
                // has no WK history entry, so canGoBack is false
                // exactly when back is needed to close it.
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
                            sheetState.showingManualContinue = true
                        } label: {
                            toolbarIcon("arrowshape.turn.up.right")
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("manual_continue"))
                    }

                    if accountStore.taskBoardEnabled {
                        Button {
                            sheetState.showingTaskBoard = true
                        } label: {
                            toolbarIcon("list.bullet.rectangle")
                                .overlay(alignment: .topTrailing) {
                                    TaskBoardBadgeView(taskBoard: taskBoard)
                                }
                        }
                        .glassIconButton()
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
                    .glassIconButton()
                    .accessibilityLabel(accountStore.t("workflows"))

                    if sharedSpaceStore.isEnabled {
                        Button {
                            sheetState.showingSharedSpaces = true
                        } label: {
                            toolbarIcon("folder")
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("shared_spaces"))
                    }

                    Button {
                        sheetState.showingAccountList = true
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

    private var webViewArea: some View {
        // Body must stay side-effect free: web views are created from
        // onAppear/onChange (ensureActivatedWebViews), never here.
        // Creating a WKWebView + KVO observers during a SwiftUI update
        // pass risks state mutation mid-update and re-entrant layout.
        ZStack {
            ForEach(accountStore.accounts.filter { activatedAccountIDs.contains($0.id) }) { account in
                if let webView = webViewStore.existingWebView(for: account.id) {
                    BrowserWebView(webView: webView,
                                   isActive: account.id == accountStore.selectedAccountID)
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
                        .opacity(account.id == accountStore.selectedAccountID ? 1 : 0)
                        .allowsHitTesting(account.id == accountStore.selectedAccountID)
                        .accessibilityHidden(account.id != accountStore.selectedAccountID)
                } else if account.id == accountStore.selectedAccountID {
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
                            editingAccount = account
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .background(LegacySurface.fill, in: RoundedRectangle(cornerRadius: 16))
            } else if let account = selectedAccount,
               let loadError = webViewStore.selectedNavigationState.loadError,
               !webViewStore.selectedNavigationState.isLoading {
                VStack(spacing: 12) {
                    Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                    Text(accountStore.t("page_load_failed"))
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    Text(loadError)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Button(accountStore.t("retry")) {
                        // Rebuild, not reload: a stale loopback
                        // port in the old proxy configuration
                        // would fail the same way on reload.
                        _ = webViewStore.rebuildWebView(for: account)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .background(LegacySurface.fill, in: RoundedRectangle(cornerRadius: 16))
            } else if let account = selectedAccount,
               webViewStore.terminatedAccountIDs.contains(account.id) {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise.circle").font(.largeTitle)
                    Text(accountStore.t("page_recycled")).font(.subheadline)
                    Button(accountStore.t("reload_now")) { webViewStore.recoverWebView(for: account) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .background(LegacySurface.fill, in: RoundedRectangle(cornerRadius: 16))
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
                    // Lazy: only on-screen capsules are built, so a
                    // long account list no longer constructs every
                    // avatar/glass button up front. IDs are unchanged,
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
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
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
                        withAnimation(.easeInOut(duration: 0.18)) {
                            proxy.scrollTo(
                                "account-\(newID.uuidString)", anchor: .center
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
        // Ease, not spring: the matched-geometry pill morph plus
        // the scrollTo ease already move together; a spring added
        // overshoot frames re-laying-out the glass capsule on
        // iOS 17 for no visual gain.
        .animation(
            .easeInOut(duration: 0.18),
            value: accountStore.selectedAccountID
        )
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
    }

    private func groupButton(for group: WorkGroup) -> some View {
        let containsSelected = group.memberIDs.contains(
            accountStore.selectedAccountID ?? UUID()
        )
        return Button {
            openedGroupID = group.id
        } label: {
            HStack(spacing: containsSelected ? 8 : 0) {
                WorkGroupAvatarView(group: group, size: 44, circular: true)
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
                in: accountBarNamespace
            )
        }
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
                    size: 44, circular: true
                )
                .overlay(alignment: .bottomTrailing) {
                    // Proxy status dot: blue = per-account proxy, gray = direct.
                    Circle()
                        .fill(account.proxySettings != nil ? Color.blue : Color.gray.opacity(0.6))
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                        .accessibilityLabel(accountStore.t(
                            account.proxySettings != nil ? "proxy_on" : "proxy_off"
                        ))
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
                in: accountBarNamespace
            )
        }
        .buttonStyle(.plain)
        // The button label overrides child labels, so fold the
        // proxy-dot status into it for VoiceOver.
        .accessibilityLabel(
            "\(account.displayName), "
                + accountStore.t(account.proxySettings != nil ? "proxy_on" : "proxy_off")
        )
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
            .glassProminentButton()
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
        let store = accountStore
        let webStore = webViewStore
        // Serial, not parallel: identity and avatar probes both
        // run heavy DOM scans in the same page (see onPageFinished).
        Task { @MainActor in
            await Self.probeAndApplyIdentity(
                accountID: accountID, store: store, webStore: webStore
            )
            await Self.probeAndApplyAvatar(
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
        if case .detected(let identity) = outcome {
            store.applyDetectedIdentity(id: accountID, identity: identity)
        }
    }

    private func selectAccount(_ account: Account) {
        activatedAccountIDs.insert(account.id)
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
            activatedAccountIDs.insert(replacement.id)
            webViewStore.selectedAccountID = replacement.id
        }
        activatedAccountIDs.remove(account.id)
        // Full teardown, not just the live web view: resume/
        // recent/identity/avatar traces go too.
        webViewStore.forgetAccount(id: account.id)
        accountStore.deleteAccount(id: account.id)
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
    private func performFeed(spaceID: UUID, entryIDs: [UUID], target: Account) {
        sheetState.showingSharedSpaces = false
        guard sharedSpaceStore.canUse(spaceID: spaceID, accountID: target.id),
              sharedSpaceStore.space(id: spaceID) != nil else {
            feedNotice = FeedNotice(
                title: accountStore.t("shared_spaces"),
                message: accountStore.t("space_not_bound")
            )
            return
        }
        let entries = sharedSpaceStore.entries(for: spaceID)
            .filter { entryIDs.contains($0.id) }
        guard !entries.isEmpty else { return }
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
                feedNotice = FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_unavailable")
                )
                return
            }
            selectAccount(target)
            let isImage = entries.count == 1 && entries.first?.kind == .image
            guard let data = payload.data else {
                // Over the in-page limit: manual path with staged file.
                UIPasteboard.general.string = prompt
                feedNotice = FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_too_large"),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                )
                return
            }
            // Let the target account page settle after the switch.
            try? await Task.sleep(nanoseconds: 800_000_000)
            let verdict = await webViewStore.feedFile(
                accountID: target.id,
                fileName: payload.fileName,
                mimeType: payload.mimeType,
                data: data
            )
            // Handoff prompt goes to the clipboard for the user to
            // paste; feeding itself never fills or sends text.
            UIPasteboard.general.string = prompt
            if verdict != nil {
                feedNotice = FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_attached")
                )
            } else {
                feedNotice = FeedNotice(
                    title: accountStore.t("shared_spaces"),
                    message: accountStore.t("space_feed_failed"),
                    stagedURL: payload.stagedURL,
                    stagedIsImage: isImage
                )
            }
        }
    }

    private func checkUpdatesIfDue() {
        guard accountStore.updateCheckDue else { return }
        Task {
            let info = await UpdateChecker.check()
            accountStore.noteUpdateCheck(info: info)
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
final class ToolbarSheetState: ObservableObject {
    @Published var showingAccountList = false
    @Published var showingSettings = false
    @Published var showingTaskBoard = false
    @Published var showingManualContinue = false
    @Published var showingSharedSpaces = false
    @Published var showingWorkflows = false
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
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(isPresented: $state.showingAccountList) {
                AccountListView(
                    store: accountStore,
                    webViewStore: webViewStore,
                    onSelect: onSelect,
                    onDelete: onDelete,
                    onOpenGroup: onOpenGroup
                )
            }
            .sheet(isPresented: $state.showingTaskBoard) {
                TaskBoardView(
                    store: accountStore,
                    taskBoard: taskBoard,
                    webViewStore: webViewStore,
                    activatedIDs: activatedIDs,
                    onOpen: onOpenThread
                )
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
                }
            }
            .sheet(isPresented: $state.showingSharedSpaces) {
                SharedSpaceListView(
                    store: accountStore,
                    spaceStore: sharedSpaceStore,
                    onFeed: onFeed,
                    onSelectAccount: onSelect
                )
            }
            .sheet(isPresented: $state.showingWorkflows) {
                WorkflowListView(
                    store: accountStore, workflowStore: workflowStore
                )
            }
            .sheet(isPresented: $state.showingSettings) {
                SettingsView(
                    store: accountStore, spaceStore: sharedSpaceStore
                )
            }
    }
}
