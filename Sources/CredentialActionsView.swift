import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Shared inbox for `.musecred` files opened from the Files app
/// (or another app) via `onOpenURL`. The app entry point only
/// drops the URL here; ContentView presents the import sheet
/// when no other modal is up, and the external-import instance
/// of CredentialActionsView consumes it and runs the same
/// bounded-read + password-sheet flow as the file picker.
/// Only file URLs with the .musecred extension are accepted;
/// the size cap is enforced by the bounded read before the
/// password prompt, exactly like a picked file.
@MainActor
final class CredentialImportInbox: ObservableObject {
    static let shared = CredentialImportInbox()

    @Published private(set) var pendingURL: URL?

    private init() {}

    func receive(_ url: URL) {
        guard url.isFileURL,
              url.pathExtension.lowercased() == "musecred" else {
            return
        }
        // A directory named *.musecred is not an import file;
        // reject it here instead of failing later as a
        // misleading "too large" read error. Size itself is
        // enforced by the bounded read before the password
        // prompt.
        if let values = try? url.resourceValues(
            forKeys: [.isDirectoryKey]
        ), values.isDirectory == true {
            return
        }
        // Latest wins: opening a second file before importing
        // the first replaces it, matching picker behaviour.
        pendingURL = url.standardizedFileURL
    }

    /// Consumes the pending URL only if it is still the one the
    /// caller saw, so two presenters can never both import it.
    func consume(matching url: URL) -> Bool {
        guard pendingURL == url else { return false }
        pendingURL = nil
        return true
    }

}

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
struct CredentialActionsView: View {
    @ObservedObject var store: AccountStore
    var showExport: Bool = true
    /// True only for the root instance ContentView presents for
    /// an externally opened .musecred file: it consumes the
    /// shared inbox and starts the import flow on appear. The
    /// Settings / empty-screen instances leave this false so a
    /// pending external file is never imported twice or from
    /// behind another sheet.
    var externalImport: Bool = false
    var onImported: (([Account]) -> Void)?

    @ObservedObject private var importInbox = CredentialImportInbox.shared

    private enum ActiveSheet: Identifiable {
        case exportPassword
        case importPassword
        case exportResult

