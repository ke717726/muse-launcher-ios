import SwiftUI

/// Account list with search filtering, drag reorder (edit mode),
/// swipe edit/delete and login-state indicators.
struct AccountListView: View {
    @ObservedObject var store: AccountStore
    var webViewStore: WebViewStore?
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var editingAccount: Account?
    @State private var showingAdd = false
    @State private var deletingAccounts: [Account] = []
    @State private var editMode: EditMode = .inactive
    @State private var showingCreateGroup = false
    @State private var editingGroup: WorkGroup?

    var onSelect: (Account) -> Void
    var onDelete: (Account) -> Void
    var onOpenGroup: (WorkGroup) -> Void = { _ in }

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
        let normalizedQuery = query
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let byID = Dictionary(
            store.accounts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var result = Filtered()
        var matchedMemberIDs: Set<UUID> = []
        // Duplicate ids (corrupt store) must not reach ForEach:
        // SwiftUI identity collisions render/drop rows
        // unpredictably. First record wins, as in byID above.
        var seenGroupIDs: Set<UUID> = []
        var seenAccountIDs: Set<UUID> = []
        for group in store.workGroups
        where seenGroupIDs.insert(group.id).inserted {
            let names = group.memberIDs.prefix(50)
                .compactMap { byID[$0]?.displayName }
            result.memberNames[group.id] = String(
                names.joined(separator: " · ").prefix(512)
            )
            if group.matches(normalizedQuery: normalizedQuery, memberNames: names) {
                result.groups.append(group)
                matchedMemberIDs.formUnion(group.memberIDs)
            }
        }
        result.accounts = store.accounts.filter { account in
            guard seenAccountIDs.insert(account.id).inserted else {
                return false
            }
            // Searching a group name/tag also surfaces its members.
            return account.matches(normalizedQuery: normalizedQuery)
                || matchedMemberIDs.contains(account.id)
        }
        return result
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let filteredSnapshot = filtered
        return NavigationStack {
            Group {
                if filteredSnapshot.accounts.isEmpty && filteredSnapshot.groups.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(store.t(
                            store.accounts.isEmpty && !isSearching
                                ? "empty_title" : "no_matching_accounts"
                        ))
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
                                    loginStateText: loginStateText(for: account),
                                    avatarCacheVersion: store.avatarCacheVersion,
                                    proxyWarningText: account.hasInvalidProxy
                                        ? store.t("proxy_invalid_blocked")
                                        : nil,
                                    deleteText: store.t("delete"),
                                    editText: store.t("edit"),
                                    editAccountText: store.t("edit_account"),
                                    deleteAccountText: store.t("delete_account"),
                                    onSelect: {
                                        onSelect(account)
                                        dismiss()
                                    },
                                    onEdit: { editingAccount = account },
                                    onDelete: { deletingAccounts = [account] }
                                )
                                .equatable()
                            }
                            .onMove { offsets, destination in
                                // Reordering is only meaningful on the full list.
                                guard !isSearching,
                                      offsets.allSatisfy({
                                          filteredSnapshot.accounts.indices
                                              .contains($0)
                                      }),
                                      (0...filteredSnapshot.accounts.count)
                                          .contains(destination) else {
                                    return
                                }
                                // Map rendered offsets to full-list
                                // indices by ID: the rendered list
                                // drops duplicate IDs, so raw
                                // offsets could move the wrong
                                // account in the store.
                                let fullIndexByID = Dictionary(
                                    store.accounts.enumerated().map {
                                        ($0.element.id, $0.offset)
                                    },
                                    uniquingKeysWith: { first, _ in first }
                                )
                                let mappedOffsets = IndexSet(
                                    offsets.compactMap {
                                        fullIndexByID[
                                            filteredSnapshot
                                                .accounts[$0].id
                                        ]
                                    }
                                )
                                let mappedDestination: Int
                                if destination
                                    < filteredSnapshot.accounts.count {
                                    mappedDestination = fullIndexByID[
                                        filteredSnapshot
                                            .accounts[destination].id
                                    ] ?? store.accounts.count
                                } else {
                                    mappedDestination =
                                        store.accounts.count
                                }
                                guard mappedOffsets.count
                                        == offsets.count else {
                                    return
                                }
                                store.moveAccounts(
                                    fromOffsets: mappedOffsets,
                                    toOffset: mappedDestination
                                )
                            }
                            .onDelete { offsets in
                                // Edit-mode multi-delete: confirm
                                // the whole selection at once
                                // (the old loop kept only the
                                // last account and silently
                                // spared the rest).
                                // Offsets are from the rendered
                                // snapshot; if the store changed
                                // under it, drop out-of-range
                                // rows instead of trapping.
                                deletingAccounts = offsets.compactMap {
                                    filteredSnapshot.accounts.indices
                                        .contains($0)
                                        ? filteredSnapshot.accounts[$0]
                                        : nil
                                }
                            }
                        }
                    }
                    .environment(\.editMode, $editMode)
                }
            }
            .navigationTitle(store.t("account_list"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: store.t("search_accounts"))
            .onChange(of: query) { _, newValue in
                if newValue.count > 128 {
                    query = String(newValue.prefix(128))
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button(editMode == .active ? store.t("done") : store.t("edit")) {
                            withAnimation {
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
                Text(store.t("reorder_hint"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            }
            .sheet(isPresented: $showingAdd) {
                AccountEditView(store: store, webViewStore: webViewStore, account: nil)
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: store, webViewStore: webViewStore, account: account)
            }
            .sheet(isPresented: $showingCreateGroup) {
                WorkGroupEditView(store: store, group: nil)
            }
            .sheet(item: $editingGroup) { group in
                WorkGroupEditView(store: store, group: group)
            }
            .confirmationDialog(
                deletingAccounts.count > 1
                    ? String(
                        format: store.t("delete_accounts_title"),
                        "\(deletingAccounts.count)"
                    )
                    : store.t("delete_account_title"),
                isPresented: Binding(
                    get: { !deletingAccounts.isEmpty },
                    set: { if !$0 { deletingAccounts = [] } }
                ),
                titleVisibility: .visible
            ) {
                Button(store.t("delete"), role: .destructive) {
                    let targets = deletingAccounts
                    deletingAccounts = []
                    targets.forEach(onDelete)
                }
                Button(store.t("cancel"), role: .cancel) {
                    deletingAccounts = []
                }
            } message: {
                Text(deletingAccounts.count > 1
                    ? store.t("delete_accounts_message")
                        + AccountStore.nameList(
                            deletingAccounts.map(\.shareableName)
                        )
                    : store.t("delete_account_message"))
            }
            .onAppear {
                store.refreshLoginStates()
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
/// change this group (another account's login state, selection,
/// proxy revision) does not re-render every row in the list.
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
/// The avatar does not observe the store, so loginStateText
/// (login dot) and avatarCacheVersion (async avatar load
/// landing) are equality inputs that keep it live.
private struct AccountListRow: View, Equatable {
    var store: AccountStore
    var account: Account
    var isSelected: Bool
    var loginStateText: String
    var avatarCacheVersion: Int
    var proxyWarningText: String?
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
            && lhs.loginStateText == rhs.loginStateText
            && lhs.avatarCacheVersion == rhs.avatarCacheVersion
            && lhs.proxyWarningText == rhs.proxyWarningText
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
                        Text(String(
                            account.tags.prefix(20)
                                .joined(separator: " · ").prefix(256)
                        ))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Text(loginStateText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if let proxyWarningText {
                        // Retained-but-invalid proxy: loading is
                        // blocked fail-closed; say so in the
                        // list, not only in a one-time notice.
                        Label(
                            proxyWarningText,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption2)
                        .foregroundColor(.orange)
                    }
                }
                Spacer()
                if isSelected {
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
