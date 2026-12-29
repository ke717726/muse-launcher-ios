import PhotosUI
import UIKit
import QuickLook
import SwiftUI

/// Import-progress overlay (66): the only view observing
/// the progress reporter, so copy-progress ticks redraw
/// this card alone instead of the whole detail page.
struct SharedSpaceImportOverlay: View {
    @ObservedObject var reporter: SharedSpaceImportProgress
    var isWorking: Bool
    var workingText: String

    var body: some View {
        if isWorking || reporter.progress != nil {
            VStack(spacing: 10) {
                if let progress = reporter.progress {
                    ProgressView(
                        value: min(1, max(0, progress))
                    ) {
                        Text(reporter.importingName ?? workingText)
                            .lineLimit(1)
                    }
                    .frame(width: 220)
                } else {
                    ProgressView(workingText)
                }
            }
            .padding()
            .surfaceCard(cornerRadius: 16)
        }
    }
}

/// Shared-space list: every space with its locked binding, plus
/// create and .musespace.zip import entry points.
struct SharedSpaceListView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var spaceStore: SharedSpaceStore
    /// (spaceID, entryIDs, target account) — ContentView switches to
    /// the target account and performs the feed.
    var onFeed: (UUID, [UUID], Account) -> Void
    var onSelectAccount: (Account) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingCreate = false
    @State private var showingZipImporter = false
    @State private var notice: String?
    @State private var isWorking = false

    var body: some View {
        let accountsByID = Dictionary(
            store.accounts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return NavigationStack {
            Group {
                if spaceStore.spaces.isEmpty {
                    emptyView
                } else {
                    List {
                        Section {
                            ForEach(spaceStore.spaces) { space in
                                NavigationLink {
                                    SharedSpaceDetailView(
                                        store: store,
                                        spaceStore: spaceStore,
                                        spaceID: space.id,
                                        onFeed: onFeed,
                                        onSelectAccount: onSelectAccount
                                    )
                                } label: {
                                    spaceRow(space, accountsByID: accountsByID)
                                }
                            }
                        } footer: {
                            Text(store.t("space_list_note"))
                        }
                    }
                }
            }
            .navigationTitle(store.t("shared_spaces"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            showingCreate = true
                        } label: {
                            Label(store.t("space_create"), systemImage: "folder.badge.plus")
                        }
                        Button {
                            showingZipImporter = true
                        } label: {
                            Label(store.t("space_import_zip"), systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(store.t("space_create"))
                }
            }
            .overlay {
                if isWorking {
                    ProgressView(store.t("working"))
                        .padding()
                        .surfaceCard(cornerRadius: 16)
                }
            }
            .sheet(isPresented: $showingCreate) {
                SharedSpaceCreateView(store: store, spaceStore: spaceStore)
                    .opaqueSheetBackground()
            }
            .sheet(item: pendingImportBinding) { pending in
                SharedSpaceCreateView(
                    store: store,
                    spaceStore: spaceStore,
                    pendingImport: pending.value
                )
                .opaqueSheetBackground()
            }
            .fileImporter(
                isPresented: $showingZipImporter,
                allowedContentTypes: [.zip, .data],
                allowsMultipleSelection: false
            ) { result in
                handlePickedZip(result)
            }
            .alert(store.t("shared_spaces"), isPresented: Binding(
                get: { notice != nil },
                set: { if !$0 { notice = nil } }
            )) {
                Button(store.t("ok"), role: .cancel) { notice = nil }
            } message: {
                Text(notice ?? "")
            }
        }
    }

    private var emptyView: some View {
        VStack(spacing: 16) {
            Image(systemName: "folder")
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            Text(store.t("space_empty_title"))
                .font(.title3.weight(.semibold))
            Text(store.t("space_empty_message"))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                showingCreate = true
            } label: {
                Label(store.t("space_create"), systemImage: "folder.badge.plus")
                    .frame(maxWidth: 280)
            }
            .prominentButton()
            Button {
                showingZipImporter = true
            } label: {
                Label(store.t("space_import_zip"), systemImage: "square.and.arrow.down")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func spaceRow(
        _ space: SharedSpace,
        accountsByID: [UUID: Account]
    ) -> some View {
        // Count only: entries(for:) sorts, which a row never needs.
        let count = spaceStore.entriesBySpace[space.id]?.count ?? 0
        let size = spaceStore.totalSize(for: space.id)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: space.colorHex))
                    .frame(width: 42, height: 42)
                Image(systemName: "folder.fill")
                    .foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(space.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(boundSummary(space, accountsByID: accountsByID))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Text("\(count) \(store.t("space_files_unit")) · \(Self.byteText(size))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if spaceStore.degradedSpaceIDs.contains(space.id) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .accessibilityLabel(store.t("space_degraded"))
            }
        }
        .padding(.vertical, 2)
    }

    private func boundSummary(
        _ space: SharedSpace,
        accountsByID: [UUID: Account]
    ) -> String {
        let names = space.boundAccounts.map { bound in
            accountsByID[bound.id]?.displayName ?? bound.name
        }
        return store.t("space_bound_to") + names.joined(separator: ", ")
    }

    /// Shared formatter: the class-method convenience builds a
    /// new ByteCountFormatter per call, and this runs per row
    /// per body pass. Main-actor UI use only.
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func byteText(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: bytes)
    }

    // MARK: Zip import

    private struct PendingBox: Identifiable {
        let id = UUID()
        let value: SharedSpaceStore.PendingSpaceImport
    }

    @State private var pendingBox: PendingBox?

    private var pendingImportBinding: Binding<PendingBox?> {
        Binding(
            get: { pendingBox },
            set: { pendingBox = $0 }
        )
    }

    private func handlePickedZip(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            // Security-scoped access is balanced on the main actor
            // around the detached work below; the scope stays held
            // for the whole read because this task only resumes
            // (and runs the defer) after the detached task ends.
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            // Copying (up to 560MB, bounded and chunked),
            // parsing/inflating and spilling the entries to
            // staging files can all be slow for big bundles; keep
            // them off the main actor, only the UI state update
            // below runs on it. The archive bytes are never loaded
            // whole into memory, and the pending import holds
            // staging file URLs, not data.
            let parsed = await Task.detached(priority: .userInitiated) {
                SharedSpaceStore.parseSpaceArchive(url: url)
            }.value
            switch parsed {
            case .success(let pending):
                pendingBox = PendingBox(value: pending)
            case .failure(.tooLarge):
                notice = store.t("space_import_too_large")
            case .failure(.missingFiles):
                notice = store.t("space_import_missing")
            case .failure(.saveFailed):
                notice = store.t("save_failed")
            case .failure(.invalidArchive):
                notice = store.t("space_import_invalid")
            }
        }
    }
}

