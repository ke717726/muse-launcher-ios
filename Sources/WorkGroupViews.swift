import SwiftUI
import UIKit

struct WorkGroupAvatarView: View, Equatable {
    let group: WorkGroup
    var size: CGFloat = 44
    var circular: Bool = false

    var body: some View {
        let size = size.isFinite ? min(max(size, 1), 512) : 44
        return ZStack {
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
    @State private var saveFailed = false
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
                        .onChange(of: draft.name) { _, newValue in
                            if newValue.count > 64 {
                                draft.name = String(newValue.prefix(64))
                            }
                        }
                    if draft.trimmedName.count > 16 {
                        Text(store.t("name_too_long"))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    TextField(store.t("tags_placeholder"), text: $draft.tagsText)
                        .autocorrectionDisabled()
                        .onChange(of: draft.tagsText) { _, newValue in
                            if newValue.count > 512 {
                                draft.tagsText = String(newValue.prefix(512))
                            }
                        }
                }
                Section(store.t("color")) {
                    HStack(spacing: 12) {
                        ForEach(AccountPalette.colors, id: \.self) { hex in
                            Button {
                                draft.colorHex = hex
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 34, height: 34)
                                    .overlay {
                                        if draft.colorHex == hex {
                                            Circle()
                                                .stroke(Color.primary, lineWidth: 2)
                                                .frame(width: 40, height: 40)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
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
            .alert(store.t("save_failed"), isPresented: $saveFailed) {
                Button(store.t("ok"), role: .cancel) {}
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
        // Explicit failure state: the sheet used to just stay
        // up with no explanation when persistence refused.
        if isNew {
            if store.createGroup(draft: draft) != nil {
                dismiss()
            } else {
                saveFailed = true
            }
        } else if store.updateGroup(draft: draft) {
            dismiss()
        } else {
            saveFailed = true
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
    @State private var isScanning = false
    @State private var scanMessage: String?
    /// Initial (on-appear) scan, owned explicitly so
    /// onDisappear can cancel it the way .task did.
    @State private var initialScanTask: Task<Void, Never>?
    @State private var isAppeared = false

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
        var seenThreadIDs: Set<String> = []
        for record in store.threads(for: groupID)
        where seenThreadIDs.insert(record.id).inserted {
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
                }
            }
            .onAppear {
                isAppeared = true
                // GCD, not .task: defer past the sheet's first
                // frame, then run the same scan in an owned
                // task that onDisappear cancels (below), so
                // dismissing still stops the scan recording
                // threads for a view that is gone. The
                // isAppeared check covers a dismissal that
                // lands before this block runs.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard isAppeared, initialScanTask == nil
                        else { return }
                        initialScanTask = Task {
                            await scan(activateAll: false)
                        }
                    }
                }
            }
            .onDisappear {
                isAppeared = false
                initialScanTask?.cancel()
                initialScanTask = nil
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
                Text(record.title.isEmpty
                     ? store.t("group_thread_untitled")
                     : String(record.title.prefix(512)))
                    .foregroundColor(invalidReason == nil ? .primary : .secondary)
                    .lineLimit(2)
                // Prefer the live display name (identity may have been
                // detected after the snapshot was recorded).
                Text("\(String((namesByID[record.accountID] ?? record.accountName).prefix(128))) · \(dateText(record.lastSeenAt))")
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
        isScanning = true
        defer { isScanning = false }
        let scanMembers = members
        if activateAll {
            onActivateMembers(scanMembers)
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        var scannedAny = false
        // Two passes: newly activated pages need time to load/hydrate
        // before their sidebar links exist. Dismissing the sheet
        // cancels the initial scan task (onDisappear); honour it
        // instead of recording threads (and publishing) for a
        // view that is gone.
        for pass in 0..<2 {
            if Task.isCancelled { return }
            if pass > 0 {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
            for account in scanMembers
            where activateAll || activatedIDs.contains(account.id) {
                if Task.isCancelled { return }
                guard webViewStore.existingWebView(for: account.id) != nil else {
                    continue
                }
                let result = await webViewStore.scanConversations(accountID: account.id)
                scannedAny = true
                store.recordScannedThreads(
                    groupID: groupID,
                    account: account,
                    scanned: result.threads,
                    pageNotFound: result.pageNotFound,
                    currentURLString: result.currentURLString
                )
            }
            if !activateAll {
                break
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
    @State private var fillTask: Task<Void, Never>?
    @State private var resultMessage: String?
    /// Initial page-info load, owned explicitly so
    /// onDisappear can cancel it the way .task did.
    @State private var pageInfoTask: Task<Void, Never>?
    @State private var isAppeared = false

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
                        .onChange(of: text) { _, newValue in
                            if newValue.count > 100_000 {
                                text = String(newValue.prefix(100_000))
                            }
                        }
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
                            UIPasteboard.general.string = text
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
            .onAppear {
                isAppeared = true
                // GCD, not .task: defer past the sheet's first
                // frame, then load in an owned task that
                // onDisappear cancels (below), matching the
                // old .task cancellation. The isAppeared
                // check covers a dismissal that lands before
                // this block runs; pageInfoTask == nil keeps
                // a duplicate onAppear from starting a second
                // load (onDisappear clears it, so a later
                // re-appear reloads as .task did).
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard isAppeared, pageInfoTask == nil
                        else { return }
                        pageInfoTask = Task {
                            targetID = candidates.first?.id
                            let info = await webViewStore
                                .currentPageInfo(
                                    accountID: sourceAccount.id
                                )
                            // Do not overwrite text the user
                            // started typing while the page
                            // info was loading.
                            if text.isEmpty {
                                text = template(info: info)
                            }
                            isLoadingInfo = false
                        }
                    }
                }
            }
            .onDisappear {
                isAppeared = false
                pageInfoTask?.cancel()
                pageInfoTask = nil
                fillTask?.cancel()
                fillTask = nil
            }
        }
    }

    private func template(info: WebViewStore.CurrentPageInfo) -> String {
        let isChinese = L10n.resolvedLanguage(store.languageMode) == .zh
        var lines: [String] = []
        if isChinese {
            lines.append("请基于下面这段上下文继续对话。")
            if !info.title.isEmpty {
                lines.append("标题：\(String(info.title.prefix(512)))")
            }
            if !info.urlString.isEmpty {
                lines.append("原链接：\(String(info.urlString.prefix(4096)))")
            }
            lines.append("")
            lines.append("摘录：")
            lines.append(info.selectedText.isEmpty
                ? "（在原页面选中文字后打开本功能可自动带入，或在此手动粘贴）"
                : String(info.selectedText.prefix(50_000)))
        } else {
            lines.append("Please continue the conversation based on the context below.")
            if !info.title.isEmpty {
                lines.append("Title: \(String(info.title.prefix(512)))")
            }
            if !info.urlString.isEmpty {
                lines.append("Original link: \(String(info.urlString.prefix(4096)))")
            }
            lines.append("")
            lines.append("Excerpt:")
            lines.append(info.selectedText.isEmpty
                ? "(Select text on the original page before opening this, or paste manually here.)"
                : String(info.selectedText.prefix(50_000)))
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
        // Capture the text being filled; edits during the wait
        // must not change what lands in the composer, and
        // dismissing the sheet cancels the fill instead of
        // filling a composer the user has moved on from.
        let fillText = text
        fillTask?.cancel()
        fillTask = Task { @MainActor in
            // Give the target page a moment to exist before filling.
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else {
                isFilling = false
                return
            }
            let filled = await webViewStore.fillComposer(
                accountID: target.id,
                text: fillText
            )
            isFilling = false
            guard !Task.isCancelled else { return }
            if filled {
                resultMessage = store.t("manual_continue_filled")
            } else {
                UIPasteboard.general.string = fillText
                resultMessage = store.t("manual_continue_fill_failed")
            }
        }
    }
}
