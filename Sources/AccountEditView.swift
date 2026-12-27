import PhotosUI
import SwiftUI
import UIKit

/// Add/edit account form. Edits happen on a draft; the store only
/// publishes them after the candidate state has been persisted.
struct AccountEditView: View {
    @ObservedObject var store: AccountStore
    var webViewStore: WebViewStore?
    @Environment(\.dismiss) private var dismiss

    @State private var draft: AccountDraft
    @State private var photoItem: PhotosPickerItem?
    @State private var pickedImage: UIImage?
    @State private var proxyTestMessage: String?
    @State private var proxyLinkText: String = ""
    @State private var proxyImportMessage: String?
    @State private var isTestingProxy = false
    @State private var proxyTestTask: Task<Void, Never>?
    @State private var isRedetectingIdentity = false
    @State private var identityProbeMessage: String?
    @State private var isRunningDiagnostic = false
    @State private var diagnosticReport: String?
    @State private var showingDiagnostic = false
    @State private var diagnosticCopied = false
    /// Existing-account proxy password loads off the main thread
    /// (Keychain reads can stall sheet presentation). Save and
    /// proxy test stay disabled until it lands, so an untouched
    /// form can never persist an empty password over the stored
    /// one; a password the user types/imports first is never
    /// overwritten by the late load.
    @State private var proxyPasswordLoaded: Bool
    @State private var proxyHealthText: String?
    @State private var proxyPasswordEdited = false
    @State private var applyingLoadedProxyPassword = false

    private let isNew: Bool
    private let accountID: UUID?

    /// Live record so a freshly detected identity shows up even while
    /// the sheet is open.
    private var existingAccount: Account? {
        guard let accountID else { return nil }
        return store.accounts.first { $0.id == accountID }
    }

    /// Restore-auto is offered when the avatar is (or is about to
    /// become) custom: a picked photo, a stored custom image, or
    /// an explicit removal. Automatic accounts need no entry.
    private var canRestoreAutoAvatar: Bool {
        guard !isNew, !draft.restoreAutoAvatar else { return false }
        if pickedImage != nil || draft.newAvatarImageData != nil {
            return true
        }
        if draft.existingAvatarImageSource == .custom {
            return true
        }
        return draft.removeAvatarImage
            && draft.existingAvatarImageFileName != nil
    }

    init(store: AccountStore, webViewStore: WebViewStore? = nil, account: Account?) {
        _store = ObservedObject(wrappedValue: store)
        self.webViewStore = webViewStore
        accountID = account?.id
        if let account {
            // No synchronous Keychain read here: init runs on the
            // presenting tap, and a slow Keychain froze the sheet
            // before it appeared. The password is loaded in .task
            // below; proxyPasswordLoaded gates save/test meanwhile.
            _draft = State(initialValue: AccountDraft(account: account))
            _proxyPasswordLoaded = State(initialValue: false)
            isNew = false
        } else {
            _proxyPasswordLoaded = State(initialValue: true)
            var fresh = AccountDraft()
            fresh.colorHex = AccountPalette.colors[
                store.accounts.count % AccountPalette.colors.count
            ]
            _draft = State(initialValue: fresh)
            isNew = true
        }
    }

