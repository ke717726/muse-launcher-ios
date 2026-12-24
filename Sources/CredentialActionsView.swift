import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Export/import buttons plus their password, file-picker and result flows.
/// Used from Settings and from the empty-account screen (import only).
struct CredentialActionsView: View {
    @ObservedObject var store: AccountStore
    var showExport: Bool = true
    var onImported: (([Account]) -> Void)?

    @State private var showingExportPassword = false
    @State private var showingImportPassword = false
    @State private var showingFileImporter = false
    @State private var pendingImportData: Data?
    @State private var exportFileURL: URL?
    @State private var exportMissingNames: [String] = []
    @State private var showingExportResult = false
    @State private var resultTitle = ""
    @State private var resultMessage = ""
    @State private var showingResult = false
    @State private var isWorking = false

    var body: some View {
        Group {
            if showExport {
                Button {
                    showingExportPassword = true
                } label: {
                    Label(store.t("export_credentials"), systemImage: "square.and.arrow.up")
                }
                .disabled(store.accounts.isEmpty || isWorking)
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
            if isWorking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(store.t("working"))
                        .foregroundColor(.secondary)
                }
            }
        }
        .sheet(isPresented: $showingExportPassword) {
            PasswordSheet(
                store: store,
                title: store.t("export_password_title"),
                confirmTitle: store.t("export"),
                requireConfirmation: true
            ) { password in
                runExport(password: password)
            }
        }
        .sheet(isPresented: $showingImportPassword) {
            PasswordSheet(
                store: store,
                title: store.t("import_password_title"),
                confirmTitle: store.t("import"),
                requireConfirmation: false
            ) { password in
                runImport(password: password)
            }
        }
        .sheet(isPresented: $showingExportResult, onDismiss: {
            // The staged export contains session cookies; do not
            // leave it sitting in the temporary directory after
            // the share sheet is done with it.
            if let exportFileURL {
                try? FileManager.default.removeItem(at: exportFileURL)
            }
            exportFileURL = nil
        }) {
            exportResultSheet
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: Self.importContentTypes,
            allowsMultipleSelection: false
        ) { result in
            handlePickedFile(result)
        }
        .alert(resultTitle, isPresented: $showingResult) {
            Button(store.t("ok"), role: .cancel) {}
        } message: {
            Text(resultMessage)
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
                    ShareLink(item: exportFileURL) {
                        Label(exportFileURL.lastPathComponent, systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .glassProminentButton()
                }
                Spacer()
            }
            .padding()
            .navigationTitle(store.t("export_credentials"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { showingExportResult = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        // Size precheck + bounded read: never load an oversized
        // (or size-unknown) picked file whole into memory; the
        // archive cap is enforced before the password prompt.
        guard let data = ZipArchive.readBounded(
            url: url, limit: CredentialArchive.maxFileLength
        ), !data.isEmpty else {
            showResult(
                title: store.t("import_credentials"),
                message: store.t("credential_too_large")
            )
            return
        }
        pendingImportData = data
        showingImportPassword = true
    }

    private func runExport(password: String) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let result = try await CredentialService.export(
                    accounts: store.accounts,
                    store: store,
                    password: password
                )
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(result.fileName)
                if let previous = exportFileURL, previous != url {
                    try? FileManager.default.removeItem(at: previous)
                }
                try result.data.write(to: url, options: [.atomic])
                exportFileURL = url
                exportMissingNames = result.missingLoginNames
                showingExportResult = true
            } catch {
                showResult(
                    title: store.t("export_credentials"),
                    message: errorMessage(for: error)
                )
            }
        }
    }

    private func runImport(password: String) {
        guard let data = pendingImportData else { return }
        pendingImportData = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let imported = try await CredentialService.parseImport(
                    data: data,
                    password: password
                )
                let created = store.importAccounts(imported)
                var needRelogin: [String] = []
                for (account, item) in zip(created, imported) {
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
                if !needRelogin.isEmpty {
                    message += "\n\n" + store.t("import_need_relogin")
                        + needRelogin.joined(separator: ", ")
                }
                showResult(title: store.t("import_done"), message: message)
            } catch {
                showResult(
                    title: store.t("import_credentials"),
                    message: errorMessage(for: error)
                )
            }
        }
    }

    private func errorMessage(for error: Error) -> String {
        if let archiveError = error as? CredentialArchive.ArchiveError {
            switch archiveError {
            case .unsupportedVersion:
                return store.t("credential_version_error")
            case .tooLarge:
                return store.t("credential_too_large")
            case .authenticationFailed:
                break
            }
        }
        return store.t("credential_error")
    }

    private func showResult(title: String, message: String) {
        resultTitle = title
        resultMessage = message
        showingResult = true
    }
}

private struct PasswordSheet: View {
    @ObservedObject var store: AccountStore
    let title: String
    let confirmTitle: String
    let requireConfirmation: Bool
    var onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var passwordAgain = ""

    private var validationMessage: String? {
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
                        let value = password
                        dismiss()
                        onConfirm(value)
                    }
                    .disabled(!isValid)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
