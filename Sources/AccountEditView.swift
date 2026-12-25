import ImageIO
import PhotosUI
import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
    @State private var proxyPasswordEdited = false
    @State private var applyingLoadedProxyPassword = false
    /// Keychain read failed (distinct from "no password"): save
    /// and test stay blocked until the user retries or explicitly
    /// chooses to re-enter, so a failed read can never be saved
    /// back as an intentional empty password.
    @State private var proxyPasswordLoadFailed = false
    /// Snapshot of the stored password as loaded, and the full
    /// endpoint identity it belongs to (scheme, host, port,
    /// username). If any part of that identity changes while
    /// the password field still holds this untouched value,
    /// saving/testing would send the old endpoint's password
    /// to a different credential recipient.
    @State private var loadedProxyPassword: String?
    private let originalProxySettings: ProxySettings?
    /// Turning the proxy off deletes the stored password on save;
    /// that needs an explicit confirmation first.
    @State private var showingDisableProxyConfirmation = false
    @State private var proxyDisableConfirmed = false
    @State private var proxyTestTask: Task<Void, Never>?
    @State private var proxyTestToken = 0
    @State private var disableConfirmationFromSave = false
    @State private var lastProxyOutcome: ProxyTester.Outcome?
    /// Supersedes earlier detached password loads: only the
    /// latest load may apply its result, so a slow first read
    /// cannot overwrite a retry's fresher snapshot (or land
    /// after an import/re-entry and re-block the form).
    @State private var proxyPasswordLoadToken = 0
    /// Bounded automatic retries after a failed password
    /// load. Opening the form while a commit is in flight
    /// seals the password (reconciliation refuses to run
    /// mid-commit and marks it unusable); when that commit
    /// settles nothing re-runs reconciliation, so without
    /// this the form stayed blocked until a manual retry
    /// even though the pairing was provable again.
    @State private var proxyPasswordAutoRetryCount = 0
    /// Monotonic token for avatar picks: only the latest pick may
    /// apply its result. Without it, picking A then B could end
    /// with slow-decoding A overwriting B, and removing the image
    /// while a pick was still decoding let it resurrect.
    @State private var avatarPickToken = 0
    @State private var avatarPickMessage: String?
    /// Direct-exit comparison is OFF by default: it connects
    /// without the proxy and exposes the real IP to the echo
    /// endpoints. Only an explicit toggle enables it.
    @State private var includeDirectComparison = false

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

    /// The password field still holds the stored password for
    /// the original endpoint, but the form now points at a
    /// different endpoint identity: scheme (http vs https vs
    /// socks5 -- a downgrade or a different server speaking a
    /// different protocol), host, port (a different service
    /// on the same host), or username (the password presented
    /// under a different identity). The account having had no
    /// proxy at all, with a stale stored password loaded,
    /// counts too. Saving or testing in this state would hand
    /// the old endpoint's password to the new recipient, so
    /// both stay blocked until the user re-enters or clears
    /// it. Importing a link sets `proxyPasswordEdited`, since
    /// the imported password belongs to the imported endpoint.
    private var hasStalePasswordForChangedEndpoint: Bool {
        guard draft.proxyEnabled, !proxyPasswordEdited,
              let loadedProxyPassword, !loadedProxyPassword.isEmpty,
              draft.proxyPassword == loadedProxyPassword else {
            return false
        }
        // draftProxySettings applies the same host
        // normalization and username trimming the save path
        // uses, and the original was normalized the same way
        // in init, so an untouched form compares equal.
        return draft.draftProxySettings != originalProxySettings
    }

    /// Current proxy health for the status line. Recomputed from
    /// the draft, so editing endpoint/password after a successful
    /// test drops it back to "untested" via fingerprint mismatch.
    private var currentProxyHealth: ProxyHealth {
        let passwordState: ProxyCredentialStore.PasswordState =
            proxyPasswordLoadFailed
            ? .unavailable(errSecInteractionNotAllowed)
            : (draft.proxyPassword.isEmpty
                ? .noPassword
                : .password(draft.proxyPassword))
        // No test this session: fall back to the persisted
        // outcome history so reopening the form shows the
        // same verdict as the account-bar dot (fingerprint-
        // and freshness-checked inside health()).
        if lastProxyOutcome == nil, let accountID {
            return ProxySettings.health(
                settings: draft.draftProxySettings,
                forceProxy: draft.forceProxy,
                passwordState: passwordState,
                outcomes: ProxyOutcomeStore.outcomes(for: accountID)
            )
        }
        return ProxySettings.health(
            settings: draft.draftProxySettings,
            forceProxy: draft.forceProxy,
            passwordState: passwordState,
            lastOutcome: lastProxyOutcome
        )
    }

    /// Resigns whichever field holds the keyboard (proxy
    /// link/host/password) so test/import results and the
    /// health line are not hidden under it.
    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
    }

    /// Proxy toggle with a confirmation gate on switching off
    /// when a password would be deleted by the next save.
    private var proxyEnabledBinding: Binding<Bool> {
        Binding(
            get: { draft.proxyEnabled },
            set: { newValue in
                if !newValue, draft.proxyEnabled,
                   !draft.proxyPassword.isEmpty
                    || !(loadedProxyPassword ?? "").isEmpty {
                    showingDisableProxyConfirmation = true
                } else {
                    draft.proxyEnabled = newValue
                    if newValue {
                        proxyDisableConfirmed = false
                    }
                }
            }
        )
    }

    init(store: AccountStore, webViewStore: WebViewStore? = nil, account: Account?) {
        _store = ObservedObject(wrappedValue: store)
        self.webViewStore = webViewStore
        accountID = account?.id
        // Normalize exactly as AccountDraft.draftProxySettings
        // does (host canonicalization via ProxySettings init,
        // username trimmed), so the stale-password guard
        // compares endpoint identities, not spellings.
        originalProxySettings = account?.proxySettings.map {
            ProxySettings(
                scheme: $0.scheme, host: $0.host, port: $0.port,
                username: $0.username.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            )
        }
        if let account {
            // No synchronous Keychain read here: init runs on the
            // presenting tap, and a slow Keychain froze the sheet
            // before it appeared. The password is loaded onAppear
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
                                    // Invalidate any in-flight pick so
                                    // it cannot resurrect the image.
                                    avatarPickToken += 1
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
                                    avatarPickToken += 1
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
                            if let avatarPickMessage {
                                Text(avatarPickMessage)
                                    .font(.footnote)
                                    .foregroundColor(.red)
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
                    Toggle(store.t("proxy_enabled"), isOn: proxyEnabledBinding)
                    if draft.proxyEnabled {
                        TextField(store.t("proxy_link_placeholder"), text: $proxyLinkText)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button(store.t("proxy_import_link")) { importProxyLink() }
                            .disabled(proxyLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let proxyImportMessage {
                            Text(proxyImportMessage).font(.footnote).foregroundColor(.secondary)
                        }
                        Picker(store.t("proxy_scheme"), selection: $draft.proxyScheme) {
                            Text("HTTP (CONNECT)").tag(ProxySettings.Scheme.http)
                            Text("HTTPS (TLS)").tag(ProxySettings.Scheme.https)
                            Text("SOCKS5").tag(ProxySettings.Scheme.socks5)
                        }
                        // The classic trap: "HTTPS proxy" in most
                        // providers' docs means a plain HTTP CONNECT
                        // proxy used for HTTPS sites. Here HTTPS
                        // means TLS to the proxy itself first, which
                        // a plain CONNECT proxy cannot answer.
                        Text(store.t("proxy_scheme_note"))
                            .font(.footnote)
                            .foregroundColor(.secondary)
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
                        if proxyPasswordLoadFailed {
                            Text(store.t("proxy_password_unavailable"))
                                .font(.footnote)
                                .foregroundColor(.red)
                            Button(store.t("proxy_password_retry")) {
                                loadProxyPassword(resetAutoRetry: true)
                            }
                            Button(store.t("proxy_password_reenter")) {
                                // Explicit choice to replace the
                                // unreadable stored password.
                                proxyPasswordLoadFailed = false
                                loadedProxyPassword = nil
                                draft.proxyPassword = ""
                                proxyPasswordEdited = true
                                proxyPasswordLoaded = true
                            }
                        }
                        if hasStalePasswordForChangedEndpoint {
                            Text(store.t("proxy_password_host_changed"))
                                .font(.footnote)
                                .foregroundColor(.red)
                            Button(store.t("proxy_password_clear_old")) {
                                draft.proxyPassword = ""
                                proxyPasswordEdited = true
                            }
                        }
                        if draft.proxyUsername
                            .trimmingCharacters(
                                in: .whitespacesAndNewlines
                            ).count > ProxySettings.maxUsernameLength {
                            Text(store.t("proxy_error_username_too_long"))
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                        if draft.proxyPassword.count
                            > ProxySettings.maxPasswordLength {
                            Text(store.t("password_too_long"))
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                        if !draft.proxyIsValid {
                            // Specific reason when the settings
                            // themselves are at fault (IDN host,
                            // bad port...), generic otherwise.
                            let issue = draft.draftProxySettings?
                                .validationIssues(
                                    password: draft.proxyPassword
                                ).first
                            Text(store.t(
                                issue?.localizationKey ?? "proxy_invalid"
                            ))
                            .font(.footnote)
                            .foregroundColor(.red)
                        }
                        HStack {
                            Text(store.t("proxy_health_label"))
                            Spacer()
                            Text(store.t(currentProxyHealth.localizationKey))
                                .foregroundColor(.secondary)
                        }
                        .font(.footnote)
                        if draft.proxyEnabled {
                            Toggle(
                                L10n.resolvedLanguage(store.languageMode) == .zh
                                    ? "对比直连出口 IP"
                                    : "Compare with direct exit IP",
                                isOn: $includeDirectComparison
                            )
                            .font(.footnote)
                            .disabled(isTestingProxy)
                            Text(L10n.resolvedLanguage(store.languageMode) == .zh
                                ? "开启后测试会绕过代理直连出口查询服务，对方将看到你的真实 IP；默认关闭，不暴露。"
                                : "When on, the test connects directly (bypassing the proxy) to exit-IP services, which will see your real IP. Off by default.")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Button {
                            if isTestingProxy {
                                proxyTestTask?.cancel()
                            } else {
                                testProxy()
                            }
                        } label: {
                            HStack {
                                Text(store.t(isTestingProxy
                                    ? "proxy_test_cancel"
                                    : "proxy_test"))
                                Spacer()
                                if isTestingProxy {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(!isTestingProxy
                            && (!draft.proxyIsValid
                                || !proxyPasswordLoaded
                                || hasStalePasswordForChangedEndpoint))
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
                    Button(store.t("cancel")) {
                        proxyTestTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) { save() }
                        .disabled(!draft.isValid || !proxyPasswordLoaded
                            || hasStalePasswordForChangedEndpoint)
                }
            }
            .onChange(of: photoItem) { _, newItem in
                // Every change (including clearing the item on
                // remove/restore) supersedes earlier picks: a
                // slow decode of pick A must not overwrite pick
                // B, nor resurrect an image after removal.
                avatarPickToken += 1
                let token = avatarPickToken
                guard let newItem else { return }
                avatarPickMessage = nil
                Task {
                    // Stream the pick to a temp file, then
                    // size-cap + downsample-decode + JPEG-encode
                    // off the main actor. Loading the whole photo
                    // as Data and fully decoding it here could
                    // pin hundreds of MB for a 512px avatar.
                    guard let file = try? await newItem
                        .loadTransferable(type: AvatarPickFile.self)
                    else {
                        if token == avatarPickToken {
                            avatarPickMessage = store.t("avatar_pick_failed")
                        }
                        return
                    }
                    let outcome = await Task.detached(
                        priority: .userInitiated
                    ) {
                        Self.encodeAvatar(fromFileAt: file.url)
                    }.value
                    guard token == avatarPickToken else { return }
                    switch outcome {
                    case .encoded(let encoded):
                        pickedImage = UIImage(data: encoded)
                        draft.newAvatarImageData = encoded
                        draft.newAvatarImageExtension = "jpg"
                        draft.removeAvatarImage = false
                        draft.restoreAutoAvatar = false
                    case .tooLarge:
                        avatarPickMessage = store.t(
                            "dataP1_avatar_too_large"
                        )
                    case .failed:
                        avatarPickMessage = store.t("avatar_pick_failed")
                    }
                }
            }
            .sheet(isPresented: $showingDiagnostic) {
                diagnosticSheet
            }
            .confirmationDialog(
                store.t("proxy_disable_confirm_title"),
                isPresented: $showingDisableProxyConfirmation,
                titleVisibility: .visible
            ) {
                Button(
                    store.t("proxy_disable_confirm_action"),
                    role: .destructive
                ) {
                    proxyDisableConfirmed = true
                    draft.proxyEnabled = false
                    if disableConfirmationFromSave {
                        disableConfirmationFromSave = false
                        save()
                    }
                }
                Button(store.t("cancel"), role: .cancel) {}
            } message: {
                Text(store.t("proxy_disable_confirm_message"))
            }
            .onAppear {
                // GCD, not .task: let the sheet's first frame
                // commit before the Keychain load starts (the
                // load itself already runs detached; .task
                // only added a SwiftUI task for a sync call).
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard accountID != nil,
                              !proxyPasswordLoaded else { return }
                        loadProxyPassword()
                    }
                }
            }
            .onChange(of: draft.proxyPassword) { _, newValue in
                if !applyingLoadedProxyPassword {
                    proxyPasswordEdited = true
                    // The running test snapshotted the old
                    // credential; editing it mid-test must
                    // not let the test finish (or record an
                    // outcome) against the old pairing.
                    cancelProxyTestIfRunning()
                    if proxyPasswordLoadFailed, !newValue.isEmpty {
                        // Typing a replacement after a load
                        // failure is the explicit re-entry the
                        // warning asks for.
                        proxyPasswordLoadFailed = false
                        loadedProxyPassword = nil
                        proxyPasswordLoaded = true
                    }
                }
            }
            // Same for every other proxy input: a test in
            // flight holds the old endpoint snapshot, so any
            // edit (including importing a link, which sets
            // these fields, and toggling forceProxy or the
            // direct-exit comparison) cancels it instead of
            // letting it keep connecting through the old
            // proxy -- or directly, for the comparison.
            .onChange(of: draft.proxyEnabled) { _, _ in
                cancelProxyTestIfRunning()
            }
            .onChange(of: draft.proxyScheme) { _, _ in
                cancelProxyTestIfRunning()
            }
            .onChange(of: draft.proxyHost) { _, _ in
                cancelProxyTestIfRunning()
            }
            .onChange(of: draft.proxyPortText) { _, _ in
                cancelProxyTestIfRunning()
            }
            .onChange(of: draft.proxyUsername) { _, _ in
                cancelProxyTestIfRunning()
            }
            .onChange(of: draft.forceProxy) { _, _ in
                cancelProxyTestIfRunning()
            }
            .onChange(of: includeDirectComparison) { _, _ in
                cancelProxyTestIfRunning()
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
                            UIPasteboard.general.string = diagnosticReport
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

    /// Loads the stored proxy password off the main thread.
    /// A Keychain read failure is not an empty password: it
    /// blocks save/test and offers retry / explicit re-entry,
    /// instead of letting an untouched form save "" over the
    /// stored password or test unauthenticated.
    private func loadProxyPassword(resetAutoRetry: Bool = false) {
        guard let accountID else { return }
        if resetAutoRetry {
            proxyPasswordAutoRetryCount = 0
        }
        proxyPasswordLoadToken += 1
        let token = proxyPasswordLoadToken
        // A blocked password (unreconciled transaction marker)
        // reads as unavailable; give reconciliation a chance
        // to prove the pairing now that the Keychain may be
        // readable again, instead of forcing a re-entry for a
        // transient lock. Still blocked afterwards = the
        // pairing is unproven and save/test stay gated below.
        store.retryProxyPasswordReconciliation(for: accountID)
        Task {
            let state = await Task.detached(priority: .userInitiated) {
                // Bypass the cache on retry: a previous failure
                // is never cached, but a stale success must not
                // mask a just-broken Keychain either.
                ProxyCredentialStore.passwordState(
                    for: accountID, useCache: false
                )
            }.value
            guard token == proxyPasswordLoadToken else { return }
            switch state {
            case .noPassword, .password:
                let password = state.passwordValue ?? ""
                loadedProxyPassword = password
                proxyPasswordLoadFailed = false
                proxyPasswordAutoRetryCount = 0
                if !proxyPasswordEdited {
                    applyingLoadedProxyPassword = true
                    draft.proxyPassword = password
                    applyingLoadedProxyPassword = false
                }
                proxyPasswordLoaded = true
            case .unavailable, .corrupt:
                // A replacement the user typed/imported while
                // this read was in flight already resolves the
                // unreadable stored value; a late failure must
                // not re-block the form over it.
                if !proxyPasswordEdited {
                    proxyPasswordLoadFailed = true
                    proxyPasswordLoaded = false
                    // Auto-retry (bounded, ~20s): the common
                    // cause is a commit still in flight when
                    // the form opened, which seals the
                    // password until it settles; retrying
                    // reconciliation after it lands lifts the
                    // seal without forcing a manual retry or
                    // re-entry. A manual retry/import/edit
                    // supersedes this via the load token /
                    // edited flag, and a genuinely unreadable
                    // Keychain stops after the bound and
                    // keeps the manual retry/re-enter UI.
                    if proxyPasswordAutoRetryCount < 10 {
                        proxyPasswordAutoRetryCount += 1
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            guard token == proxyPasswordLoadToken,
                                  proxyPasswordLoadFailed,
                                  !proxyPasswordEdited else {
                                return
                            }
                            loadProxyPassword()
                        }
                    }
                }
            }
        }
    }

    private func cancelProxyTestIfRunning() {
        if isTestingProxy {
            proxyTestTask?.cancel()
        }
    }

    private func testProxy() {
        // Never send the previous host's untouched password to a
        // changed host, even for a test.
        guard proxyPasswordLoaded, !hasStalePasswordForChangedEndpoint else {
            return
        }
        dismissKeyboard()
        isTestingProxy = true
        proxyTestMessage = nil
        let settings = draft.draftProxySettings
        let password = draft.proxyPassword
        let language = store.languageMode
        let includeDirect = includeDirectComparison
        let forceProxy = draft.forceProxy
        let testAccountID = accountID
        proxyTestTask?.cancel()
        proxyTestToken += 1
        let token = proxyTestToken
        proxyTestTask = Task {
            let result = await ProxyTester.testDetailed(
                settings: settings, password: password, language: language,
                includeDirectComparison: includeDirect,
                accountID: testAccountID,
                forceProxy: forceProxy
            )
            // A superseded run must not overwrite a newer test's
            // message/outcome or clear its spinner. A user-cancel
            // of the current run keeps the token and reports the
            // cancelled message.
            guard token == proxyTestToken else { return }
            proxyTestMessage = result.message
            if !result.cancelled {
                lastProxyOutcome = result.outcome
                // Persist the verdict (IPs stripped inside the
                // store) so the account-bar dot keeps the
                // usable/unusable/blocked state across sheet
                // dismissals and relaunches, fingerprint- and
                // freshness-gated. A brand-new account has no
                // ID yet; its first saved test persists then.
                if let accountID {
                    ProxyOutcomeStore.record(
                        result.outcome, for: accountID
                    )
                }
            }
            isTestingProxy = false
            proxyTestTask = nil
        }
    }

    private func importProxyLink() {
        dismissKeyboard()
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
            if case .unsupportedScheme(let scheme) = error, !scheme.isEmpty {
                proxyImportMessage = String(
                    format: store.t(error.localizationKey), scheme
                )
            } else if case .unsupportedScheme = error {
                // Prefix did not look like a scheme (it may have
                // contained credentials): generic message, no echo.
                proxyImportMessage = store.t("proxy_error_unsupported_scheme")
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
        // The imported password belongs to the imported host, so
        // the changed-host guard must not treat it as the old
        // host's password -- even when it happens to be identical
        // (onChange would not fire for an unchanged value).
        proxyPasswordEdited = true
        proxyPasswordLoadToken += 1
        // An imported password also resolves a Keychain load
        // failure: it replaces the unreadable stored value.
        proxyPasswordLoadFailed = false
        proxyPasswordLoaded = true
        loadedProxyPassword = nil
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
        // an intentional clear), and never persist the old host's
        // untouched password against a changed host.
        guard proxyPasswordLoaded, !hasStalePasswordForChangedEndpoint else {
            return
        }
        dismissKeyboard()
        // Only a password the user actually typed, imported,
        // cleared, or explicitly chose to re-enter counts as
        // confirmed for the (possibly changed) endpoint. An
        // untouched loaded password stays false, so the store
        // clears it instead of pairing the old host's password
        // with a new host. Confirming the disable dialog is an
        // explicit decision about the stored password too.
        draft.proxyPasswordExplicitlySet =
            proxyPasswordEdited || proxyDisableConfirmed
        // Switching the proxy off deletes the stored password on
        // save; require the confirmation even if the toggle gate
        // was bypassed (e.g. state restored with it already off).
        if !isNew, !draft.proxyEnabled, !proxyDisableConfirmed,
           !(loadedProxyPassword ?? "").isEmpty {
            disableConfirmationFromSave = true
            showingDisableProxyConfirmation = true
            return
        }
        proxyTestTask?.cancel()
        // A proxy/forceProxy/password change must abort
        // native requests still running under the old
        // snapshot (update check, proxy test) before the
        // store publishes the new configuration; otherwise
        // they finish through the old proxy -- or direct,
        // if this save is what turns forceProxy on.
        // Password writes in the store cancel again via
        // ProxyCredentialStore; endpoint-only changes rely
        // on this.
        if let accountID,
           draft.draftProxySettings != originalProxySettings
            || draft.forceProxy != (existingAccount?.forceProxy ?? false)
            || proxyPasswordEdited {
            UpdateChecker.cancelInFlight(for: accountID)
            ProxyTester.cancelInFlight(for: accountID)
        }
        // Persist the canonical host spelling (no brackets, no
        // trailing root dot, lowercase) so stored records match
        // what import would have produced.
        if draft.proxyEnabled {
            draft.proxyHost = ProxySettings.normalizedHost(draft.proxyHost)
        }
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

    /// Largest picked photo file accepted for an avatar. The
    /// pick is streamed to a temp file and downsampled during
    /// decode, so this bounds disk/temp usage, not memory.
    nonisolated private static let maxAvatarPickFileBytes = 128 * 1024 * 1024

    enum AvatarPickOutcome: Sendable {
        case encoded(Data)
        case tooLarge
        case failed
    }

    /// Downsamples the picked file to at most 512px on its long
    /// side during decode (ImageIO thumbnail) and re-encodes as
    /// JPEG, so avatar files stay small enough for credential
    /// export limits. The full-resolution image is never
    /// materialized: a 100MP photo previously decoded whole
    /// (hundreds of MB) just to produce a 512px avatar. The
    /// temp file is always removed.
    nonisolated private static func encodeAvatar(
        fromFileAt url: URL
    ) -> AvatarPickOutcome {
        defer { try? FileManager.default.removeItem(at: url) }
        let size = (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .intValue
        guard let size, size > 0 else { return .failed }
        guard size <= maxAvatarPickFileBytes else { return .tooLarge }
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), CGImageSourceGetCount(source) > 0 else {
            return .failed
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary
        ), thumbnail.width > 0, thumbnail.height > 0,
           let jpeg = UIImage(cgImage: thumbnail)
               .jpegData(compressionQuality: 0.85),
           jpeg.count <= 5 * 1024 * 1024 else {
            return .failed
        }
        return .encoded(jpeg)
    }
}

/// A picked avatar photo as a temp file, never as in-memory
/// `Data`: `loadTransferable(type: Data.self)` materialized the
/// whole original (a ProRAW/panorama can exceed 100MB) before
/// any size check could run. The file representation copies it
/// to a temp file we own; `encodeAvatar(fromFileAt:)` stats,
/// caps and downsamples it, then deletes it.
private struct AvatarPickFile: Transferable {
    var url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "avatar-pick-\(UUID().uuidString)"
                )
            try FileManager.default.copyItem(
                at: received.file, to: destination
            )
            return AvatarPickFile(url: destination)
        }
    }
}

/// Shared avatar tile used by the account bar and list. The
/// account bar uses the circular form centred in its capsule;
/// lists keep the rounded-square tile.
///
/// The outer view deliberately does NOT observe the store:
/// with @ObservedObject every store publish (proxy revision,
/// update info, another account's login state) re-ran every
/// visible avatar's body -- cache lookup included -- even
/// inside Equatable rows/buttons that exist to skip exactly
/// that. Callers that sit inside an Equatable subtree pass
/// loginState/avatarCacheVersion as equality inputs of that
/// subtree (account bar, account list row), and sheet
/// callers already observe the store and re-create this
/// view on publish, so the login dot and image stay live
/// without a per-avatar subscription. The rendered tile is
/// an Equatable inner view, so a re-created outer view with
/// unchanged image/state still skips the image subtree.
struct AccountAvatarView: View {
    var store: AccountStore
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