    var body: some View {
        // Resolved once per body pass (linear scan); the sections
        // below used to each re-scan store.accounts.
        let existing = existingAccount
        return NavigationStack {
            Form {
                Section {
                    HStack(spacing: 16) {
                        avatarPreview(existing: existing)
                        VStack(alignment: .leading, spacing: 8) {
                            PhotosPicker(selection: $photoItem, matching: .images) {
                                Label(store.t("pick_image"), systemImage: "photo")
                            }
                            if pickedImage != nil || (draft.existingAvatarImageFileName != nil && !draft.removeAvatarImage && !draft.restoreAutoAvatar) {
                                Button(role: .destructive) {
                                    pickedImage = nil
                                    draft.newAvatarImageData = nil
                                    draft.removeAvatarImage = true
                                    draft.restoreAutoAvatar = false
                                    photoItem = nil
                                } label: {
                                    Label(store.t("remove_image"), systemImage: "trash")
                                }
                            }
                            if canRestoreAutoAvatar {
                                Button {
                                    pickedImage = nil
                                    draft.newAvatarImageData = nil
                                    draft.removeAvatarImage = false
                                    draft.restoreAutoAvatar = true
                                    photoItem = nil
                                } label: {
                                    Label(
                                        store.t("restore_auto_avatar"),
                                        systemImage: "arrow.triangle.2.circlepath"
                                    )
                                }
                            }
                            Text(store.t("auto_avatar_hint"))
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    TextField(namePlaceholder(existing: existing), text: $draft.name)
                    if draft.trimmedName.count > 16 {
                        Text(store.t("name_too_long"))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    Text(store.t("name_auto_hint"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if !draft.trimmedName.isEmpty, existing?.identity != nil {
                        Button(store.t("restore_auto_name")) {
                            draft.name = ""
                        }
                    }
                    TextField(store.t("avatar_text_placeholder"), text: $draft.avatarText)
                    TextField(store.t("tags_placeholder"), text: $draft.tagsText)
                        .autocorrectionDisabled()
                } header: {
                    Text(store.t("name"))
                }

                if !isNew {
                    Section(store.t("identity_label")) {
                        HStack {
                            Image(systemName: "person.text.rectangle")
                                .foregroundColor(.secondary)
                            Text(identityDisplayText(existing: existing))
                                .foregroundColor(
                                    existing?.identity == nil ? .secondary : .primary
                                )
                                .textSelection(.enabled)
                        }
                        Button {
                            redetectIdentity()
                        } label: {
                            HStack {
                                Label(
                                    store.t("identity_redetect"),
                                    systemImage: "arrow.clockwise"
                                )
                                if isRedetectingIdentity {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isRedetectingIdentity || webViewStore == nil)
                        Button {
                            runDiagnostic()
                        } label: {
                            HStack {
                                Label(
                                    store.t("identity_diagnostic"),
                                    systemImage: "stethoscope"
                                )
                                if isRunningDiagnostic {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isRunningDiagnostic || webViewStore == nil)
                        if let identityProbeMessage {
                            Text(identityProbeMessage)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Text(store.t("identity_hint"))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Text(store.t("identity_diagnostic_hint"))
                            .font(.footnote)
                            .foregroundColor(.secondary)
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
                    Toggle(store.t("proxy_enabled"), isOn: $draft.proxyEnabled)
                    if draft.proxyEnabled {
                        TextField(store.t("proxy_link_placeholder"), text: $proxyLinkText)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button(store.t("proxy_import_link")) { importProxyLink() }
                            .disabled(proxyLinkText.trimmingCharacters(in: .whitespaces).isEmpty)
                        if let proxyImportMessage {
                            Text(proxyImportMessage).font(.footnote).foregroundColor(.secondary)
                        }
                        Picker(store.t("proxy_scheme"), selection: $draft.proxyScheme) {
                            Text("HTTP").tag(ProxySettings.Scheme.http)
                            Text("HTTPS").tag(ProxySettings.Scheme.https)
                            Text("SOCKS5").tag(ProxySettings.Scheme.socks5)
                        }
                        TextField(store.t("proxy_host"), text: $draft.proxyHost)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                        TextField(
                            "\(store.t("proxy_port")) (\(draft.proxyScheme.defaultPort))",
                            text: $draft.proxyPortText
                        )
                        .keyboardType(.numberPad)
                        TextField(store.t("proxy_username"), text: $draft.proxyUsername)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField(store.t("proxy_password"), text: $draft.proxyPassword)
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !draft.proxyPassword.isEmpty {
                            // SecureField bullets do not always render
                            // for a programmatically loaded password;
                            // show the filled length so "is it saved?"
                            // is answerable at a glance.
                            Text(String(
                                format: store.t("proxy_password_filled"),
                                "\(draft.proxyPassword.count)"
                            ))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        }
                        if let issue = draft.socksCredentialIssue {
                            Text(store.t(issue.localizationKey))
                                .font(.footnote)
                                .foregroundColor(.red)
                        } else if !draft.proxyIsValid {
                            Text(store.t("proxy_invalid"))
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                        if let proxyHealthText {
                            Text(proxyHealthText)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Button {
                            testProxy()
                        } label: {
                            HStack {
                                Text(store.t("proxy_test"))
                                Spacer()
                                if isTestingProxy {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isTestingProxy || !draft.proxyIsValid || !proxyPasswordLoaded)
                        if let proxyTestMessage {
                            Text(proxyTestMessage)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    Toggle(store.t("force_proxy"), isOn: $draft.forceProxy)
                    Text(store.t("proxy_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(store.t("proxy"))
                }
            }
            .navigationTitle(isNew ? store.t("add_account") : store.t("edit_account"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) { save() }
                        .disabled(!draft.isValid || !proxyPasswordLoaded)
                }
            }
            .onChange(of: photoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    // Decode + downscale + JPEG-encode off the main
                    // actor: a full-resolution photo here froze the
                    // sheet (and keyboard) for the whole encode.
                    guard let data = try? await newItem.loadTransferable(type: Data.self)
                    else { return }
                    let encoded = await Task.detached(priority: .userInitiated) {
                        guard let image = UIImage(data: data) else {
                            return Data?.none
                        }
                        return Self.encodeAvatar(image)
                    }.value
                    if let encoded {
                        pickedImage = UIImage(data: encoded)
                        draft.newAvatarImageData = encoded
                        draft.newAvatarImageExtension = "jpg"
                        draft.removeAvatarImage = false
                        draft.restoreAutoAvatar = false
                    }
                }
            }
            .sheet(isPresented: $showingDiagnostic) {
                diagnosticSheet
            }
            .onDisappear {
                proxyTestTask?.cancel()
                proxyTestTask = nil
            }
            .task {
                refreshProxyHealthText()
                guard let accountID, !proxyPasswordLoaded else { return }
                let password = await Task.detached(priority: .userInitiated) {
                    ProxyCredentialStore.password(for: accountID)
                }.value
                if !proxyPasswordEdited {
                    applyingLoadedProxyPassword = true
                    draft.proxyPassword = password
                    applyingLoadedProxyPassword = false
                }
                proxyPasswordLoaded = true
            }
            .onChange(of: draft.proxyPassword) { _, _ in
                if !applyingLoadedProxyPassword {
                    proxyPasswordEdited = true
                }
            }
        }
    }

    /// Plain-text structural report the user can copy/share back
    /// for calibration when detection still fails.
    private var diagnosticSheet: some View {
        NavigationStack {
            ScrollView {
                Text(diagnosticReport ?? "")
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(store.t("identity_diagnostic"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { showingDiagnostic = false }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        if let diagnosticReport {
                            LocalPasteboard.setString(diagnosticReport, sensitive: true)
                            diagnosticCopied = true
                        }
                    } label: {
                        Label(
                            store.t(diagnosticCopied
                                ? "identity_diagnostic_copied"
                                : "identity_diagnostic_copy"),
                            systemImage: "doc.on.doc"
                        )
                    }
                    if let diagnosticReport {
                        ShareLink(item: diagnosticReport) {
                            Label(
                                store.t("identity_diagnostic_share"),
                                systemImage: "square.and.arrow.up"
                            )
                        }
                    }
                }
            }
        }
    }

    private func avatarPreview(existing: Account?) -> some View {
        ZStack {
            if let pickedImage {
                Image(uiImage: pickedImage)
                    .resizable()
                    .scaledToFill()
            } else if !draft.removeAvatarImage,
                      !(draft.restoreAutoAvatar
                          && draft.existingAvatarImageSource == .custom),
                      let fileName = draft.existingAvatarImageFileName,
                      // Cached downsampled tile. This used to read
                      // the file and full-decode it on EVERY body
                      // pass -- i.e. every keystroke in any field.
                      let image = store.avatarImage(fileName: fileName) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(hex: draft.colorHex)
                Text(previewText(existing: existing))
                    .font(.title2.weight(.semibold))
                    .foregroundColor(.white)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(Circle())
    }

    /// Empty field = automatic display, so the placeholder shows what
    /// will be displayed: detected identity, else the default name.
    private func namePlaceholder(existing: Account?) -> String {
        if let identity = existing?.identity {
            return identity
        }
        if let existing {
            return existing.displayName
        }
        return store.t("name_placeholder")
    }

    private func previewText(existing: Account?) -> String {
        let custom = draft.avatarText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return String(custom.prefix(2))
        }
        let name = draft.trimmedName
        if let first = name.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        if let identity = existing?.identity,
           let first = identity.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        return "m"
    }

    /// Distinguishes "not signed in" from "signed in but the probe
    /// has not found the email/phone yet".
    private func identityDisplayText(existing: Account?) -> String {
        if let identity = existing?.identity {
            return identity
        }
        guard let accountID else {
            return store.t("identity_not_detected")
        }
        switch store.loginStates[accountID] {
        case .loggedOut:
            return store.t("identity_not_logged_in")
        case .loggedIn:
            return store.t("identity_not_detected_logged_in")
        case .unknown, nil:
            return store.t("identity_not_detected")
        }
    }

    /// Manual re-detect: bypasses rate limits, runs every source
    /// (cookies, session endpoints, page) and reports the outcome.
    private func redetectIdentity() {
        guard let accountID, let webViewStore, !isRedetectingIdentity else {
            return
        }
        isRedetectingIdentity = true
        identityProbeMessage = nil
        let alreadyKnown = existingAccount?.identity != nil
        Task { @MainActor in
            store.refreshLoginState(id: accountID)
            // Manual re-detect also refreshes the automatic Muse
            // avatar (custom avatars are skipped inside).
            Task { @MainActor in
                await Self.refetchAutoAvatar(
                    accountID: accountID, store: store,
                    webViewStore: webViewStore
                )
            }
            let outcome = await webViewStore.probeIdentity(
                accountID: accountID, alreadyKnown: alreadyKnown, force: true
            )
            isRedetectingIdentity = false
            switch outcome {
            case .detected(let identity):
                store.applyDetectedIdentity(id: accountID, identity: identity)
                identityProbeMessage = store.t("identity_detected_now")
            case .notDetected:
                identityProbeMessage = store.t("identity_still_not_detected")
            case .notLoggedIn:
                identityProbeMessage = store.t("identity_not_logged_in")
            case .pageNotReady:
                identityProbeMessage = store.t("identity_page_not_ready")
            case .busy, .rateLimited:
                identityProbeMessage = store.t("identity_probe_busy")
            }
        }
    }

    /// Manual diagnostics: structural report only (no cookie
    /// values, tokens or conversation text) for copy/share back.
    private func runDiagnostic() {
        guard let accountID, let webViewStore, !isRunningDiagnostic else {
            return
        }
        isRunningDiagnostic = true
        diagnosticCopied = false
        Task { @MainActor in
            let report = await webViewStore.identityDiagnosticReport(
                accountID: accountID
            )
            isRunningDiagnostic = false
            if let report {
                diagnosticReport = report
                showingDiagnostic = true
            } else {
                identityProbeMessage = store.t("identity_probe_busy")
            }
        }
    }

    private func testProxy() {
        isTestingProxy = true
        proxyTestMessage = nil
        let settings = draft.draftProxySettings
        let password = draft.proxyPassword
        let language = store.languageMode
        let testedAccountID = accountID
        proxyTestTask?.cancel()
        proxyTestTask = Task {
            // Fully async: every stage awaits network/WebView
            // work off the UI path; the sheet stays scrollable
            // and save stays enabled while it runs.
            let (message, outcome) = await ProxyTester
                .testStagesDetailed(
                    settings: settings, password: password,
                    language: language
                )
            if !Task.isCancelled {
                // Record health against the tested endpoint
                // (existing accounts only; a cancelled test
                // records nothing). The overlay suggestion and
                // prewarm ranking read this record.
                if let testedAccountID, let settings {
                    ProxyHealthStore.record(
                        accountID: testedAccountID,
                        settings: settings,
                        succeeded: outcome.succeeded,
                        latencyMs: outcome.latencyMs,
                        failureKind: outcome.failureKind
                    )
                }
                var text = message
                if !outcome.succeeded,
                   let kind = outcome.failureKind {
                    text += "\n" + store.t(
                        kind.suggestionLocalizationKey
                    )
                }
                proxyTestMessage = text
                refreshProxyHealthText()
                isTestingProxy = false
            }
        }
    }

    /// One-line health summary for the saved endpoint
    /// (success rate, EWMA latency, consecutive failures).
    private func refreshProxyHealthText() {
        guard let account = existingAccount,
              let record = ProxyHealthStore.record(for: account),
              record.attempts > 0 else {
            proxyHealthText = nil
            return
        }
        let rate = record.successRate.map {
            "\(Int(($0 * 100).rounded()))%"
        } ?? "-"
        let latency = record.latencyEWMAms.map {
            "\(Int($0.rounded()))"
        } ?? "-"
        proxyHealthText = String(
            format: store.t("proxy_health_summary"),
            rate, record.successes, record.attempts, latency,
            record.consecutiveFailures
        )
    }

    private func importProxyLink() {
        let parsed: ProxySettings.Parsed
        switch ProxySettings.parseDetailed(proxyLinkText) {
        case .success(let value):
            parsed = value
        case .failure(let error):
            // Say exactly what is wrong. A credential-bearing link is
            // cleared even on failure so the password does not sit in
            // the text field; a link without "@" stays for correction.
            if proxyLinkText.contains("@") {
                proxyLinkText = ""
            }
            if case .unsupportedScheme(let scheme) = error {
                proxyImportMessage = String(
                    format: store.t(error.localizationKey), scheme
                )
            } else {
                proxyImportMessage = store.t(error.localizationKey)
            }
            return
        }
        guard let settings = parsed.settings else {
            proxyImportMessage = store.t("proxy_link_error_empty")
            return
        }
        draft.proxyScheme = settings.scheme
        draft.proxyHost = settings.host
        draft.proxyPortText = String(settings.port)
        draft.proxyUsername = settings.username
        draft.proxyPassword = parsed.password
        proxyLinkText = ""
        let hostPart = settings.host.contains(":") ? "[\(settings.host)]" : settings.host
        proxyImportMessage = String(
            format: store.t("proxy_link_imported"),
            "\(settings.scheme.rawValue)://\(hostPart):\(settings.port)"
        )
    }

    private func save() {
        // Belt and braces with the disabled button: never persist
        // before the stored password has loaded (it would read as
        // an intentional clear).
        guard proxyPasswordLoaded else { return }
        if isNew {
            if store.addAccount(draft: draft) != nil {
                dismiss()
            }
        } else if store.updateAccount(draft: draft) {
            let shouldRefetchAvatar = draft.restoreAutoAvatar
            let savedAccountID = accountID
            let savedStore = store
            let savedWebViewStore = webViewStore
            dismiss()
            if shouldRefetchAvatar, let savedAccountID,
               let savedWebViewStore {
                Task { @MainActor in
                    await Self.refetchAutoAvatar(
                        accountID: savedAccountID,
                        store: savedStore,
                        webViewStore: savedWebViewStore
                    )
                }
            }
        }
    }

    /// Forced automatic-avatar fetch after restore-auto / manual
    /// re-detect; AccountStore re-checks custom priority on apply.
    @MainActor
    private static func refetchAutoAvatar(
        accountID: UUID, store: AccountStore, webViewStore: WebViewStore
    ) async {
        guard let account = store.accounts.first(where: { $0.id == accountID }),
              account.avatarImageSource == .auto,
              let fetched = await webViewStore.probeAssistantAvatar(
                  account: account,
                  knownURLHash: account.autoAvatarURLHash,
                  hasCachedImage: account.avatarImageFileName != nil,
                  force: true,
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

    /// Downscales to at most 512x512 and re-encodes as JPEG so avatar
    /// files stay small enough for credential export limits.
    nonisolated private static func encodeAvatar(_ image: UIImage) -> Data? {
        let maxSide: CGFloat = 512
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.85)
    }
}

/// Shared avatar tile used by the account bar and list. The
/// account bar uses the circular form centred in its capsule;
/// lists keep the rounded-square tile.
///
/// The outer view observes the store (login dot + avatar file can
/// change under it), but the rendered tile is an Equatable inner
/// view: an unrelated store publish (update info, another
/// account's login state) re-evaluates only this cheap
/// lookup, not every avatar's image/clip/overlay subtree.
struct AccountAvatarView: View {
    @ObservedObject var store: AccountStore
    let account: Account
    var size: CGFloat = 44
    var circular: Bool = false

    var body: some View {
        AvatarTile(
            image: store.avatarImage(for: account),
            account: account,
            loginState: store.loginStates[account.id] ?? .unknown,
            size: size,
            circular: circular
        )
        .equatable()
    }
}

private struct AvatarTile: View, Equatable {
    var image: UIImage?
    var account: Account
    var loginState: LoginState
    var size: CGFloat
    var circular: Bool

    static func == (lhs: AvatarTile, rhs: AvatarTile) -> Bool {
        // UIImage equality is identity: the store cache returns the
        // same instance until the avatar file changes.
        lhs.image === rhs.image
            && lhs.account == rhs.account
            && lhs.loginState == rhs.loginState
            && lhs.size == rhs.size
            && lhs.circular == rhs.circular
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                account.color
                Text(account.avatarDisplayText)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(.white)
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
        .overlay(alignment: .bottomTrailing) {
            loginDot
                .offset(x: circular ? 0 : 2, y: circular ? 0 : 2)
        }
    }

    @ViewBuilder
    private var loginDot: some View {
        switch loginState {
        case .loggedIn:
            Circle()
                .fill(Color(red: 0.20, green: 0.78, blue: 0.35))
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
        case .loggedOut:
            Circle()
                .fill(Color.secondary.opacity(0.55))
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
        case .unknown:
            Circle()
                .fill(Color.orange.opacity(0.85))
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
        }
    }
}