/// Create a space (or commit a zip import): name + explicit account
/// binding. Nobody is preselected, and the binding locks on save.
struct SharedSpaceCreateView: View {
    @ObservedObject var store: AccountStore
    /// Plain reference (save action only): observing it
    /// re-rendered this form on every shared-space publish
    /// while typing the space name.
    var spaceStore: SharedSpaceStore
    var pendingImport: SharedSpaceStore.PendingSpaceImport?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var colorHex: String = AccountPalette.colors[4]
    @State private var selectedIDs: Set<UUID> = []
    @State private var isWorking = false
    /// Set once an import commits (which discards its staging
    /// files itself), so `onDisappear` only cleans up staging
    /// for a cancelled import.
    @State private var committedImport = false
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("name")) {
                    TextField(store.t("space_name_placeholder"), text: $name)
                    colorPicker
                }
                Section {
                    ForEach(store.accounts) { account in
                        Button {
                            toggle(account.id)
                        } label: {
                            HStack(spacing: 12) {
                                AccountAvatarView(store: store, account: account, size: 34)
                                Text(account.displayName)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: selectedIDs.contains(account.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(selectedIDs.contains(account.id)
                                                     ? .accentColor : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text(store.t("space_bind_accounts"))
                } footer: {
                    Text(store.t("space_bind_locked_note"))
                }
                if let pendingImport {
                    Section {
                        Text("\(pendingImport.files.count) \(store.t("space_files_unit"))")
                            .foregroundColor(.secondary)
                    } header: {
                        Text(store.t("space_import_zip"))
                    }
                }
            }
            .navigationTitle(pendingImport == nil
                             ? store.t("space_create")
                             : store.t("space_import_zip"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                        .disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) { save() }
                        .disabled(!isValid || isWorking)
                }
            }
            .overlay {
                if isWorking {
                    ProgressView(store.t("working"))
                        .padding()
                        .surfaceCard(cornerRadius: 16)
                }
            }
            // A commit streams from the staging files; dismissing
            // mid-commit would discard them under the copy and
            // roll the import back, so the sheet stays put (and
            // Cancel is disabled) until it finishes.
            .interactiveDismissDisabled(isWorking)
            .onAppear {
                if let pendingImport, name.isEmpty {
                    name = pendingImport.suggestedName
                    colorHex = pendingImport.colorHex
                }
            }
            .onDisappear {
                // Cancelled import: its spilled staging files are
                // nobody else's to clean up. A committed import
                // already discarded them; a failed commit keeps
                // them only while this sheet is up for a retry.
                if let pendingImport, !committedImport {
                    pendingImport.discardStaging()
                }
            }
            .alert(store.t("shared_spaces"), isPresented: Binding(
                get: { notice != nil },
                set: { if !$0 { notice = nil } }
            )) {
                Button(store.t("ok"), role: .cancel) { notice = nil }
            } message: {
                Text(notice ?? "")
            }
        }
    }

    private var colorPicker: some View {
        PaletteColorPicker(
            selection: $colorHex,
            diameter: 28,
            spacing: 10,
            selectionStyle: .checkmark
        )
        .padding(.vertical, 4)
    }

    private var isValid: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 32 && !selectedIDs.isEmpty
    }

    private func toggle(_ id: UUID) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func save() {
        let bound = store.accounts
            .filter { selectedIDs.contains($0.id) }
            // Snapshot the shareable name only: bound names are
            // persisted in workspaces.json and shown after the
            // account is deleted; the detected email/phone
            // (displayName) must not be stored there.
            .map { SharedSpace.BoundAccount(id: $0.id, name: $0.shareableName) }
        guard !bound.isEmpty else { return }
        if let pendingImport {
            isWorking = true
            Task { @MainActor in
                defer { isWorking = false }
                let result = await spaceStore.commitSpaceImport(
                    pendingImport,
                    name: name,
                    boundAccounts: bound
                )
                switch result {
                case .success:
                    committedImport = true
                    dismiss()
                case .failure:
                    notice = store.t("save_failed")
                }
            }
        } else if spaceStore.createSpace(
            name: name,
            colorHex: colorHex,
            boundAccounts: bound
        ) != nil {
            dismiss()
        } else {
            notice = store.t("save_failed")
        }
    }
}

