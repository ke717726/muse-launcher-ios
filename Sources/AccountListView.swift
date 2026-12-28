import SwiftUI

/// Account list with search filtering, drag reorder (edit mode),
/// swipe edit/delete and login-state indicators.
struct AccountListView: View {
    @ObservedObject var store: AccountStore
    /// Login-state text/dots refresh from the narrow signal
    /// (1.5.8 (69)), not a whole-store publish.
    @ObservedObject private var loginSignal: LoginStateSignal
    var webViewStore: WebViewStore?
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    /// Debounced copy of `query` (150ms) that actually drives
    /// filtering, so fast typing does not re-filter and re-diff
    /// the list on every keystroke.
    @State private var debouncedQuery = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var editingAccount: Account?
    @State private var showingAdd = false
    @State private var deletingAccount: Account?
    @State private var editMode: EditMode = .inactive
    @State private var showingCreateGroup = false
    @State private var editingGroup: WorkGroup?
    /// Multi-select delete (edit mode): tapping a row toggles
    /// its check instead of selecting/dismissing.
    @State private var selectedIDs: Set<UUID> = []
    @State private var showingDeleteSelected = false

    var onSelect: (Account) -> Void
    var onDelete: (Account) -> Void
    var onOpenGroup: (WorkGroup) -> Void = { _ in }

    init(
        store: AccountStore,
        webViewStore: WebViewStore? = nil,
        onSelect: @escaping (Account) -> Void,
        onDelete: @escaping (Account) -> Void,
        onOpenGroup: @escaping (WorkGroup) -> Void = { _ in }
    ) {
        _store = ObservedObject(wrappedValue: store)
        _loginSignal = ObservedObject(
            wrappedValue: store.loginStateSignal
        )
        self.webViewStore = webViewStore
        self.onSelect = onSelect
        self.onDelete = onDelete
        self.onOpenGroup = onOpenGroup
    }

    /// Filtered groups/accounts plus each group's joined member
    /// names, computed in ONE pass per body evaluation. The old
    /// pair of computed properties recomputed filteredGroups for
    /// every non-matching account (and each group re-scanned all
    /// accounts for its members), and body then re-ran both
    /// properties several more times -- quadratic work on every
    /// search keystroke and every store publish.
    private struct Filtered {
        var groups: [WorkGroup] = []
        var accounts: [Account] = []
        var memberNames: [UUID: String] = [:]
    }

