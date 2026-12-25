import PhotosUI
import UIKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// First-wins de-duplication by identity for list rendering:
/// duplicate ids from a corrupt store must not reach ForEach
/// (SwiftUI identity collisions drop/mix rows).
private func dedupedByID<T: Identifiable>(_ items: [T]) -> [T]
where T.ID: Hashable {
    var seen: Set<T.ID> = []
    return items.filter { seen.insert($0.id).inserted }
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
    /// Saved handle for the zip-parse task: previously the
    /// task was fire-and-forget, so leaving the page could
    /// not cancel a multi-hundred-MB parse.
    @State private var workTask: Task<Void, Never>?

    var body: some View {
        let accountsByID = Dictionary(
            store.accounts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return NavigationStack {
            Group {
                if !spaceStore.isLoaded {
                    // Background launch load still running:
                    // never flash a false empty list (or let a
                    // create race the not-yet-loaded index).
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(store.t("working"))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if spaceStore.spaces.isEmpty {
                    emptyView
                } else {
                    List {
                        if spaceStore.indexRecoveredFromBackup
                            || !spaceStore.recoveredSpaceIDs.isEmpty {
                            Section {
                                Label(
                                    "共享空间数据已从备份恢复，请核对文件列表。 / Shared-space data was recovered from backup; please check the file list.",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(.footnote)
                                .foregroundColor(.orange)
                            }
                        }
                        Section {
                            ForEach(dedupedByID(spaceStore.spaces)) { space in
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
                    VStack(spacing: 10) {
                        ProgressView(store.t("working"))
                        Button(store.t("cancel"), role: .cancel) {
                            workTask?.cancel()
                        }
                    }
                    .padding()
                    .glassSurface(cornerRadius: 16)
                }
            }
            .onDisappear {
                workTask?.cancel()
            }
            .sheet(isPresented: $showingCreate) {
                SharedSpaceCreateView(store: store, spaceStore: spaceStore)
            }
            .sheet(item: pendingImportBinding) { pending in
                SharedSpaceCreateView(
                    store: store,
                    spaceStore: spaceStore,
                    pendingImport: pending.value
                )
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
            .glassProminentButton()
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
            if spaceStore.degradedSpaceIDs.contains(space.id)
                || spaceStore.recoveredSpaceIDs.contains(space.id) {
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
        let names = space.boundAccounts.prefix(50).map { bound in
            accountsByID[bound.id]?.displayName ?? bound.name
        }
        return store.t("space_bound_to")
            + String(names.joined(separator: ", ").prefix(512))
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
        byteFormatter.string(fromByteCount: max(bytes, 0))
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
        switch result {
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                notice = store.t("space_import_invalid")
            }
            return
        case .success(let urls):
            guard let url = urls.first else {
                notice = store.t("space_import_invalid")
                return
            }
            handlePickedZip(url)
        }
    }

    private func handlePickedZip(_ url: URL) {
        guard !isWorking else {
            notice = store.t("working")
            return
        }
        isWorking = true
        workTask = Task { @MainActor in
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
            // Cancellable detached parse: cancelling the page
            // task reaches the copy/extraction loops instead
            // of the parse running to completion unseen.
            let parsed = await SharedSpaceStore.runCancellableDetached {
                SharedSpaceStore.parseSpaceArchive(url: url)
            }
            if Task.isCancelled {
                if case .success(let pending) = parsed {
                    pending.discardStaging()
                }
                return
            }
            switch parsed {
            case .success(let pending):
                pendingBox = PendingBox(value: pending)
            case .failure(.tooLarge):
                notice = store.t("space_import_too_large")
            case .failure(.missingFiles):
                notice = store.t("space_import_missing")
            case .failure(.saveFailed):
                notice = store.t("save_failed")
            case .failure(.insufficientDisk):
                notice = store.t("space_insufficient_disk")
            case .failure(.invalidArchive):
                notice = store.t("space_import_invalid")
            case .failure(.cancelled):
                notice = store.t("space_operation_cancelled")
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
    /// Saved handle for the create/commit task so the cancel
    /// button (and page disappearance) can actually stop it;
    /// it used to be fire-and-forget.
    @State private var workTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("name")) {
                    TextField(store.t("space_name_placeholder"), text: $name)
                        .onChange(of: name) { _, newValue in
                            if newValue.count > 64 {
                                name = String(newValue.prefix(64))
                            }
                        }
                    colorPicker
                }
                Section {
                    ForEach(dedupedByID(store.accounts)) { account in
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
                    VStack(spacing: 10) {
                        ProgressView(store.t("working"))
                        Button(store.t("cancel"), role: .cancel) {
                            workTask?.cancel()
                        }
                    }
                    .padding()
                    .glassSurface(cornerRadius: 16)
                }
            }
            // A commit streams from the staging files; dismissing
            // mid-commit would discard them under the copy and
            // roll the import back, so the sheet stays put (and
            // Cancel is disabled) until it finishes.
            .interactiveDismissDisabled(isWorking)
            .onAppear {
                if let pendingImport, name.isEmpty {
                    name = String(pendingImport.suggestedName.prefix(32))
                    colorHex = pendingImport.colorHex
                }
            }
            .onDisappear {
                workTask?.cancel()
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
        HStack(spacing: 10) {
            ForEach(AccountPalette.colors, id: \.self) { hex in
                Button {
                    colorHex = hex
                } label: {
                    Circle()
                        .fill(Color(hex: hex))
                        .frame(width: 28, height: 28)
                        .overlay {
                            if colorHex == hex {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.white)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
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
            workTask = Task { @MainActor in
                defer { isWorking = false }
                let result = await spaceStore.commitSpaceImport(
                    pendingImport,
                    name: name,
                    boundAccounts: bound,
                    liveAccountIDs: { Set(store.accounts.map(\.id)) }
                )
                switch result {
                case .success:
                    committedImport = true
                    dismiss()
                case .failure(.insufficientDisk):
                    notice = store.t("space_insufficient_disk")
                case .failure(.tooLarge):
                    notice = store.t("space_import_too_large")
                case .failure(.missingFiles):
                    notice = store.t("space_import_missing")
                case .failure(.invalidArchive):
                    notice = store.t("space_import_invalid")
                case .failure(.saveFailed):
                    notice = store.t("save_failed")
                case .failure(.cancelled):
                    notice = store.t("space_operation_cancelled")
                }
            }
        } else {
            isWorking = true
            let spaceName = name
            let spaceColor = colorHex
            workTask = Task { @MainActor in
                defer { isWorking = false }
                switch await spaceStore.createSpaceOutcome(
                    name: spaceName,
                    colorHex: spaceColor,
                    boundAccounts: bound
                ) {
                case .created:
                    dismiss()
                case .cancelled:
                    notice = store.t("space_operation_cancelled")
                case .failed:
                    notice = store.t("save_failed")
                }
            }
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
    @State private var showingRepairConfirm = false
    /// Handles for every async operation this page starts
    /// (imports, export, rename, delete, repair). They used
    /// to be fire-and-forget `Task`s, so leaving the page
    /// cancelled nothing and heavy work ran to completion
    /// unseen. All are cancelled on disappear and from the
    /// working overlay's cancel button.
    @State private var workTasks: [UUID: Task<Void, Never>] = [:]

    private func runTracked(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        let id = UUID()
        let task = Task { @MainActor in
            await operation()
            workTasks.removeValue(forKey: id)
        }
        workTasks[id] = task
    }

    private func cancelWorkTasks() {
        for task in workTasks.values { task.cancel() }
        workTasks.removeAll()
    }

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
            if isWorking || spaceStore.importProgress != nil {
                VStack(spacing: 10) {
                    if let progress = spaceStore.importProgress {
                        ProgressView(value: min(1, max(0, progress))) {
                            Text(spaceStore.importingName ?? store.t("working"))
                                .lineLimit(1)
                        }
                        .frame(width: 220)
                    } else {
                        ProgressView(store.t("working"))
                    }
                    Button(store.t("cancel"), role: .cancel) {
                        cancelWorkTasks()
                    }
                }
                .padding()
                .glassSurface(cornerRadius: 16)
            }
        }
        .onDisappear {
            cancelWorkTasks()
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
        }
        .sheet(isPresented: $showingTextEditor) {
            textEditorSheet
        }
        .sheet(isPresented: feedTargetBinding) {
            feedTargetSheet(live: live)
        }
        .alert(store.t("space_rename_file"), isPresented: Binding(
            get: { renamingEntry != nil },
            set: { if !$0 { renamingEntry = nil } }
        )) {
            TextField(store.t("name"), text: $renameText)
                .onChange(of: renameText) { _, newValue in
                    if newValue.count > 512 {
                        renameText = String(newValue.prefix(512))
                    }
                }
            Button(store.t("cancel"), role: .cancel) { renamingEntry = nil }
            Button(store.t("save")) {
                let trimmedRename = renameText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedRename.isEmpty || trimmedRename.count > 255 {
                    // Explicit failure, not a silent no-op.
                    notice = store.t("save_failed")
                } else if let renamingEntry {
                    let entryID = renamingEntry.id
                    let newName = trimmedRename
                    runTracked {
                        switch await spaceStore.renameEntryOutcome(
                            spaceID: spaceID,
                            entryID: entryID,
                            name: newName
                        ) {
                        case .success:
                            break
                        case .cancelled:
                            notice = store.t(
                                "space_operation_cancelled"
                            )
                        case .failed:
                            notice = store.t("save_failed")
                        }
                    }
                }
                renamingEntry = nil
            }
        }
        .alert(store.t("space_rename"), isPresented: $showingRenameSpace) {
            TextField(store.t("name"), text: $spaceNameText)
                .onChange(of: spaceNameText) { _, newValue in
                    if newValue.count > 64 {
                        spaceNameText = String(newValue.prefix(64))
                    }
                }
            Button(store.t("cancel"), role: .cancel) {}
            Button(store.t("save")) {
                // Re-check at action time: the acting account may
                // have changed while the alert was up.
                guard !isLocked else { return }
                let newName = spaceNameText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !newName.isEmpty, newName.count <= 32 else {
                    notice = store.t("save_failed")
                    return
                }
                runTracked {
                    switch await spaceStore.renameSpaceOutcome(
                        id: spaceID, name: newName
                    ) {
                    case .success:
                        break
                    case .cancelled:
                        notice = store.t("space_operation_cancelled")
                    case .failed:
                        notice = store.t("save_failed")
                    }
                }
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
                    let entryID = deletingEntry.id
                    selection.remove(entryID)
                    runTracked {
                        switch await spaceStore.deleteEntryOutcome(
                            spaceID: spaceID, entryID: entryID
                        ) {
                        case .success:
                            break
                        case .cancelled:
                            notice = store.t(
                                "space_operation_cancelled"
                            )
                        case .failed:
                            notice = store.t("save_failed")
                        }
                    }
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
                runTracked {
                    // Only leave the space once the deletion is
                    // durable; a failed persist keeps the space
                    // and says so instead of dismissing as if
                    // it were deleted. A cancelled deletion is
                    // reported as cancelled, not save failure.
                    switch await spaceStore.deleteSpaceOutcome(
                        id: spaceID
                    ) {
                    case .success:
                        dismiss()
                    case .cancelled:
                        notice = store.t("space_operation_cancelled")
                    case .failed:
                        notice = store.t("save_failed")
                    }
                }
            }
            Button(store.t("cancel"), role: .cancel) {}
        } message: {
            Text(store.t("space_delete_message"))
        }
        .confirmationDialog(
            store.t("space_repair_confirm_title"),
            isPresented: $showingRepairConfirm,
            titleVisibility: .visible
        ) {
            Button(store.t("space_repair")) {
                repairDegradedSpace()
            }
            Button(store.t("cancel"), role: .cancel) {}
        } message: {
            Text(store.t("space_repair_confirm_message"))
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
                if spaceStore.recoveredSpaceIDs.contains(spaceID) {
                    Label(
                        "此空间的文件索引已从备份恢复，请核对文件列表。 / This space's file index was recovered from backup; please check the file list.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundColor(.orange)
                }
                if let saveError = spaceStore.saveError {
                    Label(store.t(saveError), systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundColor(.orange)
                }
                if spaceStore.degradedSpaceIDs.contains(spaceID) {
                    Label(store.t("space_degraded_note"), systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundColor(.orange)
                    // Repair / salvage exit: a degraded space
                    // used to offer only whole-space deletion.
                    // Locked spaces keep files hidden, so the
                    // actions appear only when usable/orphaned.
                    if !locked {
                        Button {
                            showingRepairConfirm = true
                        } label: {
                            Label(
                                store.t("space_repair"),
                                systemImage: "wrench.and.screwdriver"
                            )
                        }
                        .disabled(isWorking)
                        Button {
                            exportSalvageZip()
                        } label: {
                            Label(
                                store.t("space_salvage_export"),
                                systemImage: "square.and.arrow.up"
                            )
                        }
                        .disabled(isWorking)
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
                        ForEach(dedupedByID(live)) { account in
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
                        ForEach(dedupedByID(entries)) { entry in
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
        var seenBoundIDs: Set<UUID> = []
        let uniqueBound = space.boundAccounts.filter {
            seenBoundIDs.insert($0.id).inserted
        }
        return VStack(alignment: .leading, spacing: 8) {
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
                    ForEach(uniqueBound, id: \.id) { bound in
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
                Text(String(entry.fileName.prefix(512)))
                    .font(.body)
                    .lineLimit(2)
                Text(entrySubtitle(entry))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !entry.summary.isEmpty {
                    Text(String(entry.summary.prefix(1_000)))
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
            parts.append(String(source.prefix(128)))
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
                .glassProminentButton()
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
                    .onChange(of: draftText) { _, newValue in
                        if newValue.count > 1_000_000 {
                            draftText = String(newValue.prefix(1_000_000))
                        }
                    }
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
                    ForEach(dedupedByID(live)) { account in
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
        guard !isLocked, !isWorking else { return }
        // Snapshot the acting/live accounts at tap time; the store
        // re-checks them against the binding before exporting.
        let actingAccountID = actingAccount?.id
        let liveAccountIDs: @MainActor () -> Set<UUID> = { Set(store.accounts.map(\.id)) }
        isWorking = true
        runTracked {
            defer { isWorking = false }
            switch await spaceStore.exportSpaceZipAsync(
                spaceID: spaceID,
                actingAccountID: actingAccountID,
                liveAccountIDs: liveAccountIDs
            ) {
            case .success(let url):
                shareBox = ShareBox(url: url)
            case .failure(.insufficientDisk):
                notice = store.t("space_insufficient_disk")
            case .failure(.tooLarge):
                notice = store.t("space_export_too_large")
            case .failure(.missingFile):
                notice = store.t("space_export_missing_file")
            case .failure(.degraded):
                notice = store.t("space_degraded_note")
            case .failure(.notAllowed):
                notice = store.t("space_not_bound")
            case .failure(.cancelled):
                notice = store.t("space_operation_cancelled")
            case .failure(.saveFailed):
                notice = store.t("save_failed")
            }
        }
    }

    private func repairDegradedSpace() {
        guard !isLocked, !isWorking else { return }
        let actingAccountID = actingAccount?.id
        let liveAccountIDs: @MainActor () -> Set<UUID> = { Set(store.accounts.map(\.id)) }
        isWorking = true
        runTracked {
            defer { isWorking = false }
            switch await spaceStore.repairDegradedSpace(
                spaceID: spaceID,
                actingAccountID: actingAccountID,
                liveAccountIDs: liveAccountIDs
            ) {
            case .success(let count):
                notice = "\(store.t("space_repair_done")) \(count)"
                if let saveError = spaceStore.saveError {
                    notice = (notice ?? "") + "\n" + store.t(saveError)
                }
            case .failure(.cancelled):
                notice = store.t("space_operation_cancelled")
            case .failure(.notAllowed):
                notice = store.t("space_not_bound")
            case .failure(.notDegraded):
                notice = store.t("space_degraded_note")
            case .failure(.saveFailed):
                notice = store.t("save_failed")
            }
        }
    }

    private func exportSalvageZip() {
        guard !isLocked, !isWorking else { return }
        let actingAccountID = actingAccount?.id
        let liveAccountIDs: @MainActor () -> Set<UUID> = { Set(store.accounts.map(\.id)) }
        isWorking = true
        runTracked {
            defer { isWorking = false }
            switch await spaceStore.exportDegradedSalvageZipAsync(
                spaceID: spaceID,
                actingAccountID: actingAccountID,
                liveAccountIDs: liveAccountIDs
            ) {
            case .success(let url):
                shareBox = ShareBox(url: url)
            case .failure(.insufficientDisk):
                notice = store.t("space_insufficient_disk")
            case .failure(.tooLarge):
                notice = store.t("space_export_too_large")
            case .failure(.missingFile):
                notice = store.t("space_export_missing_file")
            case .failure(.degraded):
                notice = store.t("space_degraded_note")
            case .failure(.notAllowed):
                notice = store.t("space_not_bound")
            case .failure(.cancelled):
                notice = store.t("space_operation_cancelled")
            case .failure(.saveFailed):
                notice = store.t("save_failed")
            }
        }
    }

    private func handlePickedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                notice = store.t("space_import_failed")
            }
            return
        case .success(let urls):
            guard !urls.isEmpty else { return }
            handlePickedFiles(urls)
        }
    }

    private func handlePickedFiles(_ urls: [URL]) {
        guard !isWorking else {
            notice = store.t("working")
            return
        }
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        runTracked {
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
        guard !isWorking else {
            notice = store.t("working")
            return
        }
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        runTracked {
            defer { isWorking = false }
            var imported = 0
            var firstError: SharedSpaceStore.ImportError?
            var wasCancelled = false
            for (index, item) in items.enumerated() {
                // Batch cancellation stops the loop: previously
                // a cancelled batch kept loading and importing
                // every remaining photo.
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }
                // File-backed transferable, like video: bytes
                // stream file-to-file, and the transferable's
                // bounded copy refuses anything over the 256MB
                // import cap (or that cannot fit on disk)
                // before copying it whole into temp storage.
                let photo: PickedPhoto
                do {
                    guard let loaded = try await item.loadTransferable(
                        type: PickedPhoto.self
                    ) else {
                        if firstError == nil { firstError = .unreadable }
                        continue
                    }
                    photo = loaded
                } catch is CancellationError {
                    wasCancelled = true
                    break
                } catch let error as PickedMediaError {
                    if firstError == nil {
                        firstError = error.importError
                    }
                    continue
                } catch {
                    if Task.isCancelled {
                        wasCancelled = true
                        break
                    }
                    if firstError == nil { firstError = .unreadable }
                    continue
                }
                // Header sniff off the main actor.
                let photoURL = photo.url
                let ext = await Task.detached(priority: .userInitiated) {
                    Self.imageExtension(forFileAt: photoURL)
                }.value
                if Task.isCancelled {
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: photoURL)
                    }
                    wasCancelled = true
                    break
                }
                let name = "photo-\(Self.stamp())-\(index + 1).\(ext)"
                let result = await spaceStore.importOneFile(
                    spaceID: spaceID,
                    sourceURL: photo.url,
                    displayName: name,
                    sourceAccount: actingAccount
                )
                // Unlinking up to 256MB off the main actor.
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: photoURL)
                }
                switch result {
                case .success:
                    imported += 1
                case .failure(.cancelled):
                    wasCancelled = true
                case .failure(let error):
                    if firstError == nil { firstError = error }
                }
                if wasCancelled || Task.isCancelled {
                    wasCancelled = true
                    break
                }
            }
            if wasCancelled {
                notice = store.t("space_operation_cancelled")
            } else if imported > 0 {
                reportImport(.success(imported), requested: items.count)
            } else {
                notice = importErrorText(firstError ?? .unreadable)
            }
        }
    }

    private func importVideo(_ item: PhotosPickerItem) {
        guard !isWorking else {
            notice = store.t("working")
            return
        }
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        runTracked {
            defer { isWorking = false }
            let movie: PickedMovie
            do {
                guard let loaded = try await item.loadTransferable(
                    type: PickedMovie.self
                ) else {
                    notice = store.t("space_import_failed")
                    return
                }
                movie = loaded
            } catch is CancellationError {
                notice = store.t("space_operation_cancelled")
                return
            } catch let error as PickedMediaError {
                // Explicit cap/disk refusal from the bounded
                // copy, not a generic import failure.
                notice = importErrorText(error.importError)
                return
            } catch {
                notice = store.t("space_import_failed")
                return
            }
            let movieURL = movie.url
            defer {
                // Unlinking up to 256MB off the main actor.
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: movieURL)
                }
            }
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
        // Binding first: never read the pasteboard for an
        // account that cannot use this space anyway.
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        guard !isWorking else {
            notice = store.t("working")
            return
        }
        // Take the pasteboard's UTF-8 bytes directly: reading
        // `.string` and re-encoding it made two whole-paste copies
        // on the main actor before any size check. The store
        // size-checks the bytes first, then writes chunked off
        // the main actor.
        guard let data = UIPasteboard.general.data(
            forPasteboardType: UTType.utf8PlainText.identifier
        ), !data.isEmpty,
           // Bounded main-actor scan only: a huge whitespace
           // paste must not be scanned whole here; the store
           // re-checks the full bytes off the main actor.
           data.count > (1 << 20)
            || data.contains(where: { $0 > 0x20 }) else {
            notice = store.t("space_clipboard_empty")
            return
        }
        isWorking = true
        runTracked {
            defer { isWorking = false }
            let result = await spaceStore.importPastedData(
                spaceID: spaceID,
                data: data,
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

    private func importText(_ text: String) {
        guard !isWorking else {
            notice = store.t("working")
            return
        }
        guard let actingAccount, actingIsBound else {
            notice = store.t("space_not_bound")
            return
        }
        isWorking = true
        runTracked {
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
        case .cancelled: return store.t("space_operation_cancelled")
        case .notBound: return store.t("space_not_bound")
        case .tooLarge: return store.t("space_file_too_large")
        case .spaceFull: return store.t("space_full")
        case .unreadable: return store.t("space_import_failed")
        case .saveFailed: return store.t("save_failed")
        case .insufficientDisk: return store.t("space_insufficient_disk")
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

    /// Extension from the file's own name when it has a known
    /// image one, else sniffed from the first bytes (read, not
    /// the whole file).
    nonisolated private static func imageExtension(forFileAt url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif"].contains(ext) {
            return ext == "jpeg" ? "jpg" : ext
        }
        let handle = try? FileHandle(forReadingFrom: url)
        let headData = (try? handle?.read(upToCount: 12)) ?? nil
        try? handle?.close()
        let head = [UInt8](headData ?? Data())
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
           head[0] == 0x52, head[1] == 0x49, head[2] == 0x46,
           head[3] == 0x46, head[8] == 0x57, head[9] == 0x45,
           head[10] == 0x42, head[11] == 0x50 {
            return "webp"
        }
        if head.count >= 12,
           head[4] == 0x66, head[5] == 0x74, head[6] == 0x79,
           head[7] == 0x70 {
            // ftyp alone is any ISO-BMFF (mp4 included); only
            // HEIF brands are heic.
            let brand = String(
                bytes: head[8..<12], encoding: .ascii
            ) ?? ""
            if ["heic", "heix", "hevc", "mif1", "mif2", "heim",
                "heis", "hevm", "hevs"].contains(brand) {
                return "heic"
            }
        }
        return "jpg"
    }
}

/// Why a picked photo/video was refused before copying: the
/// transferable copy used to `copyItem` the whole asset into
/// temp storage with no size limit, so a multi-GB video filled
/// the disk (and took minutes) before the import's 256MB check
/// ever ran.
enum PickedMediaError: Error, Equatable {
    case tooLarge
    case insufficientDisk

    var importError: SharedSpaceStore.ImportError {
        switch self {
        case .tooLarge: return .tooLarge
        case .insufficientDisk: return .insufficientDisk
        }
    }
}

/// Bounded stream copy for picked media: size pre-check
/// against the import cap and available disk space before any
/// byte moves, then 1MB chunks with a running count (covers a
/// source whose size cannot be determined up front, or that
/// grows while copying). Partial copies are removed on any
/// failure; the refusal is explicit, never a truncated file
/// handed to the import.
enum PickedMediaCopy {
    static func copyBounded(
        from source: URL,
        fallbackName: String
    ) throws -> URL {
        let limit = SharedSpaceStore.maxFileSize
        let rawName = source.lastPathComponent.isEmpty
            ? fallbackName
            : source.lastPathComponent
        // Keep the temp name inside the 255-byte component
        // limit (UUID prefix included), preserving extension.
        let ext = (rawName as NSString).pathExtension
        let stem = (rawName as NSString).deletingPathExtension
        let name = String(stem.prefix(160))
            + (ext.isEmpty ? "" : "." + String(ext.prefix(16)))
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "picked-\(UUID().uuidString)-\(name)"
            )
        if let size = (try? source.resourceValues(
            forKeys: [.fileSizeKey]
        ))?.fileSize {
            guard Int64(size) <= limit else {
                throw PickedMediaError.tooLarge
            }
            guard SharedSpaceStore.hasAvailableSpace(
                forBytes: Int64(size),
                at: FileManager.default.temporaryDirectory
            ) else {
                throw PickedMediaError.insufficientDisk
            }
        }
        let fm = FileManager.default
        guard let reader = try? FileHandle(forReadingFrom: source) else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { try? reader.close() }
        guard fm.createFile(atPath: destination.path, contents: nil),
              let writer = try? FileHandle(
                  forWritingTo: destination
              ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var total: Int64 = 0
        do {
            while true {
                if Task.isCancelled {
                    throw CancellationError()
                }
                let chunk = try reader.read(
                    upToCount: 1 << 20
                ) ?? Data()
                if chunk.isEmpty { break }
                total += Int64(chunk.count)
                guard total <= limit else {
                    throw PickedMediaError.tooLarge
                }
                try writer.write(contentsOf: chunk)
            }
            try writer.close()
        } catch {
            try? writer.close()
            try? fm.removeItem(at: destination)
            throw error
        }
        return destination
    }
}

/// Photo picked from the photo library, copied to a temp file by
/// the transferable machinery so large images never load into
/// memory whole (the import then streams file-to-file).
struct PickedPhoto: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { photo in
            SentTransferredFile(photo.url)
        } importing: { received in
            PickedPhoto(url: try PickedMediaCopy.copyBounded(
                from: received.file,
                fallbackName: "photo-\(UUID().uuidString).jpg"
            ))
        }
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
            PickedMovie(url: try PickedMediaCopy.copyBounded(
                from: received.file,
                fallbackName: "video-\(UUID().uuidString).mov"
            ))
        }
    }
}