/// One space: bound-account header, file list, import/feed actions.
/// File visibility and writing are gated on the currently selected
/// account being in the locked binding set; when every bound account
/// has been deleted the space becomes read-only recovery (preview /
/// share / export / delete) with feeding disabled.
struct SharedSpaceDetailView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var spaceStore: SharedSpaceStore
    let spaceID: UUID
    var onFeed: (UUID, [UUID], Account) -> Void
    var onSelectAccount: (Account) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<UUID> = []
    @State private var showingFileImporter = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showingPhotoPicker = false
    @State private var videoItem: PhotosPickerItem?
    @State private var showingVideoPicker = false
    @State private var showingTextEditor = false
    @State private var previewURL: URL?
    @State private var renamingEntry: SharedFileEntry?
    @State private var renameText: String = ""
    @State private var deletingEntry: SharedFileEntry?
    @State private var showingRenameSpace = false
    @State private var spaceNameText: String = ""
    @State private var showingDeleteSpace = false
    @State private var feedEntryIDs: [UUID]?
    @State private var notice: String?
    @State private var isWorking = false

    private var space: SharedSpace? {
        spaceStore.space(id: spaceID)
    }

    private var liveBound: [Account] {
        spaceStore.liveBoundAccounts(spaceID: spaceID, accounts: store.accounts)
    }

    private var actingAccount: Account? {
        store.selectedAccount
    }

    /// Lock state comes from the store's one `accessLevel` decision
    /// (built on `canUse`), the same gate export enforces in the
    /// data layer, so UI and store cannot disagree.
    private var accessLevel: SharedSpaceStore.SharedSpaceAccess {
        spaceStore.accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccount?.id,
            liveAccountIDs: Set(store.accounts.map(\.id))
        )
    }

    private var actingIsBound: Bool {
        accessLevel == .usable
    }

    /// Locked = bound accounts still exist but the selected one is not
    /// among them. Files stay hidden until a bound account is active.
    private var isLocked: Bool {
        accessLevel == .locked
    }

    private var isOrphaned: Bool {
        // A missing space has no live bound account either; gating
        // treats it as orphaned, as before.
        accessLevel == .orphaned || accessLevel == .missing
    }

    var body: some View {
        // One snapshot per body pass. space/liveBound/accessLevel/
        // entries are computed properties that scan accounts and
        // build Sets; body, toolbar, content and the feed sheet
        // used to each recompute them (accessLevel alone ran via
        // isLocked + isOrphaned + actingIsBound on every pass).
        let currentSpace = space
        let access = accessLevel
        let live = liveBound
        let currentEntries = spaceStore.entries(for: spaceID)
        let accountsByID = Dictionary(
            store.accounts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return Group {
            if let currentSpace {
                content(
                    currentSpace,
                    access: access,
                    live: live,
                    entries: currentEntries,
                    accountsByID: accountsByID
                )
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text(store.t("space_gone"))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(currentSpace?.name ?? store.t("shared_spaces"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent(access: access, entriesEmpty: currentEntries.isEmpty) }
        .environment(\.editMode, $editMode)
        .overlay {
            SharedSpaceImportOverlay(
                reporter: spaceStore.importProgressReporter,
                isWorking: isWorking,
                workingText: store.t("working")
            )
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handlePickedFiles(result)
        }
        .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $photoItems,
            maxSelectionCount: 10,
            matching: .images
        )
        .photosPicker(
            isPresented: $showingVideoPicker,
            selection: $videoItem,
            matching: .videos
        )
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            importPhotos(items)
        }
        .onChange(of: videoItem) { _, item in
            guard let item else { return }
            videoItem = nil
            importVideo(item)
        }
        .quickLookPreview($previewURL)
        .sheet(item: $shareBox) { box in
            shareSheet(url: box.url)
                .opaqueSheetBackground()
        }
        .sheet(isPresented: $showingTextEditor) {
            textEditorSheet
                .opaqueSheetBackground()
        }
        .sheet(isPresented: feedTargetBinding) {
            feedTargetSheet(live: live)
                .opaqueSheetBackground()
        }
        .alert(store.t("space_rename_file"), isPresented: Binding(
            get: { renamingEntry != nil },
            set: { if !$0 { renamingEntry = nil } }
        )) {
            TextField(store.t("name"), text: $renameText)
            Button(store.t("cancel"), role: .cancel) { renamingEntry = nil }
            Button(store.t("save")) {
                if let renamingEntry {
                    _ = spaceStore.renameEntry(
                        spaceID: spaceID,
                        entryID: renamingEntry.id,
                        name: renameText
                    )
                }
                renamingEntry = nil
            }
        }
        .alert(store.t("space_rename"), isPresented: $showingRenameSpace) {
            TextField(store.t("name"), text: $spaceNameText)
            Button(store.t("cancel"), role: .cancel) {}
            Button(store.t("save")) {
                // Re-check at action time: the acting account may
                // have changed while the alert was up.
                guard !isLocked else { return }
                _ = spaceStore.renameSpace(id: spaceID, name: spaceNameText)
            }
        }
        .confirmationDialog(
            store.t("space_delete_file_title"),
            isPresented: Binding(
                get: { deletingEntry != nil },
                set: { if !$0 { deletingEntry = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(store.t("delete"), role: .destructive) {
                if let deletingEntry {
                    spaceStore.deleteEntry(spaceID: spaceID, entryID: deletingEntry.id)
                    selection.remove(deletingEntry.id)
                }
                deletingEntry = nil
            }
            Button(store.t("cancel"), role: .cancel) { deletingEntry = nil }
        }
        .confirmationDialog(
            store.t("space_delete_title"),
            isPresented: $showingDeleteSpace,
            titleVisibility: .visible
        ) {
            Button(store.t("delete"), role: .destructive) {
                guard !isLocked else { return }
                spaceStore.deleteSpace(id: spaceID)
                dismiss()
            }
            Button(store.t("cancel"), role: .cancel) {}
        } message: {
            Text(store.t("space_delete_message"))
        }
        .alert(store.t("shared_spaces"), isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button(store.t("ok"), role: .cancel) { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    @ToolbarContentBuilder
    private func toolbarContent(
        access: SharedSpaceStore.SharedSpaceAccess,
        entriesEmpty: Bool
    ) -> some ToolbarContent {
        let locked = access == .locked
        ToolbarItemGroup(placement: .primaryAction) {
            if editMode == .active {
                Button(store.t("done")) {
                    editMode = .inactive
                    selection = []
                }
            } else {
                Menu {
                    // Locked: no rename/export/delete until a bound
                    // account is active (export is also refused in
                    // the store). Orphaned keeps them as recovery.
                    Button {
                        showingRenameSpace = true
                        spaceNameText = space?.name ?? ""
                    } label: {
                        Label(store.t("space_rename"), systemImage: "pencil")
                    }
                    .disabled(locked)
                    Button {
                        exportZip()
                    } label: {
                        Label(store.t("space_export_zip"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(locked)
                    if !entriesEmpty {
                        Button {
                            editMode = .active
                        } label: {
                            Label(store.t("space_select_files"), systemImage: "checkmark.circle")
                        }
                        .disabled(locked)
                    }
                    Button(role: .destructive) {
                        showingDeleteSpace = true
                    } label: {
                        Label(store.t("space_delete"), systemImage: "trash")
                    }
                    .disabled(locked)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(store.t("space_options"))
            }
        }
        if editMode == .active, !selection.isEmpty {
            ToolbarItem(placement: .bottomBar) {
                Button {
                    requestFeed(entryIDs: Array(selection))
                } label: {
                    Label(
                        "\(store.t("space_feed")) (\(selection.count))",
                        systemImage: "paperplane"
                    )
                }
                .disabled(locked || access == .orphaned || access == .missing)
            }
        }
    }

    @ViewBuilder
    private func content(
        _ space: SharedSpace,
        access: SharedSpaceStore.SharedSpaceAccess,
        live: [Account],
        entries: [SharedFileEntry],
        accountsByID: [UUID: Account]
    ) -> some View {
        let locked = access == .locked
        let orphaned = access == .orphaned || access == .missing
        List(selection: $selection) {
            Section {
                boundHeader(space, accountsByID: accountsByID)
                if spaceStore.degradedSpaceIDs.contains(spaceID) {
                    Label(store.t("space_degraded_note"), systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundColor(.orange)
                    Button {
                        spaceStore.recoverDegradedSpace(
                            spaceID: spaceID
                        )
                    } label: {
                        Label(
                            store.t("space_recover_manifest"),
                            systemImage: "wrench.and.screwdriver"
                        )
                    }
                }
            }
            if locked {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(store.t("space_locked_title"), systemImage: "lock.fill")
                            .font(.headline)
                        Text(store.t("space_locked_message"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        ForEach(live) { account in
                            Button {
                                onSelectAccount(account)
                            } label: {
                                Label(
                                    "\(store.t("space_switch_to")) \(account.displayName)",
                                    systemImage: "person.crop.circle"
                                )
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                if orphaned {
                    Section {
                        Label(store.t("space_orphaned_note"), systemImage: "person.crop.circle.badge.xmark")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                Section {
                    importMenu(actingIsBound: access == .usable)
                }
                Section(store.t("space_files")) {
                    if entries.isEmpty {
                        Text(store.t("space_no_files"))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(entries) { entry in
                            entryRow(entry, locked: locked, orphaned: orphaned)
                                .tag(entry.id)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func boundHeader(
        _ space: SharedSpace,
        accountsByID: [UUID: Account]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(store.t("space_bound_accounts"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(space.boundAccounts, id: \.id) { bound in
                        let live = accountsByID[bound.id]
                        HStack(spacing: 6) {
                            if let live {
                                AccountAvatarView(store: store, account: live, size: 22)
                            } else {
                                Image(systemName: "person.crop.circle.badge.xmark")
                                    .foregroundColor(.secondary)
                            }
                            Text(live?.displayName ?? bound.name)
                                .font(.caption)
                                .lineLimit(1)
                                .foregroundColor(live == nil ? .secondary : .primary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.secondary.opacity(0.12))
                        )
                    }
                }
            }
            Text(store.t("space_bind_locked_note"))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func importMenu(actingIsBound: Bool) -> some View {
        Menu {
            Button {
                showingFileImporter = true
            } label: {
                Label(store.t("space_import_files"), systemImage: "folder")
            }
            Button {
                showingPhotoPicker = true
            } label: {
                Label(store.t("space_import_photos"), systemImage: "photo.on.rectangle")
            }
            Button {
                showingVideoPicker = true
            } label: {
                Label(store.t("space_import_video"), systemImage: "film")
            }
            Button {
                pasteFromClipboard()
            } label: {
                Label(store.t("space_paste_text"), systemImage: "doc.on.clipboard")
            }
            Button {
                showingTextEditor = true
            } label: {
                Label(store.t("space_add_text"), systemImage: "square.and.pencil")
            }
        } label: {
            Label(store.t("space_add_file"), systemImage: "plus.circle.fill")
                .font(.body.weight(.semibold))
        }
        .disabled(!actingIsBound)
    }

    private func entryRow(
        _ entry: SharedFileEntry,
        locked: Bool,
        orphaned: Bool
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.kind.systemImage)
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.fileName)
                    .font(.body)
                    .lineLimit(2)
                Text(entrySubtitle(entry))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !entry.summary.isEmpty {
                    Text(entry.summary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            if entry.size > SharedSpaceStore.maxFeedSize {
                Image(systemName: "exclamationmark.circle")
                    .foregroundColor(.secondary)
                    .accessibilityLabel(store.t("space_feed_too_large_hint"))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if editMode != .active {
                previewURL = spaceStore.fileURL(spaceID: spaceID, entry: entry)
            }
        }
        .contextMenu {
            Button {
                requestFeed(entryIDs: [entry.id])
            } label: {
                Label(store.t("space_feed"), systemImage: "paperplane")
            }
            .disabled(locked || orphaned)
            Button {
                previewURL = spaceStore.fileURL(spaceID: spaceID, entry: entry)
            } label: {
                Label(store.t("space_preview"), systemImage: "eye")
            }
            Button {
                shareBox = ShareBox(url: spaceStore.fileURL(spaceID: spaceID, entry: entry))
            } label: {
                Label(store.t("space_share"), systemImage: "square.and.arrow.up")
            }
            Button {
                renameText = entry.fileName
                renamingEntry = entry
            } label: {
                Label(store.t("space_rename_file"), systemImage: "pencil")
            }
            Button(role: .destructive) {
                deletingEntry = entry
            } label: {
                Label(store.t("delete"), systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletingEntry = entry
            } label: {
                Label(store.t("delete"), systemImage: "trash")
            }
            Button {
                requestFeed(entryIDs: [entry.id])
            } label: {
                Label(store.t("space_feed"), systemImage: "paperplane")
            }
            .tint(.accentColor)
            .disabled(locked || orphaned)
        }
    }

    private static let entryDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private func entrySubtitle(_ entry: SharedFileEntry) -> String {
        var parts = [
            SharedSpaceListView.byteText(entry.size),
            Self.entryDateFormatter.string(from: entry.createdAt)
        ]
        if let source = entry.sourceAccountName, !source.isEmpty {
            parts.append(source)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Sheets

    private struct ShareBox: Identifiable {
        let id = UUID()
        let url: URL
    }

    @State private var shareBox: ShareBox?

    private func shareSheet(url: URL) -> some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "doc")
                    .font(.system(size: 40))
                    .foregroundColor(.secondary)
                Text(url.lastPathComponent)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                ShareLink(item: url) {
                    Label(store.t("space_share"), systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .prominentButton()
                Spacer()
            }
            .padding()
            .navigationTitle(store.t("space_share"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }

    @State private var draftText: String = ""

    private var textEditorSheet: some View {
        NavigationStack {
            VStack(spacing: 12) {
                TextEditor(text: $draftText)
                    .frame(minHeight: 200)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.3))
                    }
                Text(store.t("space_add_text_note"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding()
            .navigationTitle(store.t("space_add_text"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) {
                        draftText = ""
                        showingTextEditor = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) {
                        let text = draftText
                        draftText = ""
                        showingTextEditor = false
                        importText(text)
                    }
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var feedTargetBinding: Binding<Bool> {
        Binding(
            get: { feedEntryIDs != nil },
            set: { if !$0 { feedEntryIDs = nil } }
        )
    }

    private func feedTargetSheet(live: [Account]) -> some View {
        NavigationStack {
            List {
                Section {
                    ForEach(live) { account in
                        Button {
                            let ids = feedEntryIDs ?? []
                            feedEntryIDs = nil
                            onFeed(spaceID, ids, account)
                        } label: {
                            HStack(spacing: 12) {
                                AccountAvatarView(store: store, account: account, size: 36)
                                Text(account.displayName)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Spacer()
                                if account.id == actingAccount?.id {
                                    Text(store.t("space_current_account"))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text(store.t("space_feed_note"))
                }
            }
            .navigationTitle(store.t("space_feed_to"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { feedEntryIDs = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Actions

    private func requestFeed(entryIDs: [UUID]) {
        guard !entryIDs.isEmpty, !isLocked, !isOrphaned else { return }
        if liveBound.count == 1, let only = liveBound.first {
            onFeed(spaceID, entryIDs, only)
        } else {
            feedEntryIDs = entryIDs
        }
    }

    private func exportZip() {
        guard !isLocked else { return }
        // Snapshot the acting/live accounts at tap time; the store
        // re-checks them against the binding before exporting.
        let actingAccountID = actingAccount?.id
        let liveAccountIDs = Set(store.accounts.map(\.id))
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            if let url = await spaceStore.exportSpaceZipAsync(
                spaceID: spaceID,
                actingAccountID: actingAccountID,
                liveAccountIDs: liveAccountIDs
            ) {
                // Post-export re-verification (68 audit P2):
                // the binding/live set may have changed during
                // the detached build; a now-locked space's
                // archive must not reach the share sheet.
                let stillAllowed = !isLocked
                    && (actingAccountID.map { actingID in
                        store.accounts.contains(where: {
                            $0.id == actingID
                        })
                    } ?? true)
                if stillAllowed {
                    shareBox = ShareBox(url: url)
                } else {
                    try? FileManager.default.removeItem(at: url)
                    notice = store.t("space_not_bound")
                }
            } else {
                notice = store.t("save_failed")
            }
        }
    }

    private func handlePickedFiles(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, !urls.isEmpty else { return }
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            let outcome = await spaceStore.importFiles(
                spaceID: spaceID,
                urls: urls,
                actingAccount: actingAccount
            )
            reportImport(outcome, requested: urls.count)
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) {
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            var imported = 0
            for (index, item) in items.enumerated() {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      !data.isEmpty else {
                    continue
                }
                let ext = Self.imageExtension(for: data)
                let name = "photo-\(Self.stamp())-\(index + 1).\(ext)"
                let result = await spaceStore.importData(
                    spaceID: spaceID,
                    data: data,
                    displayName: name,
                    actingAccount: actingAccount
                )
                if case .success = result { imported += 1 }
            }
            reportImport(
                imported > 0 ? .success(imported) : .failure(.unreadable),
                requested: items.count
            )
        }
    }

    private func importVideo(_ item: PhotosPickerItem) {
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
                notice = store.t("space_import_failed")
                return
            }
            defer { try? FileManager.default.removeItem(at: movie.url) }
            var name = movie.url.lastPathComponent
            if (name as NSString).pathExtension.isEmpty {
                name += ".mov"
            }
            let result = await spaceStore.importOneFile(
                spaceID: spaceID,
                sourceURL: movie.url,
                displayName: name,
                sourceAccount: actingAccount
            )
            switch result {
            case .success:
                notice = store.t("space_import_done")
            case .failure(let error):
                notice = importErrorText(error)
            }
        }
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            notice = store.t("space_clipboard_empty")
            return
        }
        importText(text)
    }

    private func importText(_ text: String) {
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            let result = await spaceStore.importPastedText(
                spaceID: spaceID,
                text: text,
                actingAccount: actingAccount
            )
            switch result {
            case .success:
                notice = store.t("space_import_done")
            case .failure(let error):
                notice = importErrorText(error)
            }
        }
    }

    private func reportImport(
        _ outcome: Result<Int, SharedSpaceStore.ImportError>,
        requested: Int
    ) {
        switch outcome {
        case .success(let count):
            notice = count >= requested
                ? store.t("space_import_done")
                : "\(store.t("space_import_partial")) \(count)/\(requested)"
        case .failure(let error):
            notice = importErrorText(error)
        }
    }

    private func importErrorText(_ error: SharedSpaceStore.ImportError) -> String {
        switch error {
        case .notBound: return store.t("space_not_bound")
        case .tooLarge: return store.t("space_file_too_large")
        case .spaceFull: return store.t("space_full")
        case .unreadable: return store.t("space_import_failed")
        case .saveFailed: return store.t("save_failed")
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static func stamp() -> String {
        stampFormatter.string(from: Date())
    }

    private static func imageExtension(for data: Data) -> String {
        let head = [UInt8](data.prefix(12))
        if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF {
            return "jpg"
        }
        if head.count >= 4, head[0] == 0x89, head[1] == 0x50, head[2] == 0x4E, head[3] == 0x47 {
            return "png"
        }
        if head.count >= 6, head[0] == 0x47, head[1] == 0x49, head[2] == 0x46 {
            return "gif"
        }
        if head.count >= 12,
           head[4] == 0x66, head[5] == 0x74, head[6] == 0x79, head[7] == 0x70 {
            return "heic"
        }
        return "jpg"
    }
}

/// Video picked from the photo library, copied to a temp file by the
/// transferable machinery so large videos never load into memory.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let name = received.file.lastPathComponent.isEmpty
                ? "video-\(UUID().uuidString).mov"
                : received.file.lastPathComponent
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-\(UUID().uuidString)-\(name)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}