    private var filtered: Filtered {
        let normalizedQuery = debouncedQuery
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let byID = Dictionary(
            store.accounts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var result = Filtered()
        var matchedMemberIDs: Set<UUID> = []
        for group in store.workGroups {
            let names = group.memberIDs.compactMap { byID[$0]?.displayName }
            result.memberNames[group.id] = names.joined(separator: " · ")
            if group.matches(normalizedQuery: normalizedQuery, memberNames: names) {
                result.groups.append(group)
                matchedMemberIDs.formUnion(group.memberIDs)
            }
        }
        result.accounts = store.accounts.filter { account in
            // Searching a group name/tag also surfaces its members.
            account.matches(normalizedQuery: normalizedQuery) || matchedMemberIDs.contains(account.id)
        }
        return result
    }

    private var isSearching: Bool {
        // Matches the list actually shown (debounced), so the
        // onMove guard agrees with the rows on screen.
        !debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        _ = loginSignal.states.count
        let filteredSnapshot = filtered
        return NavigationStack {
            Group {
                if filteredSnapshot.accounts.isEmpty && filteredSnapshot.groups.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(store.t("no_matching_accounts"))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !filteredSnapshot.groups.isEmpty {
                            Section(store.t("work_groups")) {
                                ForEach(filteredSnapshot.groups) { group in
                                    GroupListRow(
                                        group: group,
                                        memberNames: filteredSnapshot.memberNames[group.id] ?? "",
                                        editText: store.t("group_edit"),
                                        onOpen: {
                                            onOpenGroup(group)
                                            dismiss()
                                        },
                                        onEdit: { editingGroup = group }
                                    )
                                    .equatable()
                                }
                            }
                        }
                        Section(store.t("account_list")) {
                            ForEach(filteredSnapshot.accounts) { account in
                                AccountListRow(
                                    store: store,
                                    account: account,
                                    isSelected: account.id == store.selectedAccountID,
                                    isMultiSelecting: editMode == .active,
                                    isChecked: selectedIDs.contains(account.id),
                                    loginStateText: loginStateText(for: account),
                                    deleteText: store.t("delete"),
                                    editText: store.t("edit"),
                                    editAccountText: store.t("edit_account"),
                                    deleteAccountText: store.t("delete_account"),
                                    onSelect: {
                                        if editMode == .active {
                                            if selectedIDs.contains(account.id) {
                                                selectedIDs.remove(account.id)
                                            } else {
                                                selectedIDs.insert(account.id)
                                            }
                                        } else {
                                            onSelect(account)
                                            dismiss()
                                        }
                                    },
                                    onEdit: { editingAccount = account },
                                    onDelete: { deletingAccount = account }
                                )
                                .equatable()
                            }
                            .onMove { offsets, destination in
                                // Reordering is only meaningful on the full list.
                                guard !isSearching else { return }
                                // Offsets index the rendered snapshot;
                                // a store change since render must not
                                // turn them into an out-of-range move
                                // (moveAccounts re-validates too).
                                let count = filteredSnapshot.accounts.count
                                guard !offsets.isEmpty,
                                      offsets.allSatisfy({ $0 >= 0 && $0 < count }),
                                      destination >= 0, destination <= count
                                else { return }
                                store.moveAccounts(fromOffsets: offsets, toOffset: destination)
                            }
                            .onDelete { offsets in
                                // Bounds-check against the rendered
                                // snapshot, and handle every offset:
                                // the old loop overwrote
                                // deletingAccount, so a multi-offset
                                // delete only ever confirmed the last.
                                let targets = offsets.compactMap { index in
                                    filteredSnapshot.accounts.indices
                                        .contains(index)
                                        ? filteredSnapshot.accounts[index]
                                        : nil
                                }
                                if targets.count == 1 {
                                    deletingAccount = targets[0]
                                } else if targets.count > 1 {
                                    selectedIDs = Set(targets.map(\.id))
                                    showingDeleteSelected = true
                                }
                            }
                        }
                    }
                    .environment(\.editMode, $editMode)
                }
            }
            .navigationTitle(store.t("account_list"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text(store.t("search_accounts")))
            .onChange(of: query) { _, newValue in
                searchDebounceTask?.cancel()
                searchDebounceTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                    debouncedQuery = newValue
                }
            }
            .onDisappear {
                searchDebounceTask?.cancel()
                searchDebounceTask = nil
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button(editMode == .active ? store.t("done") : store.t("edit")) {
                            withAnimation {
                                if editMode == .active {
                                    selectedIDs.removeAll()
                                }
                                editMode = editMode == .active ? .inactive : .active
                            }
                        }
                        Menu {
                            Button {
                                showingAdd = true
                            } label: {
                                Label(store.t("add_account"), systemImage: "person.badge.plus")
                            }
                            Button {
                                showingCreateGroup = true
                            } label: {
                                Label(store.t("group_create"), systemImage: "person.2")
                            }
                            .disabled(store.accounts.count < 2)
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(store.t("add"))
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if editMode == .active {
                    Button(role: .destructive) {
                        showingDeleteSelected = true
                    } label: {
                        Text(
                            store.t("delete_selected")
                                + " (\(selectedIDs.count))"
                        )
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .disabled(selectedIDs.isEmpty)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                } else {
                    Text(store.t("reorder_hint"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 6)
                }
            }
            .sheet(isPresented: $showingAdd) {
                AccountEditView(store: store, webViewStore: webViewStore, account: nil)
                    .opaqueSheetBackground()
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: store, webViewStore: webViewStore, account: account)
                    .opaqueSheetBackground()
            }
            .sheet(isPresented: $showingCreateGroup) {
                WorkGroupEditView(store: store, group: nil)
                    .opaqueSheetBackground()
            }
            .sheet(item: $editingGroup) { group in
                WorkGroupEditView(store: store, group: group)
                    .opaqueSheetBackground()
            }
            .confirmationDialog(
                store.t("delete_account_title"),
                isPresented: Binding(
                    get: { deletingAccount != nil },
                    set: { if !$0 { deletingAccount = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(store.t("delete"), role: .destructive) {
                    if let deletingAccount {
                        onDelete(deletingAccount)
                    }
                    deletingAccount = nil
                }
                Button(store.t("cancel"), role: .cancel) {
                    deletingAccount = nil
                }
            } message: {
                Text(store.t("delete_account_message"))
            }
            .confirmationDialog(
                store.t("delete_selected_title"),
                isPresented: $showingDeleteSelected,
                titleVisibility: .visible
            ) {
                Button(
                    store.t("delete_selected")
                        + " (\(selectedIDs.count))",
                    role: .destructive
                ) {
                    // Snapshot first: onDelete mutates the
                    // store (and selection) per account. Each
                    // deletion keeps its own commit/failure
                    // semantics; survivors stay checked.
                    let targets = store.accounts.filter {
                        selectedIDs.contains($0.id)
                    }
                    for account in targets {
                        onDelete(account)
                    }
                    selectedIDs = selectedIDs.intersection(
                        Set(store.accounts.map(\.id))
                    )
                    if selectedIDs.isEmpty {
                        withAnimation { editMode = .inactive }
                    }
                }
                Button(store.t("cancel"), role: .cancel) {}
            } message: {
                Text(store.t("delete_account_message"))
            }
            .onAppear {
                // T2: defer cookie refresh past sheet animation.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    store.refreshLoginStates()
                }
            }
        }
    }

    private func loginStateText(for account: Account) -> String {
        switch store.loginStates[account.id] ?? .unknown {
        case .loggedIn: return store.t("logged_in")
        case .loggedOut: return store.t("logged_out")
        case .unknown: return store.t("login_unknown")
        }
    }
}

/// One group row. Equatable so a store publish that does not
/// change this group (another account's login state or
/// selection) does not re-render every row in the list.
/// Closures are excluded from equality: they capture the same
/// group value the equality check already compared.
private struct GroupListRow: View, Equatable {
    var group: WorkGroup
    var memberNames: String
    var editText: String
    var onOpen: () -> Void
    var onEdit: () -> Void

    static func == (lhs: GroupListRow, rhs: GroupListRow) -> Bool {
        lhs.group == rhs.group && lhs.memberNames == rhs.memberNames
            && lhs.editText == rhs.editText
    }

    var body: some View {
        Button {
            onOpen()
        } label: {
            HStack(spacing: 12) {
                WorkGroupAvatarView(group: group, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name)
                        .font(.body.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(memberNames)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onEdit()
            } label: {
                Label(editText, systemImage: "pencil")
            }
        }
    }
}

/// One account row; same Equatable isolation as GroupListRow.
/// The avatar subview still observes the store itself, so login
/// dots and avatar images stay live even when the row is skipped.
private struct AccountListRow: View, Equatable {
    var store: AccountStore
    var account: Account
    var isSelected: Bool
    var isMultiSelecting: Bool = false
    var isChecked: Bool = false
    var loginStateText: String
    var deleteText: String
    var editText: String
    var editAccountText: String
    var deleteAccountText: String
    var onSelect: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void

    static func == (lhs: AccountListRow, rhs: AccountListRow) -> Bool {
        lhs.account == rhs.account
            && lhs.isSelected == rhs.isSelected
            && lhs.isMultiSelecting == rhs.isMultiSelecting
            && lhs.isChecked == rhs.isChecked
            && lhs.loginStateText == rhs.loginStateText
            && lhs.deleteText == rhs.deleteText
            && lhs.editText == rhs.editText
            && lhs.editAccountText == rhs.editAccountText
            && lhs.deleteAccountText == rhs.deleteAccountText
    }

    var body: some View {
        Button {
            onSelect()
        } label: {
            HStack(spacing: 12) {
                if isMultiSelecting {
                    Image(
                        systemName: isChecked
                            ? "checkmark.circle.fill" : "circle"
                    )
                    .foregroundColor(
                        isChecked ? .accentColor : .secondary
                    )
                }
                AccountAvatarView(store: store, account: account, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if let identity = account.identity,
                       identity != account.displayName {
                        Text(identity)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    if !account.tags.isEmpty {
                        Text(account.tags.joined(separator: " · "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Text(loginStateText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isSelected && !isMultiSelecting {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(deleteText, systemImage: "trash")
            }
            Button {
                onEdit()
            } label: {
                Label(editText, systemImage: "pencil")
            }
            .tint(.blue)
        }
        .contextMenu {
            Button {
                onEdit()
            } label: {
                Label(editAccountText, systemImage: "pencil")
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(deleteAccountText, systemImage: "trash")
            }
        }
    }
}
