import SwiftUI

/// Global settings: language, auto-approve level, credential
/// import/export, update check and about.
struct SettingsView: View {
    @ObservedObject var store: AccountStore
    /// Not observed here: only the enable toggle reads it, and it
    /// lives in its own subview below. Observing it in Settings
    /// re-rendered the whole Form on every shared-space publish
    /// (import progress ticks included) while Settings was open.
    var spaceStore: SharedSpaceStore
    /// Plain reference (actions only): observing WebViewStore
    /// would re-render the Form on navigation publishes.
    var webViewStore: WebViewStore?
    var appearanceStore: AppearanceSettingsStore = .shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var showingAutoApproveConfirm = false
    @State private var updateStatus: UpdateStatus = .idle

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
                // Density + B3/C4 rule toggles. Light/dark
                // follows the system colour scheme.
                FeatureSettingsSection(
                    appearanceStore: appearanceStore,
                    language: store.languageMode,
                    onRulesChanged: {
                        webViewStore?
                            .applyContentRuleListsToLiveWebViews()
                    }
                )

                Section {
                    Picker(store.t("language"), selection: languageBinding) {
                        Text(store.t("language_system")).tag(LanguageMode.system)
                        Text(store.t("language_zh")).tag(LanguageMode.zh)
                        Text(store.t("language_en")).tag(LanguageMode.en)
                    }
                }

                Section {
                    Picker(store.t("auto_approve"), selection: autoApproveBinding) {
                        Text(store.t("auto_approve_off")).tag(0)
                        Text(store.t("auto_approve_l1")).tag(1)
                    }
                    Text(store.t("auto_approve_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(store.t("auto_approve"))
                }

                Section {
                    Toggle(store.t("task_board_enabled"), isOn: taskBoardBinding)
                    Text(store.t("task_board_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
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
                        .foregroundColor(.secondary)
                } header: {
                    Text(store.t("shared_spaces"))
                }

                Section {
                    CredentialActionsView(
                        store: store,
                        onCookieImported: { accountID in
                            webViewStore?.existingWebView(
                                for: accountID
                            )?.reload()
                        }
                    )
                    Text(store.t("credentials_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(store.t("credentials"))
                }

                // A1: desktop-UA switch, default off (mobile
                // Safari UA). Applying reloads live pages whose
                // UA actually changed.
                Section {
                    DesktopUserAgentToggle(
                        language: store.languageMode
                    ) { enabled in
                        webViewStore?.applyDesktopUserAgent(
                            enabled: enabled
                        )
                    }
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
                            .foregroundColor(.secondary)
                    case .failed:
                        Text(store.t("update_check_failed"))
                            .foregroundColor(.secondary)
                    case .available(let version, let url):
                        HStack {
                            Text("\(store.t("update_available")): \(version)")
                                .fixedSize(
                                    horizontal: false,
                                    vertical: true
                                )
                            Spacer()
                            Button(store.t("open_download_page")) {
                                openURL(url)
                            }
                            .fixedSize()
                        }
                    }
                }

                Section(store.t("about")) {
                    HStack {
                        Text(store.t("version"))
                        Spacer()
                        Text(UpdateChecker.currentVersion)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(store.t("settings"))
            .navigationBarTitleDisplayMode(.inline)
            // 1.5.7 (60): opaque navigation bar + explicit
            // scroll-content top margin. The sheet is presented
            // from a 0x0 background host view, and with the
            // default translucent bar the Form's first row sat
            // half-clipped under the bar and scrolling text
            // ghosted through it （真机录屏: 顶部遮挡半行+滚动
            // 重影）. An opaque grouped-background bar makes
            // the scroll edge deterministic on iOS 17.1.2
            // regardless of presenter geometry; the margin
            // keeps the first section clear of the bar at rest.
            .toolbarBackground(
                Color(uiColor: .systemGroupedBackground),
                for: .navigationBar
            )
            .toolbarBackground(.visible, for: .navigationBar)
            .contentMargins(.top, 8, for: .scrollContent)
            // 1.5.7 (61): force opaque scroll + row
            // backgrounds. With the default (translucent
            // scroll edge over a live WKWebView presenter)
            // reused Form cells ghosted the previous row's
            // text while scrolling; explicit opaque grouped
            // backgrounds make every cell repaint clean.
            .scrollContentBackground(.visible)
            .background(
                Color(uiColor: .systemGroupedBackground)
            )
            .listRowBackground(
                Color(uiColor: .secondarySystemGroupedBackground)
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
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
                if let info = store.updateInfo {
                    updateStatus = .available(info.version, info.downloadPageURL)
                }
            }
        }
    }

    private var languageBinding: Binding<LanguageMode> {
        Binding(
            get: { store.languageMode },
            set: { store.setLanguageMode($0) }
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
        updateStatus = .checking
        Task {
            let result = await UpdateChecker.checkWithStatus()
            store.noteUpdateCheck(info: result.update)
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
