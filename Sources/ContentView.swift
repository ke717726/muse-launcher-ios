import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var accountStore: AccountStore
    @ObservedObject var webViewStore: WebViewStore

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var taskBoard = TaskBoardStore()
    @StateObject private var sharedSpaceStore = SharedSpaceStore()
    @StateObject private var workflowStore = WorkflowStore()

    @State private var activatedAccountIDs: Set<UUID> = []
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
    @Namespace private var accountBarNamespace
    /// Single keyboard-state source, shared with WebViewStore's
    /// deferral checks: frame-calibrated, reset on background, and
    /// recalibrated on foreground inside KeyboardActivityCenter.
    /// Keeping a separate willShow/willHide @State here let the two
    /// disagree (bar hidden while work ran, or vice versa).
    @ObservedObject private var keyboardCenter = KeyboardActivityCenter.shared
    private var keyboardVisible: Bool { keyboardCenter.isVisible }
    private var keyboardAnimationDuration: Double {
        keyboardCenter.animationDuration
    }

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

    private func withLifecycle<V: View>(_ view: V) -> AnyView {
        AnyView(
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
                    // Detect the registered email/phone for display.
                    // Rate limiting lives in WebViewStore.
                    Task { @MainActor in
                        guard let store, let webStore else { return }
                        await Self.probeAndApplyIdentity(
                            accountID: accountID, store: store, webStore: webStore
                        )
                    }
                    Task { @MainActor in
                        guard let store, let webStore else { return }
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
                    probeIdentity(accountID: newID)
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
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if accountStore.taskBoardEnabled, scenePhase == .active,
                       !KeyboardActivityCenter.shared.isVisible {
                        await taskBoard.refresh(
                            accounts: accountStore.accounts,
                            activatedIDs: activatedAccountIDs,
                            webViewStore: webViewStore
                        )
                    }
                }
            }
        )
    }

    private func withSheets<V: View>(_ view: V) -> AnyView {
        AnyView(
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
                TaskBoardView(
                    store: accountStore,
                    taskBoard: taskBoard,
                    webViewStore: webViewStore,
                    activatedIDs: activatedAccountIDs,
                    onOpen: { account, url in openThread(account: account, url: url) }
                )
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
                            activatedAccountIDs.insert(member.id)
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
                SharedSpaceListView(
                    store: accountStore,
                    spaceStore: sharedSpaceStore,
                    onFeed: { spaceID, entryIDs, target in
                        performFeed(spaceID: spaceID, entryIDs: entryIDs, target: target)
                    },
                    onSelectAccount: { selectAccount($0) }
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
            .sheet(isPresented: $showingWorkflows) {
                WorkflowListView(store: accountStore, workflowStore: workflowStore)
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView(store: accountStore, spaceStore: sharedSpaceStore)
            }
            .sheet(isPresented: $showingAddAccount) {
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: nil)
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: accountStore, webViewStore: webViewStore, account: account)
            }
        )
    }

    private func withDialogs<V: View>(_ view: V) -> AnyView {
        AnyView(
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
            .alert(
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
        )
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
            if let activeRun = workflowStore.activeRun, activeRun.status.isActive {
                workflowBanner(activeRun)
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
            // the ScrollView's offset and rebuilt the whole bar
            // (dropped frames) on every keyboard show/hide. Collapse
            // its height and fade it instead; fixedSize keeps the
            // bar's intrinsic height so the shrinking frame clips it
            // rather than squashing its contents.
            accountBar
                .fixedSize(horizontal: false, vertical: true)
                .frame(
                    height: keyboardVisible ? 0 : Self.accountBarHeight,
                    alignment: .top
                )
                .clipped()
                .opacity(keyboardVisible ? 0 : 1)
                .allowsHitTesting(!keyboardVisible)
                .accessibilityHidden(keyboardVisible)
        }
        .animation(.easeInOut(duration: keyboardAnimationDuration), value: keyboardVisible)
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
                            showingManualContinue = true
                        } label: {
                            toolbarIcon("arrowshape.turn.up.right")
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("manual_continue"))
                    }

                    if accountStore.taskBoardEnabled {
                        Button {
                            showingTaskBoard = true
                        } label: {
                            toolbarIcon("list.bullet.rectangle")
                                .overlay(alignment: .topTrailing) {
                                    if let badge = taskBoard.badgeStatus {
                                        Circle()
                                            .fill(badgeColor(badge))
                                            .frame(width: 8, height: 8)
                                            .offset(x: 6, y: -6)
                                    }
                                }
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("task_board"))
                    }

                    Button {
                        showingWorkflows = true
                    } label: {
                        toolbarIcon("arrow.triangle.branch")
                            .overlay(alignment: .topTrailing) {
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
                    .glassIconButton()
                    .accessibilityLabel(accountStore.t("workflows"))

                    if sharedSpaceStore.isEnabled {
                        Button {
                            showingSharedSpaces = true
                        } label: {
                            toolbarIcon("folder")
                        }
                        .glassIconButton()
                        .accessibilityLabel(accountStore.t("shared_spaces"))
                    }

                    Button {
                        showingAccountList = true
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
                        showingSettings = true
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
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.05),
                        .init(color: .black, location: 0.95),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
        }
        .font(.body)
        .padding(.horizontal, 10)
        .frame(height: 56)
        .background(LegacySurface.fill)
        .overlay(alignment: .bottom) {
            if selectedNavigationState.isLoading && selectedNavigationState.progress < 1 {
                ProgressView(value: min(1, max(0, selectedNavigationState.progress.isFinite
                    ? selectedNavigationState.progress : 0)))
                    .progressViewStyle(.linear)
            }
        }
    }

    /// Fixed-size toolbar glyph so every glass button renders as
    /// the same circle instead of stretching into an oval.
    private func toolbarIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .frame(width: 20, height: 20)
    }

    /// Running-workflow banner: current step + account, pause/resume
    /// and cancel without leaving the page. Tapping opens the detail.
    private func workflowBanner(_ run: WorkflowRun) -> some View {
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
            .onTapGesture { showingWorkflows = true }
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
                    showingWorkflows = true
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
                    HStack(spacing: 6) {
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
                    // fighting the selection-pill morph (and, when
                    // the keyboard is animating, the bar-height
                    // animation) dropped frames on iOS 17. A short
                    // ease lands the same place deterministically.
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(
                            "account-\(newID.uuidString)", anchor: .center
                        )
                    }
                }
                .onChange(of: keyboardVisible) { _, keyboardUp in
                    // The bar is resident now, so its scroll offset
                    // survives the keyboard; still re-centre the
                    // selected account when the bar reappears (the
                    // selection may have changed while it was hidden).
                    // Timed to the keyboard animation itself so the
                    // scroll and the bar-height change are one
                    // motion, not a spring chasing it.
                    guard !keyboardUp,
                          let selectedID = accountStore.selectedAccountID
                    else { return }
                    withAnimation(
                        .easeInOut(duration: keyboardAnimationDuration)
                    ) {
                        proxy.scrollTo(
                            "account-\(selectedID.uuidString)",
                            anchor: .center
                        )
                    }
                }
            }
            .clipShape(Capsule())
            .glassCapsule()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .animation(
            .spring(response: 0.38, dampingFraction: 0.82),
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
                    showingSharedSpaces = true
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
                showingSettings = true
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
    }

    private func badgeColor(_ status: AccountTaskStatus) -> Color {
        switch status {
        case .waitingApproval: return .orange
        case .running: return .blue
        case .idle: return .green
        case .unknown, .notActivated, .dormant: return .secondary
        }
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
        Task { @MainActor in
            await Self.probeAndApplyIdentity(
                accountID: accountID, store: store, webStore: webStore
            )
        }
        Task { @MainActor in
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
            store.avatarImageData(fileName: $0) != nil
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
        webViewStore.existingWebView(for: selectedAccount.id)?.goBack()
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
        showingSharedSpaces = false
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
