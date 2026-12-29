import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Export/import buttons plus their password, file-picker and result flows.
/// Used from Settings and from the empty-account screen (import only).
///
/// Presentation rules (the old layout silently ate export results):
/// - Every presentation modifier hangs off ONE always-present row
///   (the import button). Modifiers on the `Group` are copied onto
///   each Form row, so several presenters raced for the same
///   `isPresented` binding and UIKit dropped the presentation.
/// - A single `sheet(item:)` enum replaces three `sheet(isPresented:)`
///   modifiers, and the export/import work starts from the password
///   sheet's `onDismiss`, never while it is still dismissing:
///   presenting the result sheet or an error alert during that
///   animation is dropped by SwiftUI while the binding stays true,
///   so every later attempt also appeared to do nothing.
/// Device-owner gate for credential export (56 audit
/// P1-3). Fail-closed: no passcode or
/// biometrics set up = no export.
enum DeviceOwnerAuth {
    /// Resume-once box: the evaluatePolicy reply arrives on
    /// an arbitrary queue and races the timeout below, so
    /// the lock (not actor isolation) guards `resumed`.
    private final class ResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let continuation: CheckedContinuation<Bool, Never>
        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }
        func resume(_ value: Bool) {
            lock.lock()
            let first = !resumed
            resumed = true
            lock.unlock()
            if first { continuation.resume(returning: value) }
        }
    }

    @MainActor
    static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &error
        ) else { return false }
        // Timeout + invalidate (69 fake-dead fix): a lost
        // evaluatePolicy reply used to park the export flow
        // (isWorking) forever. 60s leaves room for passcode
        // entry; on timeout the context is invalidated so
        // the system prompt is dismissed, not left orphaned
        // over a flow that already reported failure. The
        // context is single-use, so invalidate on the reply
        // path too.
        return await withCheckedContinuation { continuation in
            let box = ResumeBox(continuation)
            let timer = DispatchWorkItem {
                context.invalidate()
                box.resume(false)
            }
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 60, execute: timer
            )
            context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: reason
            ) { success, _ in
                timer.cancel()
                context.invalidate()
                box.resume(success)
            }
        }
    }
}

/// P2-8: .musecred opened from Files lands here; the
/// credential view consumes it once accounts are loaded.
@MainActor
enum ExternalCredentialInbox {
    static var pendingData: Data?
    static let arrived = Notification.Name(
        "ml.externalCredentialArrived")
}

struct CredentialActionsView: View {
    @ObservedObject var store: AccountStore
    var showExport: Bool = true
    /// Fired after a verified cookie import into the given
    /// account so the presenter can reload its live page.
    /// Declared before `onImported` so the empty-account
    /// screen's trailing closure keeps binding to
    /// `onImported` (the last parameter), not to this one.
    var onCookieImported: ((UUID) -> Void)?
    var onImported: (([Account]) -> Void)?

    private enum ActiveSheet: Identifiable {
        case exportPassword
        case importPassword
        case exportResult
        case importPreview
        case cookieImport

