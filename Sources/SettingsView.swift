import SwiftUI

/// Global settings: theme, language, auto-approve level, credential
/// import/export, update check and about.
struct SettingsView: View {
    @ObservedObject var store: AccountStore
    /// Not observed here: only the enable toggle reads it, and it
    /// lives in its own subview below. Observing it in Settings
    /// re-rendered the whole Form on every shared-space publish
    /// (import progress ticks included) while Settings was open.
    var spaceStore: SharedSpaceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var showingAutoApproveConfirm = false
    /// Download page waiting on the Safari proxy-bypass warning.
    @State private var pendingExternalURL: URL?
    @State private var updateStatus: UpdateStatus = .idle
    @State private var updateTask: Task<Void, Never>?

    private enum UpdateStatus: Equatable {
        case idle
        case checking
        case upToDate
        case failed
        case available(String, URL)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("appearance")) {
                    Picker(store.t("theme"), selection: themeBinding) {
                        Text(store.t("theme_system")).tag(ThemeMode.system)
                        Text(store.t("theme_light")).tag(ThemeMode.light)
                        Text(store.t("theme_dark")).tag(ThemeMode.dark)
                    }
                    Picker(store.t("language"), selection: languageBinding) {
                        Text(store.t("language_system")).tag(LanguageMode.system)
                        Text(store.t("language_zh")).tag(LanguageMode.zh)
                        Text(store.t("language_en")).tag(LanguageMode.en)
                    }
                    Toggle(store.t("liquid_glass"), isOn: liquidGlassBinding)
                        .disabled(!LiquidGlass.isSupported)
                    Text(store.t(LiquidGlass.isSupported
                        ? "liquid_glass_note"
                        : "liquid_glass_unavailable"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Picker(store.t("auto_approve"), selection: autoApproveBinding) {
                        Text(store.t("auto_approve_off")).tag(0)
                        Text(store.t("auto_approve_l1")).tag(1)
                    }
                    Text(store.t("auto_approve_note"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(store.t("auto_approve"))
                }

                Section {
                    Toggle(store.t("task_board_enabled"), isOn: taskBoardBinding)
                    Text(store.t("task_board_note"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(store.t("task_board"))
                }

                Section {
                    SpaceEnabledToggle(
                        spaceStore: spaceStore,
                        title: store.t("space_enabled")
                    )
                    Text(store.t("space_enabled_note"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(store.t("shared_spaces"))
                }

                Section {
                    CredentialActionsView(store: store)
                    Text(store.t("credentials_note"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(store.t("credentials"))
                }

                Section(store.t("updates")) {
                    Button {
                        checkUpdates()
                    } label: {
                        HStack {
                            Text(store.t("check_updates"))
                            Spacer()
                            if updateStatus == .checking {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(updateStatus == .checking)

                    switch updateStatus {
                    case .idle, .checking:
                        EmptyView()
                    case .upToDate:
                        Text(store.t("up_to_date"))
                            .foregroundStyle(.secondary)
                    case .failed:
                        Text(store.t("update_check_failed"))
                            .foregroundStyle(.secondary)
                    case .available(let version, let url):
                        HStack {
                            Text("\(store.t("update_available")): \(version)")
                            Spacer()
                            Button(store.t("open_download_page")) {
                                // Safari uses neither the selected
                                // account's proxy nor its isolation:
                                // warn first when a proxy is in play
                                // instead of silently going direct.
                                if let account = store.selectedAccount,
                                   account.proxySettings != nil
                                       || account.forceProxy {
                                    pendingExternalURL = url
                                } else {
                                    openURL(url)
                                }
                            }
                        }
                    }
                }

                Section(store.t("about")) {
                    HStack {
                        Text(store.t("version"))
                        Spacer()
                        Text(UpdateChecker.currentVersion)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle(store.t("settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
            }
            .alert(
                store.t("safari_proxy_warning_title"),
                isPresented: Binding(
                    get: { pendingExternalURL != nil },
                    set: { if !$0 { pendingExternalURL = nil } }
                )
            ) {
                Button(store.t("cancel"), role: .cancel) {
                    pendingExternalURL = nil
                }
                Button(store.t("safari_open_anyway")) {
                    if let pendingExternalURL {
                        openURL(pendingExternalURL)
                    }
                    pendingExternalURL = nil
                }
            } message: {
                Text(store.t("safari_proxy_warning_message"))
            }
            .alert(
                store.t("auto_approve_confirm_title"),
                isPresented: $showingAutoApproveConfirm
            ) {
                Button(store.t("cancel"), role: .cancel) {}
                Button(store.t("enable")) {
                    store.setAutoApproveLevel(1)
                }
            } message: {
                Text(store.t("auto_approve_confirm_message"))
            }
            .onAppear {
                // Only seed from the last automatic check; never
                // overwrite a fresher manual result (up-to-date /
                // failed) with a stale available banner.
                if updateStatus == .idle, let info = store.updateInfo {
                    updateStatus = .available(info.version, info.downloadPageURL)
                }
            }
            .onDisappear {
                updateTask?.cancel()
                updateTask = nil
                if updateStatus == .checking {
                    updateStatus = .idle
                }
            }
        }
    }

    private var themeBinding: Binding<ThemeMode> {
        Binding(
            get: { store.themeMode },
            set: { store.setThemeMode($0) }
        )
    }

    private var languageBinding: Binding<LanguageMode> {
        Binding(
            get: { store.languageMode },
            set: { store.setLanguageMode($0) }
        )
    }

    private var liquidGlassBinding: Binding<Bool> {
        Binding(
            get: { store.liquidGlassEnabled },
            set: { store.setLiquidGlassEnabled($0) }
        )
    }

    private var taskBoardBinding: Binding<Bool> {
        Binding(
            get: { store.taskBoardEnabled },
            set: { store.setTaskBoardEnabled($0) }
        )
    }

    private var autoApproveBinding: Binding<Int> {
        Binding(
            get: { store.autoApproveLevel },
            set: { newValue in
                if newValue >= 1, store.autoApproveLevel == 0 {
                    showingAutoApproveConfirm = true
                } else {
                    store.setAutoApproveLevel(newValue)
                }
            }
        )
    }

    private func checkUpdates() {
        guard updateStatus != .checking else { return }
        // Capture the account whose proxy the check must use;
        // switching accounts mid-check must not reroute it.
        let account = store.selectedAccount
        // No selected account but a force-proxy account
        // exists: never fall back to a direct check (real-IP
        // leak past the forced proxy). Report the check as
        // failed -- it did not run -- and do not stamp the
        // 24h timestamp.
        guard account != nil
                || !store.accounts.contains(where: \.forceProxy)
        else {
            updateStatus = .failed
            return
        }
        updateStatus = .checking
        updateTask?.cancel()
        updateTask = Task {
            let result = await UpdateChecker.checkWithStatus(account: account)
            guard !Task.isCancelled else { return }
            // Only a successful check stamps the 24h timestamp:
            // stamping a failure suppressed the automatic retry
            // for a day after a transient network error.
            if result.succeeded {
                store.noteUpdateCheck(info: result.update)
            }
            if !result.succeeded {
                updateStatus = .failed
            } else if let info = result.update {
                updateStatus = .available(info.version, info.downloadPageURL)
            } else {
                updateStatus = .upToDate
            }
        }
    }
}

/// The one Settings row that reads SharedSpaceStore, isolated so
/// that store's publishes re-render this toggle alone.
private struct SpaceEnabledToggle: View {
    @ObservedObject var spaceStore: SharedSpaceStore
    var title: String

    var body: some View {
        Toggle(title, isOn: Binding(
            get: { spaceStore.isEnabled },
            set: { spaceStore.setEnabled($0) }
        ))
    }
}