        var id: String {
            switch self {
            case .exportPassword: return "exportPassword"
            case .importPassword: return "importPassword"
            case .exportResult: return "exportResult"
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
    @State private var exportFileURL: URL?
    @State private var exportFileName = ""
    @State private var exportData: Data?
    @State private var exportMissingNames: [String] = []
    @State private var exportWarnings: [CredentialService.ExportWarning] = []
    @State private var showingFileExporter = false
    @State private var exportSaveMessage: String?
    @State private var resultTitle = ""
    @State private var resultMessage = ""
    @State private var showingResult = false
    /// Single-alert queue: results that arrive while a sheet or
    /// another result alert is up wait here instead of racing
    /// for presentation (which dropped one of them -- the
    /// import error or the invalid-proxy warning -- silently).
    @State private var queuedResults: [(title: String, message: String)] = []
    @State private var pendingPickerAction: (() -> Void)?
    /// Actions queued behind `pendingPickerAction` (a second
    /// external file / result arriving while one already
    /// waits): overwriting the single slot silently dropped
    /// the earlier action.
    @State private var queuedPickerActions: [() -> Void] = []

    private func queuePickerAction(_ action: @escaping () -> Void) {
        if pendingPickerAction == nil {
            pendingPickerAction = action
        } else if queuedPickerActions.count < 4 {
            queuedPickerActions.append(action)
        }
    }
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
            // The single presenter for every sheet/alert/picker in
            // this view; see the type comment.
            .sheet(item: $activeSheet, onDismiss: handleSheetDismissed) { sheet in
                sheetContent(sheet)
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: Self.importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handlePickedFile(result)
            }
            .alert(resultTitle, isPresented: $showingResult) {
                Button(store.t("ok"), role: .cancel) {
                    // Drain after this alert dismisses.
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3200_000_000)
                        presentNextQueuedResult()
                    }
                }
            } message: {
                Text(resultMessage)
            }
            .onAppear {
                // Cold launch via Files: the URL may already be
                // waiting in the inbox before this view exists.
                handlePendingExternalImport(importInbox.pendingURL)
            }
            .onChange(of: importInbox.pendingURL) { _, url in
                handlePendingExternalImport(url)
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
    private func sheetContent(_ sheet: ActiveSheet) -> some View {
        switch sheet {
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
            } else {
                // Cancelled: do not keep up to 64MB of ciphertext
                // resident until the next import.
                pendingImportData = nil
            }
        case .exportResult:
            // The staged export contains session cookies; do not
            // leave it sitting in the temporary directory after
            // the share/save sheet is done with it.
            if let exportFileURL {
                // Unlinking up to 64MB off the main actor.
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: exportFileURL)
                }
            }
            exportFileURL = nil
            exportFileName = ""
            exportData = nil
            exportMissingNames = []
            exportWarnings = []
            exportSaveMessage = nil
        case nil:
            break
        }
        if let pendingPickerAction, activeSheet == nil, !showingResult {
            self.pendingPickerAction = queuedPickerActions.isEmpty
                ? nil : queuedPickerActions.removeFirst()
            pendingPickerAction()
        } else {
            presentNextQueuedResult()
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
                    Text(store.t("export_missing_login") + String(
                        exportMissingNames.prefix(50)
                            .joined(separator: ", ").prefix(2_000)
                    ))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                ForEach(Array(exportWarnings.enumerated()), id: \.offset) { _, warning in
                    Text(exportWarningText(warning))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                if let exportFileURL, exportData != nil {
                    // Direct save is the primary path: ShareLink
                    // alone can offer no useful destination for a
                    // custom .musecred type on some devices.
                    Button {
                        showingFileExporter = true
                    } label: {
                        Label(store.t("export_save_to_files"), systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .glassProminentButton()
                    ShareLink(item: exportFileURL) {
                        Label(exportFileName, systemImage: "square.and.arrow.up")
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
                defaultFilename: exportFileName
            ) { result in
                switch result {
                case .success:
                    exportSaveMessage = store.t("export_saved")
                case .failure(let error):
                    if (error as NSError).code == NSUserCancelledError {
                        return
                    }
                    // No error detail echo: system errors can
                    // carry file names/paths (and, in credential
                    // flows, fragments of what the user typed).
                    exportSaveMessage = store.t("export_save_failed")
                }
            }
        }
        .presentationDetents([.medium])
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
        presentSheet(.exportPassword)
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
            loadImportFile(url)
        }
    }

    /// Externally opened .musecred (Files app): same bounded
    /// read and password sheet as a picked file. Only the
    /// designated external-import instance consumes the inbox.
    private func handlePendingExternalImport(_ url: URL?) {
        guard externalImport, let url else { return }
        // A second file opened while this instance is mid-flow
        // waits in the inbox (unconsumed) and retries after the
        // current sheet/result dismisses, instead of replacing
        // the data under the password sheet already up.
        guard !isWorking, activeSheet == nil, !showingResult,
              !showingFileImporter else {
            queuePickerAction { handlePendingExternalImport(url) }
            return
        }
        guard importInbox.consume(matching: url) else { return }
        loadImportFile(url)
    }

    /// Bounded read of an import file, then the password sheet.
    /// Shared by the file picker and external open so both get
    /// the identical size cap and presentation timing.
    private func loadImportFile(_ url: URL) {
        guard !isWorking else {
            showResult(
                title: store.t("import_credentials"),
                message: store.t("working")
            )
            return
        }
        // Reading up to 64MB must not block the main thread
        // (the picker completion runs on it, mid dismissal).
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
            // oversized (or size-unknown) file whole into
            // memory; the archive cap is enforced before the
            // password prompt.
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

    /// The fileImporter completion can fire while the picker is
    /// still dismissing; presenting a sheet/alert in that window
    /// is silently dropped. Wait out the dismissal first.
    private func presentAfterPickerDismissal(_ action: @escaping () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4200_000_000)
            // Never drop the action: if a sheet/result is up,
            // showResult queues behind it, and a queued sheet
            // presentation waits for the current one to dismiss.
            if activeSheet != nil || showingResult {
                queuePickerAction(action)
                return
            }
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
                // Unique staged name: two export flows (Settings
                // + external instance) must not overwrite or
                // delete each other's staged credential file.
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "musecred-export-\(UUID().uuidString).musecred"
                    )
                if let previous = exportFileURL, previous != url {
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: previous)
                    }
                }
                // Stage up to 64MB detached (write + fsync +
                // size proof): doing this on the main actor
                // froze the UI for the whole write. A share/save
                // sheet pointing at a missing or truncated file
                // fails silently, so the staged size must match
                // exactly before it is offered.
                let staged = await Task.detached(
                    priority: .userInitiated
                ) {
                    let fm = FileManager.default
                    do {
                        // Create owner-only from the first byte:
                        // the staged file holds session cookies,
                        // and write-then-chmod left a window at
                        // temp-default permissions. Completeness
                        // is proven by the exact size check
                        // below before the file is offered.
                        guard fm.createFile(
                            atPath: url.path, contents: nil,
                            attributes: [.posixPermissions: 0o600]
                        ) else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        let handle = try FileHandle(forWritingTo: url)
                        do {
                            try handle.write(contentsOf: result.data)
                            try handle.synchronize()
                        } catch {
                            try? handle.close()
                            throw error
                        }
                        try handle.close()
                    } catch {
                        try? fm.removeItem(at: url)
                        return false
                    }
                    let size = (try? fm.attributesOfItem(
                        atPath: url.path
                    )[.size] as? NSNumber)?.intValue
                    guard !result.data.isEmpty,
                          size == result.data.count else {
                        try? fm.removeItem(at: url)
                        return false
                    }
                    return true
                }.value
                guard staged else {
                    isWorking = false
                    showResult(
                        title: store.t("export_credentials"),
                        message: store.t("export_write_failed")
                    )
                    return
                }
                exportFileURL = url
                exportFileName = result.fileName
                exportData = result.data
                exportMissingNames = result.missingLoginNames
                exportWarnings = result.warnings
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
        pendingImportData = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let imported = try await CredentialService.parseImport(
                    data: data,
                    password: password
                )
                let result = await store.importAccounts(imported)
                // Failure is a failure: never report "import
                // complete: 0". The store returns the reason
                // instead of raising its own alert, so this
                // single result is the only popup.
                if let errorMessage = result.errorMessage {
                    isWorking = false
                    showResult(
                        title: store.t("import_credentials"),
                        message: errorMessage
                    )
                    return
                }
                let created = result.created
                guard created.count
                        + result.skippedDuplicateNames.count
                        == imported.count,
                      !created.isEmpty else {
                    isWorking = false
                    showResult(
                        title: store.t("import_credentials"),
                        message: store.t("import_failed")
                    )
                    return
                }
                var needRelogin: [String] = []
                let sourceItems = result.createdSourceIndices
                    .compactMap {
                        imported.indices.contains($0)
                            ? imported[$0] : nil
                    }
                for (account, item) in zip(created, sourceItems) {
                    // Deleted while importing: never inject
                    // cookies / pending copies for a gone account.
                    guard store.accounts.contains(
                        where: { $0.id == account.id }
                    ) else {
                        needRelogin.append(account.displayName)
                        continue
                    }
                    let restored: Bool
                    if item.archive.cookiesCaptured, !item.archive.cookies.isEmpty {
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
                store.refreshLoginStates()
                onImported?(created)
                var message = store.t("imported_count") + "\(created.count)"
                if !result.invalidProxyNames.isEmpty {
                    message += "\n\n" + store.t("proxy_invalid_imported")
                        + AccountStore.nameList(result.invalidProxyNames)
                }
                if !result.droppedAvatarNames.isEmpty {
                    message += "\n\n" + store.t("import_avatar_dropped")
                        + AccountStore.nameList(result.droppedAvatarNames)
                }
                if !result.skippedDuplicateNames.isEmpty {
                    let prefix = L10n.resolvedLanguage(
                        store.languageMode
                    ) == .zh
                        ? "以下账号在导入文件中完全重复，已跳过："
                        : "These accounts were exact duplicates in the import file and were skipped: "
                    message += "\n\n" + prefix
                        + AccountStore.nameList(
                            result.skippedDuplicateNames
                        )
                }
                if !needRelogin.isEmpty {
                    message += "\n\n" + store.t("import_need_relogin")
                        + AccountStore.nameList(needRelogin)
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
        if let exportError = error as? CredentialService.ExportError {
            switch exportError {
            case .proxyPasswordUnavailable:
                return store.t("proxy_password_unavailable")
            case .changedDuringExport:
                return store.t("export_failed")
            }
        }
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
        return base
    }

    /// Single presentation channel for every result: if a sheet
    /// or another result alert is currently up, queue behind
    /// it instead of racing (SwiftUI drops one of two competing
    /// presentations, which used to swallow import errors and
    /// the invalid-proxy warning).
    private func showResult(title: String, message: String) {
        // Bounded queue and bounded text: name lists in a
        // message must not grow an alert without limit.
        let bounded = (
            title: String(title.prefix(200)),
            message: String(message.prefix(4_000))
        )
        guard activeSheet == nil, !showingResult else {
            if queuedResults.count < 8 {
                queuedResults.append(bounded)
            }
            return
        }
        resultTitle = bounded.title
        resultMessage = bounded.message
        showingResult = true
    }

    private func presentNextQueuedResult() {
        guard activeSheet == nil, !showingResult else { return }
        if let pendingPickerAction {
            self.pendingPickerAction = queuedPickerActions.isEmpty
                ? nil : queuedPickerActions.removeFirst()
            pendingPickerAction()
            return
        }
        guard !queuedResults.isEmpty else { return }
        let next = queuedResults.removeFirst()
        resultTitle = next.title
        resultMessage = next.message
        showingResult = true
    }

    private func exportWarningText(
        _ warning: CredentialService.ExportWarning
    ) -> String {
        if warning.kind == .identityNotExported {
            let prefix = L10n.resolvedLanguage(store.languageMode) == .zh
                ? "以下账号检测到的邮箱/手机号不在导出文件格式内，导入后会重新检测："
                : "The detected email/phone for these accounts is not part of the export format and will be re-detected after import: "
            return prefix + AccountStore.nameList(warning.names)
        }
        if warning.kind == .tagsTrimmed {
            let prefix = L10n.resolvedLanguage(store.languageMode) == .zh
                ? "以下账号的标签超过数量/长度上限，导出时已截断："
                : "These account tags exceed count/length limits and were truncated in the export: "
            return prefix + AccountStore.nameList(warning.names)
        }
        let key: String
        switch warning.kind {
        case .avatarDropped: key = "export_avatar_dropped"
        case .cookiesTrimmed: key = "export_cookies_trimmed"
        case .proxyInvalid: key = "export_proxy_invalid"
        case .nameClipped: key = "export_name_clipped"
        case .tagsTrimmed: key = "export_name_clipped"
        case .identityNotExported: key = "export_name_clipped"
        }
        return store.t(key) + AccountStore.nameList(warning.names)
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
        // A read failure is an error, not an empty document:
        // substituting empty data would let a later write
        // silently replace the file with nothing.
        guard let contents = configuration.file.regularFileContents,
              contents.count <= CredentialArchive.maxFileLength else {
            throw CocoaError(.fileReadUnknown)
        }
        data = contents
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
            if password.count < 8 {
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
            return password.count >= 8 && password == passwordAgain
        }
        return !password.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(store.t("password"), text: $password)
                        .textContentType(.password)
                        .onChange(of: password) { _, newValue in
                            if newValue.count > 2048 {
                                password = String(newValue.prefix(2048))
                            }
                        }
                    if requireConfirmation {
                        SecureField(store.t("password_again"), text: $passwordAgain)
                            .textContentType(.password)
                            .onChange(of: passwordAgain) { _, newValue in
                                if newValue.count > 2048 {
                                    passwordAgain = String(
                                        newValue.prefix(2048)
                                    )
                                }
                            }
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