        var id: String {
            switch self {
            case .exportPassword: return "exportPassword"
            case .importPassword: return "importPassword"
            case .exportResult: return "exportResult"
            case .importPreview: return "importPreview"
            case .cookieImport: return "cookieImport"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    /// Which sheet was up when `onDismiss` fires (`activeSheet` is
    /// already nil by then).
    @State private var lastPresentedSheet: ActiveSheet?
    /// Password confirmed in a sheet, consumed by its `onDismiss`.
    @State private var pendingExportPassword: String?
    @State private var pendingImportPassword: String?
    @State private var showingFileImporter = false
    @State private var pendingImportData: Data?
    @State private var pendingImported: [CredentialService.ImportedAccount] = []
    @State private var confirmImport = false
    @State private var exportFileURL: URL?
    @State private var exportData: Data?
    @State private var exportMissingNames: [String] = []
    @State private var showingFileExporter = false
    @State private var exportSaveMessage: String?
    /// Cookie-import target captured at tap time: the sheet
    /// must keep writing to the account the user saw, even
    /// if selection changes underneath it.
    @State private var cookieImportAccountID: UUID?
    @State private var cookieImportAccountName = ""
    @State private var resultTitle = ""
    @State private var resultMessage = ""
    @State private var showingResult = false
    @State private var isWorking = false

    var body: some View {
        Group {
            if showExport {
                Button {
                    startExportFlow()
                } label: {
                    Label(store.t("export_credentials"), systemImage: "square.and.arrow.up")
                }
                .disabled(isWorking)
                if store.accounts.isEmpty {
                    Text(store.t("no_accounts_to_export"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Button {
                showingFileImporter = true
            } label: {
                Label(
                    showExport ? store.t("import_credentials") : store.t("import_from_file"),
                    systemImage: "square.and.arrow.down"
                )
            }
            .disabled(isWorking)
            // Single presenter hung off this always-present
            // import button (see type comment); never after a
            // conditional branch, where it binds to a possibly
            // absent view and fails to compile/present.
            .sheet(
                item: $activeSheet,
                onDismiss: { handleSheetDismissed() },
                content: { (presentedSheet: ActiveSheet) in
                    sheetContent(presentedSheet)
                        .opaqueSheetBackground()
                }
            )
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: Self.importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handlePickedFile(result)
            }
            .task {
                if let data = ExternalCredentialInbox.pendingData {
                    ExternalCredentialInbox.pendingData = nil
                    pendingImportData = data
                    presentSheet(.importPassword)
                }
            }
            .alert(resultTitle, isPresented: $showingResult) {
                if pendingImportData != nil {
                    Button(store.t("retry")) {
                        presentAfterPickerDismissal {
                            presentSheet(.importPassword)
                        }
                    }
                }
                Button(store.t("ok"), role: .cancel) {
                    pendingImportData = nil
                }
            } message: {
                Text(resultMessage)
            }
            // Merged in 1.5.7 (64): the former standalone
            // Cookie Tools section is gone; multi-format
            // cookie import (JSON array / Netscape
            // cookies.txt / raw Cookie header, auto-detected
            // by CookieImportParser) lives here, next to the
            // encrypted export/import it duplicates least.
            // Plain-JSON cookie export was dropped: the
            // encrypted .musecred export supersedes it, and
            // plain JSON still imports through this entry.
            // Only with export shown (Settings): the
            // empty-account screen has no target account.
            if showExport {
                if let account = store.selectedAccount {
                    Button {
                        cookieImportAccountID = account.id
                        cookieImportAccountName =
                            account.displayName
                        presentSheet(.cookieImport)
                    } label: {
                        Label(
                            store.t("fd_cookie_import_title"),
                            systemImage: "key.horizontal"
                        )
                    }
                    .disabled(isWorking)
                    Text(account.displayName)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Text(store.t("feature_no_account_selected"))
                        .foregroundColor(.secondary)
                }
            }
            if isWorking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(store.t("working"))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func sheetContent(_ presentedSheet: ActiveSheet) -> some View {
        switch presentedSheet {
        case .exportPassword:
            PasswordSheet(
                store: store,
                title: store.t("export_password_title"),
                confirmTitle: store.t("export"),
                requireConfirmation: true
            ) { password in
                // Do not export yet: handleSheetDismissed starts
                // the work once this sheet is fully gone, so the
                // result sheet / error alert can actually present.
                pendingExportPassword = password
            }
        case .importPassword:
            PasswordSheet(
                store: store,
                title: store.t("import_password_title"),
                confirmTitle: store.t("import"),
                requireConfirmation: false
            ) { password in
                pendingImportPassword = password
            }
        case .exportResult:
            exportResultSheet
        case .importPreview:
            importPreviewSheet
        case .cookieImport:
            if let accountID = cookieImportAccountID {
                CookieImportView(
                    accountID: accountID,
                    accountName: cookieImportAccountName,
                    language: store.languageMode,
                    onImported: {
                        store.refreshLoginState(id: accountID)
                        onCookieImported?(accountID)
                    },
                    accountExists: {
                        store.accounts.contains {
                            $0.id == accountID
                        }
                    }
                )
            }
        }
    }

    private func presentSheet(_ sheet: ActiveSheet) {
        lastPresentedSheet = sheet
        activeSheet = sheet
    }

    private func handleSheetDismissed() {
        let dismissed = lastPresentedSheet
        lastPresentedSheet = nil
        switch dismissed {
        case .exportPassword:
            if let password = pendingExportPassword {
                pendingExportPassword = nil
                runExport(password: password)
            }
        case .importPassword:
            if let password = pendingImportPassword {
                pendingImportPassword = nil
                runImport(password: password)
            }
        case .importPreview:
            if confirmImport {
                confirmImport = false
                let imported = pendingImported
                pendingImported = []
                doImport(imported)
            } else {
                pendingImported = []
            }
        case .cookieImport:
            cookieImportAccountID = nil
            cookieImportAccountName = ""
        case .exportResult:
            // The staged export contains session cookies; do not
            // leave it sitting in the temporary directory after
            // the share/save sheet is done with it.
            if let exportFileURL {
                try? FileManager.default.removeItem(at: exportFileURL)
            }
            exportFileURL = nil
            exportData = nil
            exportMissingNames = []
            exportSaveMessage = nil
        case nil:
            break
        }
    }

    private static var importContentTypes: [UTType] {
        var types: [UTType] = [.data]
        if let musecred = UTType(filenameExtension: "musecred") {
            types.insert(musecred, at: 0)
        }
        return types
    }

    private var exportResultSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(store.t("export_done"))
                    .font(.headline)
                if !exportMissingNames.isEmpty {
                    Text(store.t("export_missing_login") + exportMissingNames.joined(separator: ", "))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                if let exportFileURL {
                    // Direct save is the primary path: ShareLink
                    // alone can offer no useful destination for a
                    // custom .musecred type on some devices.
                    Button {
                        showingFileExporter = true
                    } label: {
                        Label(store.t("export_save_to_files"), systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .prominentButton()
                    ShareLink(item: exportFileURL) {
                        Label(exportFileURL.lastPathComponent, systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                }
                if let exportSaveMessage {
                    Text(exportSaveMessage)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding()
            .navigationTitle(store.t("export_credentials"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { activeSheet = nil }
                }
            }
            .fileExporter(
                isPresented: $showingFileExporter,
                document: MusecredDocument(data: exportData ?? Data()),
                contentType: MusecredDocument.musecredType,
                defaultFilename: exportFileURL?.lastPathComponent
            ) { result in
                switch result {
                case .success:
                    exportSaveMessage = store.t("export_saved")
                case .failure(let error):
                    if (error as NSError).code == NSUserCancelledError {
                        return
                    }
                    exportSaveMessage = store.t("export_save_failed")
                        + "\n" + error.localizedDescription
                }
            }
        }
        .presentationDetents([.medium])
    }

    /// Import preview (56 audit P2-14): names/count/login
    /// state shown before anything is written.
    private var importPreviewSheet: some View {
        NavigationStack {
            List {
                Section {
                    Text(store.t("imported_count") + "\(pendingImported.count)")
                }
                ForEach(Array(pendingImported.enumerated()), id: \.offset) { _, item in
                    HStack {
                        Text(item.archive.name)
                        Spacer()
                        Text(item.archive.cookiesCaptured && !item.archive.cookies.isEmpty
                            ? store.t("logged_in")
                            : store.t("logged_out"))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(store.t("import_credentials"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { activeSheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("import")) {
                        confirmImport = true
                        activeSheet = nil
                    }
                    .disabled(pendingImported.isEmpty)
                }
            }
        }
    }

    private func startExportFlow() {
        guard !isWorking else { return }
        guard !store.accounts.isEmpty else {
            showResult(
                title: store.t("export_credentials"),
                message: store.t("no_accounts_to_export")
            )
            return
        }
        isWorking = true
        Task { @MainActor in
            let ok = await DeviceOwnerAuth.authenticate(
                reason: store.t("device_auth_reason")
            )
            isWorking = false
            if ok {
                presentSheet(.exportPassword)
            } else {
                showResult(
                    title: store.t("export_credentials"),
                    message: store.t("device_auth_failed")
                )
            }
        }
    }

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if (error as NSError).code == NSUserCancelledError {
                return
            }
            presentAfterPickerDismissal {
                showResult(
                    title: store.t("import_credentials"),
                    message: store.t("credential_error")
                        + "\n" + error.localizedDescription
                )
            }
        case .success(let urls):
            guard let url = urls.first else {
                presentAfterPickerDismissal {
                    showResult(
                        title: store.t("import_credentials"),
                        message: store.t("credential_error")
                    )
                }
                return
            }
            // Reading up to 64MB must not block the main thread
            // (this completion runs on it, mid picker dismissal).
            // The bounded read runs detached; only the result
            // handling below is back on the main actor, and the
            // sheet/alert still goes through
            // presentAfterPickerDismissal exactly as before, so
            // the single-sheet presentation timing is unchanged.
            isWorking = true
            Task { @MainActor in
                // Runs when this task ends, i.e. right after the
                // presentation is scheduled below and well before
                // it fires: the presenter row (import button) is
                // re-enabled by then, and the security scope --
                // held for the whole detached read because this
                // task only resumes after it -- is released once
                // the bytes are in memory.
                defer { isWorking = false }
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                }
                // Size precheck + bounded read: never load an
                // oversized (or size-unknown) picked file whole
                // into memory; the archive cap is enforced before
                // the password prompt.
                let data = await Task.detached(priority: .userInitiated) {
                    ZipArchive.readBounded(
                        url: url, limit: CredentialArchive.maxFileLength
                    )
                }.value
                guard let data, !data.isEmpty else {
                    presentAfterPickerDismissal {
                        showResult(
                            title: store.t("import_credentials"),
                            message: store.t("credential_too_large")
                        )
                    }
                    return
                }
                pendingImportData = data
                presentAfterPickerDismissal {
                    presentSheet(.importPassword)
                }
            }
        }
    }

    /// The fileImporter completion can fire while the picker is
    /// still dismissing; presenting a sheet/alert in that window
    /// is silently dropped. Wait out the dismissal first.
    private func presentAfterPickerDismissal(_ action: @escaping () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled,
                  activeSheet == nil, !showingResult else { return }
            action()
        }
    }

    private func runExport(password: String) {
        guard !isWorking else { return }
        guard !store.accounts.isEmpty else {
            showResult(
                title: store.t("export_credentials"),
                message: store.t("no_accounts_to_export")
            )
            return
        }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let result = try await CredentialService.export(
                    accounts: store.accounts,
                    store: store,
                    password: password
                )
                let directory = FileManager.default
                    .temporaryDirectory
                    .appendingPathComponent(
                        "cred-export-\(UUID().uuidString)",
                        isDirectory: true
                    )
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [
                        .protectionKey:
                            FileProtectionType.complete
                    ]
                )
                let url = directory
                    .appendingPathComponent(result.fileName)
                if let previous = exportFileURL, previous != url {
                    try? FileManager.default.removeItem(
                        at: previous.deletingLastPathComponent()
                    )
                }
                // Staging write + size proof off the main actor:
                // the archive can be tens of MB and this task
                // inherits the view's main-actor isolation.
                let archiveData = result.data
                let staged = await Task.detached(
                    priority: .userInitiated
                ) { () -> Result<Int, Error> in
                    do {
                        try archiveData.write(
                            to: url,
                            options: [
                                .atomic, .completeFileProtection
                            ]
                        )
                    } catch {
                        return .failure(error)
                    }
                    // Prove the staged file is really there and
                    // whole before offering it: a share/save
                    // sheet pointing at a missing or truncated
                    // file fails silently.
                    let size = (try? FileManager.default
                        .attributesOfItem(atPath: url.path)[.size]
                        as? NSNumber)?.intValue
                    return .success(size ?? -1)
                }.value
                let stagedSize: Int
                switch staged {
                case .success(let size):
                    stagedSize = size
                case .failure(let error):
                    isWorking = false
                    showResult(
                        title: store.t("export_credentials"),
                        message: store.t("export_write_failed")
                            + "\n" + error.localizedDescription
                    )
                    return
                }
                guard !result.data.isEmpty, stagedSize == result.data.count else {
                    try? FileManager.default.removeItem(at: url)
                    isWorking = false
                    showResult(
                        title: store.t("export_credentials"),
                        message: store.t("export_write_failed")
                    )
                    return
                }
                exportFileURL = url
                exportData = result.data
                exportMissingNames = result.missingLoginNames
                exportSaveMessage = nil
                // Re-enable the presenter row before presenting:
                // the sheet hangs off the import button, which is
                // disabled while working.
                isWorking = false
                presentSheet(.exportResult)
            } catch {
                isWorking = false
                showResult(
                    title: store.t("export_credentials"),
                    message: errorMessage(for: error, isExport: true)
                )
            }
        }
    }

    private func runImport(password: String) {
        guard let data = pendingImportData else {
            showResult(
                title: store.t("import_credentials"),
                message: store.t("credential_error")
            )
            return
        }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let imported = try await CredentialService.parseImport(
                    data: data,
                    password: password
                )
                guard !imported.isEmpty else {
                    isWorking = false
                    showResult(
                        title: store.t("import_credentials"),
                        message: store.t("credential_error")
                    )
                    return
                }
                pendingImportData = nil
                pendingImported = imported
                isWorking = false
                presentSheet(.importPreview)
            } catch {
                // Keep pendingImportData so a mistyped password
                // can be retried without re-picking the file.
                isWorking = false
                showResult(
                    title: store.t("import_credentials"),
                    message: errorMessage(for: error, isExport: false)
                )
            }
        }
    }

    private func doImport(
        _ imported: [CredentialService.ImportedAccount]
    ) {
        guard !isWorking, !imported.isEmpty else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let created = await store.importAccounts(imported)
                guard !created.isEmpty else {
                    isWorking = false
                    showResult(
                        title: store.t("import_credentials"),
                        message: store.t("credential_error")
                    )
                    return
                }
                var needRelogin: [String] = []
                // Overall import deadline (69 fake-dead fix):
                // each restore is bounded on its own, but a
                // wedged store still cost one timeout per
                // account across a large import. Past the
                // deadline the remaining accounts are created
                // but reported as needing re-login, exactly
                // like a failed restore.
                let importDeadline = Date().addingTimeInterval(90)
                for (account, item) in zip(created, imported) {
                    let restored: Bool
                    if Date() >= importDeadline {
                        restored = false
                    } else if item.archive.cookiesCaptured, !item.archive.cookies.isEmpty {
                        restored = await CredentialService.restoreCookies(
                            item.archive.cookies,
                            for: account.id
                        )
                    } else {
                        restored = false
                    }
                    if !restored {
                        needRelogin.append(account.displayName)
                    }
                }
                store.refreshLoginStates(force: true)
                onImported?(created)
                var message = store.t("imported_count") + "\(created.count)"
                if !needRelogin.isEmpty {
                    message += "\n\n" + store.t("import_need_relogin")
                        + needRelogin.joined(separator: ", ")
                }
                isWorking = false
                showResult(title: store.t("import_done"), message: message)
            } catch {
                isWorking = false
                showResult(
                    title: store.t("import_credentials"),
                    message: errorMessage(for: error, isExport: false)
                )
            }
        }
    }

    private func errorMessage(for error: Error, isExport: Bool) -> String {
        if let archiveError = error as? CredentialArchive.ArchiveError {
            switch archiveError {
            case .unsupportedVersion:
                return store.t("credential_version_error")
            case .tooLarge:
                return store.t("credential_too_large")
            case .authenticationFailed:
                // On export this is not a wrong password (nothing
                // was decrypted): the password was unusable or
                // encryption failed. Say so instead of blaming a
                // corrupt file that was never written.
                return isExport
                    ? store.t("export_failed")
                    : store.t("credential_error")
            }
        }
        let base = isExport
            ? store.t("export_failed")
            : store.t("credential_error")
        return base + "\n" + error.localizedDescription
    }

    private func showResult(title: String, message: String) {
        resultTitle = title
        resultMessage = message
        showingResult = true
    }
}

/// `.musecred` document for the direct "save to Files" export path.
private struct MusecredDocument: FileDocument {
    static var musecredType: UTType {
        UTType(filenameExtension: "musecred") ?? .data
    }

    static var readableContentTypes: [UTType] { [musecredType, .data] }
    static var writableContentTypes: [UTType] { [musecredType] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct PasswordSheet: View {
    /// Plain reference (localized strings only): observing the
    /// store re-rendered this sheet on every unrelated publish
    /// while typing a password.
    var store: AccountStore
    let title: String
    let confirmTitle: String
    let requireConfirmation: Bool
    var onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var passwordAgain = ""

    private var validationMessage: String? {
        // CredentialArchive refuses passwords over 1024 chars;
        // catch it here instead of failing the export afterwards.
        if password.count > 1024 {
            return store.t("password_too_long")
        }
        if requireConfirmation {
            if password.count < 12 {
                return store.t("password_min_length")
            }
            if !passwordAgain.isEmpty, password != passwordAgain {
                return store.t("password_mismatch")
            }
        }
        return nil
    }

    private var isValid: Bool {
        guard password.count <= 1024 else { return false }
        if requireConfirmation {
            return password.count >= 12 && password == passwordAgain
        }
        return !password.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(store.t("password"), text: $password)
                        .textContentType(.password)
                    if requireConfirmation {
                        SecureField(store.t("password_again"), text: $passwordAgain)
                            .textContentType(.password)
                    }
                    if let validationMessage {
                        Text(validationMessage)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle) {
                        // Record first, then dismiss: the parent
                        // starts the work from the sheet's
                        // onDismiss and must see the password.
                        onConfirm(password)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
