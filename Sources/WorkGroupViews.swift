import SwiftUI
import UIKit

struct WorkGroupAvatarView: View, Equatable {
    let group: WorkGroup
    var size: CGFloat = 44
    var circular: Bool = false

    var body: some View {
        ZStack {
            Color(hex: group.colorHex)
            VStack(spacing: 0) {
                Text(String(group.name.trimmingCharacters(in: .whitespaces).prefix(1)))
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundColor(.white)
                Text("×\(group.memberIDs.count)")
                    .font(.system(size: size * 0.22, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .clipShape(
            circular
                ? AnyShape(Circle())
                : AnyShape(RoundedRectangle(
                    cornerRadius: size * 0.28, style: .continuous
                ))
        )
    }
}

struct WorkGroupEditView: View {
    @ObservedObject var store: AccountStore
    @Environment(\.dismiss) private var dismiss

    @State private var draft: WorkGroupDraft
    @State private var showingDissolveConfirm = false
    private let isNew: Bool

    init(store: AccountStore, group: WorkGroup?) {
        _store = ObservedObject(wrappedValue: store)
        if let group {
            _draft = State(initialValue: WorkGroupDraft(group: group))
            isNew = false
        } else {
            _draft = State(initialValue: WorkGroupDraft())
            isNew = true
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("name")) {
                    TextField(store.t("group_name_placeholder"), text: $draft.name)
                    if draft.trimmedName.count > 16 {
                        Text(store.t("name_too_long"))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    TextField(store.t("tags_placeholder"), text: $draft.tagsText)
                        .autocorrectionDisabled()
                }
                Section(store.t("color")) {
                    PaletteColorPicker(selection: $draft.colorHex)
                        .padding(.vertical, 4)
                }
                Section {
                    // Owner lookup table built once per pass;
                    // memberRow used to scan all groups per row.
                    let ownerByAccountID = Dictionary(
                        store.workGroups.flatMap { group in
                            group.memberIDs.map { ($0, group) }
                        },
                        uniquingKeysWith: { first, _ in first }
                    )
                    ForEach(store.accounts) { account in
                        memberRow(account, owner: ownerByAccountID[account.id])
                    }
                    Text(isNew ? store.t("group_members_hint_new")
                               : store.t("group_members_hint_edit"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(store.t("group_members"))
                }
                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            showingDissolveConfirm = true
                        } label: {
                            Label(store.t("group_dissolve"), systemImage: "person.2.slash")
                        }
                    }
                }
            }
            .navigationTitle(isNew ? store.t("group_create") : store.t("group_edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) { save() }
                        .disabled(!draft.isValid(isNew: isNew))
                }
            }
            .confirmationDialog(
                store.t("group_dissolve_title"),
                isPresented: $showingDissolveConfirm,
                titleVisibility: .visible
            ) {
                Button(store.t("group_dissolve"), role: .destructive) {
                    if let id = draft.id {
                        store.deleteGroup(id: id)
                    }
                    dismiss()
                }
                Button(store.t("cancel"), role: .cancel) {}
            } message: {
                Text(store.t("group_dissolve_message"))
            }
        }
    }

    private func memberRow(_ account: Account, owner: WorkGroup?) -> some View {
        let belongsElsewhere = owner != nil && owner?.id != draft.id
        let isMember = draft.memberIDs.contains(account.id)
        return Button {
            guard !belongsElsewhere else { return }
            if isMember {
                draft.memberIDs.remove(account.id)
            } else {
                draft.memberIDs.insert(account.id)
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatarView(store: store, account: account, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .foregroundColor(belongsElsewhere ? .secondary : .primary)
                    if belongsElsewhere, let owner {
                        Text("\(store.t("group_already_in")) \(owner.name)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Image(systemName: isMember ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isMember ? .accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(belongsElsewhere)
    }

    private func save() {
        if isNew {
            if store.createGroup(draft: draft) != nil {
                dismiss()
            }
        } else if store.updateGroup(draft: draft) {
            dismiss()
        }
    }
}

/// Unified conversation list for one work group. Threads are harvested
/// from activated member pages and kept in a persistent registry, so
/// removed/deleted members' conversations stay visible as invalid rows
/// with recovery actions instead of silently disappearing.
struct WorkGroupDetailView: View {
    @ObservedObject var store: AccountStore
    /// Plain reference (scan actions only): observing it
    /// re-rendered this list on every navigation-state publish.
    var webViewStore: WebViewStore
    let groupID: UUID
    var activatedIDs: Set<UUID>
    var onActivateMembers: ([Account]) -> Void
    var onSelectAccount: (Account) -> Void
    var onOpenThread: (Account, URL?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingEdit = false
    @State private var showingManualContinue = false
    @State private var showingDispatch = false
    @State private var isScanning = false
    /// Set on disappear so an unstructured-Task scan stops
    /// activating member pages after the sheet closes (57
    /// P1-12); reset when a new scan starts.
    @State private var scanCancelled = false
    @State private var scanMessage: String?
    /// A7 dispatch coordinator. Owned here so the queue
    /// survives the panel sheet being dismissed/reopened;
    /// cancelled when the group detail itself closes, so a
    /// dispatch never keeps sending invisibly.
    @StateObject private var dispatchCoordinator:
        GroupDispatchCoordinator

    init(
        store: AccountStore,
        webViewStore: WebViewStore,
        groupID: UUID,
        activatedIDs: Set<UUID>,
        onActivateMembers: @escaping ([Account]) -> Void,
        onSelectAccount: @escaping (Account) -> Void,
        onOpenThread: @escaping (Account, URL?) -> Void
    ) {
        _store = ObservedObject(wrappedValue: store)
        self.webViewStore = webViewStore
        self.groupID = groupID
        self.activatedIDs = activatedIDs
        self.onActivateMembers = onActivateMembers
        self.onSelectAccount = onSelectAccount
        self.onOpenThread = onOpenThread
        // Serial execution (maxConcurrent 1) despite the
        // coordinator supporting 3: the live-web-view cap is
        // 1-2 pages, and creating a third member page evicts
        // a streaming one mid-reply. FIFO queue + all three
        // modes still apply; steps run one at a time.
        _dispatchCoordinator = StateObject(
            wrappedValue: GroupDispatchCoordinator(
                maxConcurrent: 1,
                quotaProvider: { accountID in
                    await MainActor.run {
                        Self.quotaSnapshot(
                            accountID: accountID, store: store
                        )
                    }
                },
                executor: { step, context in
                    await Self.executeDispatchStep(
                        step: step, context: context,
                        store: store, webViewStore: webViewStore,
                        onActivateMembers: onActivateMembers
                    )
                }
            )
        )
    }

    /// A3 -> A7 quota adapter: cached AccountQuota becomes a
    /// GroupQuotaSnapshot (fraction preferred, absolute units
    /// as fallback; signed-out accounts are unavailable for
    /// auto-picking, explicit @mentions still dispatch).
    @MainActor
    private static func quotaSnapshot(
        accountID: UUID, store: AccountStore
    ) -> GroupQuotaSnapshot? {
        let available = store.loginStates[accountID] != .loggedOut
        guard let quota = AccountQuotaStore.shared.quota(
            for: accountID
        ), quota.hasAnyValue else {
            return available
                ? nil
                : GroupQuotaSnapshot(
                    accountID: accountID, isAvailable: false
                )
        }
        // Any bucket with balance left means not exhausted
        // (57 P1-11): free=0 with extra>0 used to report
        // fraction 0 and auto-picking skipped the account.
        // Fraction is the best bucket's; units already sum.
        let fraction = [quota.freeBarFraction,
                        quota.extraBarFraction]
            .compactMap { $0 }.max()
        let units = [quota.freeRemaining, quota.extraRemaining]
            .compactMap { $0 }
        return GroupQuotaSnapshot(
            accountID: accountID,
            remainingFraction: fraction,
            remainingUnits: units.isEmpty
                ? nil : units.reduce(0, +),
            resetAt: quota.resetAt,
            isAvailable: available,
            capturedAt: quota.updatedAt
        )
    }

    private var quotaSnapshots: [UUID: GroupQuotaSnapshot] {
        var result: [UUID: GroupQuotaSnapshot] = [:]
        for member in members {
            if let snapshot = Self.quotaSnapshot(
                accountID: member.id, store: store
            ) {
                result[member.id] = snapshot
            }
        }
        return result
    }

    /// Normalized conversation identity (host + path);
    /// root/new-chat paths carry none yet.
    private static func conversationKey(
        _ urlString: String?
    ) -> String? {
        guard let urlString, let url = URL(string: urlString),
              URLPolicy.isMuseHost(url.host) else {
            return nil
        }
        var path = url.path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        if path.isEmpty || path == "/" || path == "/chat"
            || path == "/new" {
            return nil
        }
        return "\(url.host?.lowercased() ?? "")\(path)"
    }

    /// A7 executor: activate the member page, fill + send via
    /// the existing workflow send mechanism (draft-safe,
    /// send-verified), then poll the workflow snapshot until
    /// the reply lands and stabilises. Best-effort by design:
    /// every failure is a localized step failure, never a
    /// crash or a silent double-send. Cancellation is honoured
    /// before the send (sendGate) and during the reply wait.
    @MainActor
    private static func executeDispatchStep(
        step: GroupDispatchStep,
        context: GroupStepContext,
        store: AccountStore,
        webViewStore: WebViewStore,
        onActivateMembers: ([Account]) -> Void
    ) async -> GroupStepOutcome {
        func fail(_ key: String) -> GroupStepOutcome {
            .failure(store.t(key))
        }
        guard let account = store.accounts.first(
            where: { $0.id == step.accountID }
        ), store.loginStates[account.id] != .loggedOut else {
            return fail("group_dispatch_executor_not_ready")
        }
        onActivateMembers([account])
        _ = webViewStore.webView(for: account)
        // Wait for a loaded muse.ai page (first activation
        // includes the pending-cookie gate + navigation).
        var ready = false
        for _ in 0..<40 {
            if Task.isCancelled {
                return fail("group_dispatch_executor_failed")
            }
            if webViewStore.loadBlockedReasons[account.id] != nil {
                return fail("group_dispatch_executor_not_ready")
            }
            if let webView = webViewStore.existingWebView(
                for: account.id
            ), URLPolicy.isMuseHost(webView.url?.host),
               !webView.isLoading {
                ready = true
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard ready else {
            return fail("group_dispatch_executor_not_ready")
        }
        // Page-busy fence (57 P1-5): a cancelled/timed-out
        // step on this account may leave the previous reply
        // still streaming. Sending into that page mixes the
        // two conversations (the new prompt queues behind /
        // interrupts the old reply and its text can be read
        // as this step's). Wait for a valid idle snapshot
        // before baselining; unknown is not idle.
        var pageIdle = false
        for _ in 0..<40 {
            if Task.isCancelled {
                return fail("group_dispatch_executor_failed")
            }
            if let snapshot = await webViewStore
                .workflowSnapshot(accountID: account.id),
               snapshot.isValid, snapshot.status == .idle {
                pageIdle = true
                break
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        guard pageIdle else {
            return fail("group_dispatch_executor_not_ready")
        }
        // Bind the reply to a message count (56 P1-8): a
        // text change alone can be the previous reply still
        // streaming/editing. No valid baseline = do not send.
        // Also bind the conversation identity (68 audit
        // P1-4): a count from a DIFFERENT chat the user
        // switched to mid-wait must never count as this
        // step's reply. Root/new-chat baselines bind to the
        // first conversation the send creates.
        var baselineCount: Int?
        var boundConversationKey: String?
        for _ in 0..<3 {
            if let baseline = await webViewStore.workflowSnapshot(
                accountID: account.id
            ), baseline.isValid {
                baselineCount = baseline.assistantCount
                boundConversationKey = Self.conversationKey(
                    baseline.urlString
                )
                break
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard let baselineCount else {
            return fail("group_dispatch_executor_not_ready")
        }
        // workflowSend's fill/send scripts only send a composer
        // holding the workflow marker (draft protection + reply
        // snapshot anchoring); the resolved group prompt is user text
        // with no marker, so prepend it here like every
        // WorkflowPrompts envelope does. Without this the fill
        // succeeded, every send click returned "notfound", and
        // the leftover unmarked text then read as a user draft
        // blocking the next dispatch on this page.
        let groupTitle = L10n.resolvedLanguage(
            store.languageMode
        ) == .zh ? "群发" : "Group dispatch"
        let dispatchText = "\(WorkflowPrompts.marker) "
            + "\(groupTitle)\n\(context.resolvedPrompt)"
        let outcome = await webViewStore.workflowSend(
            accountID: account.id,
            text: dispatchText,
            sendGate: { !Task.isCancelled }
        )
        switch outcome {
        case .sent:
            break
        case .composerDraft:
            return fail("group_dispatch_executor_draft")
        case .notActivated, .notMusePage, .composerNotFound:
            return fail("group_dispatch_executor_not_ready")
        case .cancelled, .sendNotConfirmed:
            return fail("group_dispatch_executor_failed")
        }
        // Reply wait: only a NEW assistant message (count
        // above baseline), and completion needs >=3
        // CONSECUTIVE idle polls with unchanged text (57
        // P1-6). The old rule (text stable across two polls
        // + one idle) accepted a mid-stream pause where the
        // status flickered idle once, truncating the reply
        // the next step then built on.
        let deadline = Date().addingTimeInterval(240)
        var lastText = ""
        var idleStablePolls = 0
        while Date() < deadline {
            if Task.isCancelled {
                return fail("group_dispatch_executor_failed")
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let snapshot = await webViewStore
                .workflowSnapshot(accountID: account.id),
                  snapshot.isValid else {
                idleStablePolls = 0
                continue
            }
            // Conversation binding (68 P1-4): unbound
            // (root/new) binds once to the created chat;
            // afterwards a different conversation's snapshot
            // is not counted at all.
            if boundConversationKey == nil {
                boundConversationKey = Self.conversationKey(
                    snapshot.urlString
                )
            }
            guard Self.conversationKey(snapshot.urlString)
                    == boundConversationKey,
                  snapshot.assistantCount > baselineCount,
                  !snapshot.assistantText.isEmpty else {
                idleStablePolls = 0
                continue
            }
            if snapshot.status == .idle,
               snapshot.assistantText == lastText {
                idleStablePolls += 1
            } else {
                idleStablePolls = 0
                lastText = snapshot.assistantText
            }
            if idleStablePolls >= 3 {
                return .success(
                    String(lastText.prefix(20_000))
                )
            }
        }
        // Timeout: any partial text is truncated, never a
        // success the next step would build on.
        return fail("group_dispatch_executor_timeout")
    }

    private var group: WorkGroup? {
        store.workGroups.first { $0.id == groupID }
    }

    private var members: [Account] {
        guard let group else { return [] }
        return store.members(of: group)
    }

    private struct InvalidThread: Identifiable {
        var record: MergedThreadRecord
        var reason: ThreadInvalidReason
        var id: String { record.id }
    }

    var body: some View {
        // One snapshot per pass: group/members/thread partition
        // were computed properties re-run by body, toolbar,
        // sheets and content -- threads(for:) filter+sort and
        // effectiveInvalidReason (account/group scans) ran
        // several times per record per pass, and scanning
        // publishes a commit per member while this is open.
        let currentGroup = group
        let currentMembers = currentGroup.map { store.members(of: $0) } ?? []
        var valid: [MergedThreadRecord] = []
        var invalid: [InvalidThread] = []
        for record in store.threads(for: groupID) {
            if let reason = store.effectiveInvalidReason(for: record) {
                invalid.append(InvalidThread(record: record, reason: reason))
            } else {
                valid.append(record)
            }
        }
        let namesByID = Dictionary(
            store.accounts.map { ($0.id, $0.displayName) },
            uniquingKeysWith: { first, _ in first }
        )
        return NavigationStack {
            Group {
                if let currentGroup {
                    content(
                        group: currentGroup,
                        members: currentMembers,
                        valid: valid,
                        invalid: invalid,
                        namesByID: namesByID
                    )
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "person.2.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(store.t("group_gone"))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(currentGroup?.name ?? store.t("work_groups"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button {
                            showingManualContinue = true
                        } label: {
                            Image(systemName: "arrowshape.turn.up.right")
                        }
                        .accessibilityLabel(store.t("manual_continue"))
                        .disabled(currentMembers.count < 2)
                        Button {
                            showingDispatch = true
                        } label: {
                            Image(
                                systemName:
                                    "bubble.left.and.bubble.right"
                            )
                        }
                        .accessibilityLabel(
                            store.t("group_dispatch_title")
                        )
                        .disabled(currentMembers.isEmpty)
                        Button {
                            showingEdit = true
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .accessibilityLabel(store.t("group_edit"))
                    }
                }
            }
            .sheet(isPresented: $showingEdit) {
                if let currentGroup {
                    WorkGroupEditView(store: store, group: currentGroup)
                        .opaqueSheetBackground()
                }
            }
            .sheet(isPresented: $showingManualContinue) {
                if let source = manualSource(members: currentMembers) {
                    ManualContinuationView(
                        store: store,
                        webViewStore: webViewStore,
                        sourceAccount: source,
                        candidates: currentMembers.filter { $0.id != source.id },
                        onSwitchTarget: { onSelectAccount($0) }
                    )
                    .opaqueSheetBackground()
                }
            }
            .sheet(isPresented: $showingDispatch) {
                NavigationStack {
                    GroupDispatchPanelView(
                        members: currentMembers,
                        coordinator: dispatchCoordinator,
                        language: store.languageMode,
                        quotaSnapshots: quotaSnapshots
                    )
                    .toolbar {
                        ToolbarItem(
                            placement: .cancellationAction
                        ) {
                            Button(store.t("done")) {
                                showingDispatch = false
                            }
                        }
                    }
                }
                .opaqueSheetBackground()
            }
            .onDisappear {
                scanCancelled = true
                dispatchCoordinator.cancelAll()
            }
            .task {
                await scan(activateAll: false)
            }
        }
    }

    private func manualSource(members: [Account]) -> Account? {
        if let selected = store.selectedAccount,
           members.contains(where: { $0.id == selected.id }) {
            return selected
        }
        return members.first
    }

    private func content(
        group: WorkGroup,
        members: [Account],
        valid: [MergedThreadRecord],
        invalid: [InvalidThread],
        namesByID: [UUID: String]
    ) -> some View {
        List {
            Section(store.t("group_members")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(members) { account in
                            Button {
                                onSelectAccount(account)
                                dismiss()
                            } label: {
                                VStack(spacing: 4) {
                                    AccountAvatarView(store: store, account: account, size: 44)
                                        .overlay {
                                            if account.id == store.selectedAccountID {
                                                RoundedRectangle(
                                                    cornerRadius: 50 * 0.28,
                                                    style: .continuous
                                                )
                                                .stroke(Color.accentColor, lineWidth: 3)
                                                .frame(width: 50, height: 50)
                                            }
                                        }
                                    Text(account.displayName)
                                        .font(.caption2)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                        .frame(width: 58)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                Button {
                    Task { await scan(activateAll: true) }
                } label: {
                    HStack {
                        Label(store.t("group_refresh_threads"),
                              systemImage: "arrow.clockwise")
                        Spacer()
                        if isScanning {
                            ProgressView()
                        }
                    }
                }
                .disabled(isScanning)
                if let scanMessage {
                    Text(scanMessage)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Text(store.t("group_threads_note"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section(store.t("group_threads")) {
                if valid.isEmpty {
                    Text(store.t("group_threads_empty"))
                        .foregroundColor(.secondary)
                }
                ForEach(valid) { record in
                    threadRow(record, invalidReason: nil, namesByID: namesByID)
                }
            }

            if !invalid.isEmpty {
                Section(store.t("group_threads_invalid")) {
                    ForEach(invalid) { item in
                        threadRow(
                            item.record,
                            invalidReason: item.reason,
                            namesByID: namesByID
                        )
                    }
                }
            }
        }
    }

    private func threadRow(
        _ record: MergedThreadRecord,
        invalidReason: ThreadInvalidReason?,
        namesByID: [UUID: String]
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title.isEmpty ? store.t("group_thread_untitled") : record.title)
                    .foregroundColor(invalidReason == nil ? .primary : .secondary)
                    .lineLimit(2)
                // Prefer the live display name (identity may have been
                // detected after the snapshot was recorded).
                Text("\(namesByID[record.accountID] ?? record.accountName) · \(dateText(record.lastSeenAt))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let invalidReason {
                    Text(invalidText(invalidReason))
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            Menu {
                threadActions(record, invalidReason: invalidReason)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if invalidReason == nil {
                open(record)
            }
        }
    }

    @ViewBuilder
    private func threadActions(
        _ record: MergedThreadRecord,
        invalidReason: ThreadInvalidReason?
    ) -> some View {
        if invalidReason == nil {
            Button {
                open(record)
            } label: {
                Label(store.t("group_thread_open"), systemImage: "arrow.up.forward.app")
            }
        } else {
            switch invalidReason {
            case .some(.memberRemoved):
                Button {
                    _ = store.rejoinGroup(groupID: groupID, accountID: record.accountID)
                } label: {
                    Label(store.t("group_thread_rejoin"), systemImage: "person.badge.plus")
                }
                Button {
                    open(record)
                } label: {
                    Label(store.t("group_thread_open_standalone"),
                          systemImage: "arrow.up.forward.app")
                }
            case .some(.accountLoggedOut):
                Button {
                    open(record)
                } label: {
                    Label(store.t("group_thread_open_login"),
                          systemImage: "person.crop.circle.badge.checkmark")
                }
            case .some(.threadMissing):
                Button {
                    open(record)
                } label: {
                    Label(store.t("group_thread_open_anyway"),
                          systemImage: "arrow.up.forward.app")
                }
                Button {
                    store.clearThreadInvalid(id: record.id)
                } label: {
                    Label(store.t("group_thread_clear_invalid"),
                          systemImage: "checkmark.circle")
                }
            case .some(.accountDeleted), .none:
                EmptyView()
            }
            Button(role: .destructive) {
                store.removeThread(id: record.id)
            } label: {
                Label(store.t("group_thread_remove"), systemImage: "trash")
            }
        }
    }

    private func open(_ record: MergedThreadRecord) {
        guard let account = store.accounts.first(where: { $0.id == record.accountID })
        else {
            return
        }
        onOpenThread(account, record.url)
        dismiss()
    }

    private func scan(activateAll: Bool) async {
        guard !isScanning else { return }
        scanCancelled = false
        isScanning = true
        defer { isScanning = false }
        // Sheet closed mid-scan (57 P1-12): the .task caller
        // is cancelled on disappear, but the activate-all
        // caller is an unstructured Task that is not. Check
        // cancellation before every activation/scan so a
        // dismissed sheet stops building member pages; the
        // button path also checks via scanCancelled below.
        var scannedAny = false
        // Activate members ONE at a time: building every member
        // page at once can exceed the live-webview cap and evict
        // the page the user is looking at.
        var retry: [Account] = []
        for account in members
        where activateAll || activatedIDs.contains(account.id) {
            if Task.isCancelled || scanCancelled { return }
            if activateAll,
               webViewStore.existingWebView(for: account.id) == nil {
                onActivateMembers([account])
                // Wait for the page to exist and settle (bounded).
                for _ in 0..<24 {
                    if Task.isCancelled || scanCancelled { return }
                    try? await Task.sleep(
                        nanoseconds: 250_000_000
                    )
                    if let webView = webViewStore.existingWebView(
                        for: account.id
                    ), !webView.isLoading,
                       URLPolicy.isMuseHost(webView.url?.host) {
                        break
                    }
                }
            }
            guard webViewStore.existingWebView(
                for: account.id
            ) != nil else { continue }
            let result = await webViewStore.scanConversations(
                accountID: account.id
            )
            scannedAny = true
            store.recordScannedThreads(
                groupID: groupID,
                account: account,
                scanned: result.threads,
                pageNotFound: result.pageNotFound,
                currentURLString: result.currentURLString
            )
            if activateAll, result.threads.isEmpty {
                retry.append(account)
            }
        }
        // Second pass only for members that produced nothing
        // (sidebar may hydrate late); no new pages are built.
        if activateAll, !retry.isEmpty {
            if Task.isCancelled || scanCancelled { return }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            for account in retry {
                if Task.isCancelled || scanCancelled { return }
                guard webViewStore.existingWebView(
                    for: account.id
                ) != nil else { continue }
                let result = await webViewStore.scanConversations(
                    accountID: account.id
                )
                store.recordScannedThreads(
                    groupID: groupID,
                    account: account,
                    scanned: result.threads,
                    pageNotFound: result.pageNotFound,
                    currentURLString: result.currentURLString
                )
            }
        }
        scanMessage = scannedAny ? nil : store.t("group_scan_none")
    }

    private func invalidText(_ reason: ThreadInvalidReason) -> String {
        switch reason {
        case .memberRemoved: return store.t("group_invalid_member_removed")
        case .accountDeleted: return store.t("group_invalid_account_deleted")
        case .accountLoggedOut: return store.t("group_invalid_logged_out")
        case .threadMissing: return store.t("group_invalid_thread_missing")
        }
    }

    /// Shared formatter (was allocated per row per body pass).
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    private func dateText(_ date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }
}

/// Explicit manual continuation: the user picks a target account and the
/// text to carry over; it is filled into the target composer, never sent
/// automatically, and no quota state is consulted.
struct ManualContinuationView: View {
    @ObservedObject var store: AccountStore
    /// Plain reference (page-info/fill actions only): observing
    /// it re-rendered the text editor on navigation publishes.
    var webViewStore: WebViewStore
    let sourceAccount: Account
    let candidates: [Account]
    var onSwitchTarget: (Account) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var targetID: UUID?
    @State private var text = ""
    @State private var isLoadingInfo = true
    @State private var isFilling = false
    @State private var resultMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("manual_continue_source")) {
                    HStack(spacing: 12) {
                        AccountAvatarView(store: store, account: sourceAccount, size: 36)
                        Text(sourceAccount.displayName)
                    }
                }
                Section(store.t("manual_continue_target")) {
                    Picker(store.t("manual_continue_target"), selection: $targetID) {
                        ForEach(candidates) { account in
                            Text(account.displayName).tag(Optional(account.id))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section(store.t("manual_continue_text")) {
                    if isLoadingInfo {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(store.t("working"))
                                .foregroundColor(.secondary)
                        }
                    }
                    TextEditor(text: $text)
                        .frame(minHeight: 180)
                    Text(store.t("manual_continue_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                if let resultMessage {
                    Section {
                        Text(resultMessage)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(store.t("manual_continue"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button {
                            LocalPasteboard.setString(text)
                            resultMessage = store.t("manual_continue_copied")
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .accessibilityLabel(store.t("manual_continue_copy"))
                        .disabled(text.isEmpty)
                        Button(store.t("manual_continue_fill")) {
                            fill()
                        }
                        .disabled(targetID == nil || text.isEmpty || isFilling)
                    }
                }
            }
            .task {
                targetID = candidates.first?.id
                let info = await webViewStore.currentPageInfo(accountID: sourceAccount.id)
                text = template(info: info)
                isLoadingInfo = false
            }
        }
    }

    private func template(info: WebViewStore.CurrentPageInfo) -> String {
        let isChinese = L10n.resolvedLanguage(store.languageMode) == .zh
        var lines: [String] = []
        if isChinese {
            lines.append("请基于下面这段上下文继续对话。")
            if !info.title.isEmpty { lines.append("标题：\(info.title)") }
            if !info.urlString.isEmpty { lines.append("原链接：\(info.urlString)") }
            lines.append("")
            lines.append("摘录：")
            lines.append(info.selectedText.isEmpty
                ? "（在原页面选中文字后打开本功能可自动带入，或在此手动粘贴）"
                : info.selectedText)
        } else {
            lines.append("Please continue the conversation based on the context below.")
            if !info.title.isEmpty { lines.append("Title: \(info.title)") }
            if !info.urlString.isEmpty { lines.append("Original link: \(info.urlString)") }
            lines.append("")
            lines.append("Excerpt:")
            lines.append(info.selectedText.isEmpty
                ? "(Select text on the original page before opening this, or paste manually here.)"
                : info.selectedText)
        }
        return lines.joined(separator: "\n")
    }

    private func fill() {
        guard let targetID,
              let target = candidates.first(where: { $0.id == targetID }) else {
            return
        }
        isFilling = true
        resultMessage = nil
        onSwitchTarget(target)
        Task { @MainActor in
            // Give the target page a moment to exist before filling.
            try? await Task.sleep(nanoseconds: 600_000_000)
            let filled = await webViewStore.fillComposer(
                accountID: target.id,
                text: text,
                stillSelected: {
                    store.selectedAccountID == target.id
                }
            )
            isFilling = false
            if filled {
                resultMessage = store.t("manual_continue_filled")
            } else {
                LocalPasteboard.setString(text)
                resultMessage = store.t("manual_continue_fill_failed")
            }
        }
    }
}
