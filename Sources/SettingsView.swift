import SwiftUI

/// Global settings, in the approved 68 design: an app info
/// card, then grouped sections （浏览与安全 / 通用 / 功能 /
/// 数据 / 更新与关于）, every row a coloured icon tile +
/// title + small-print subtitle. Light/dark follows the
/// system colour scheme; the anti-ghosting opaque
/// backgrounds (60/61) are retained exactly.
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
                // App info card (68 design).
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(
                                cornerRadius: 14, style: .continuous
                            )
                            .fill(LinearGradient(
                                colors: [.indigo, .purple],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ))
                            Text("M")
                                .font(.system(
                                    size: 26, weight: .bold
                                ))
                                .foregroundColor(.white)
                        }
                        .frame(width: 52, height: 52)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("MuseLauncher")
                                .font(.headline)
                            Text(
                                "\(UpdateChecker.displayVersion)"
                                + " · "
                                + store.t(
                                    "settings_appearance_system"
                                )
                            )
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }

                // 浏览与安全： domain lock + tracker blocking
                // (FeatureSettingsSection rows) and the
                // desktop-UA switch (default off, mobile
                // Safari UA; applying reloads live pages
                // whose UA actually changed).
                Section(store.t("settings_group_browse_security")) {
                    FeatureSettingsSection(
                        language: store.languageMode,
                        onRulesChanged: {
                            webViewStore?
                                .applyContentRuleListsToLiveWebViews()
                        }
                    )
                    DesktopUserAgentToggle(
                        language: store.languageMode
                    ) { enabled in
                        webViewStore?.applyDesktopUserAgent(
                            enabled: enabled
                        )
                    }
                }

                // 通用： language + auto-approve.
                Section(store.t("settings_group_general")) {
                    Picker(selection: languageBinding) {
                        Text(store.t("language_system"))
                            .tag(LanguageMode.system)
                        Text(store.t("language_zh"))
                            .tag(LanguageMode.zh)
                        Text(store.t("language_en"))
                            .tag(LanguageMode.en)
                    } label: {
                        SettingsRowLabel(
                            title: store.t("language"),
                            subtitle: nil,
                            systemImage: "globe",
                            color: .blue
                        )
                    }
                    Picker(selection: autoApproveBinding) {
                        Text(store.t("auto_approve_off")).tag(0)
                        Text(store.t("auto_approve_l1")).tag(1)
                    } label: {
                        SettingsRowLabel(
                            title: store.t("auto_approve"),
                            subtitle: store.t("auto_approve_note"),
                            systemImage: "checkmark.circle.fill",
                            color: .orange
                        )
                    }
                }

                // 功能： task board + shared spaces.
                Section(store.t("settings_group_features")) {
                    Toggle(isOn: taskBoardBinding) {
                        SettingsRowLabel(
                            title: store.t("task_board"),
                            subtitle: store.t("task_board_note"),
                            systemImage: "doc.text.fill",
                            color: .purple
                        )
                    }
                    SpaceEnabledToggle(
                        spaceStore: spaceStore,
                        title: store.t("shared_spaces"),
                        subtitle: store.t("space_enabled_note")
                    )
                }

                // 数据： encrypted credentials.
                Section(store.t("settings_group_data")) {
                    SettingsRowLabel(
                        title: store.t("credentials"),
                        subtitle: store.t("credentials_note"),
                        systemImage: "key.fill",
                        color: .red
                    )
                    CredentialActionsView(
                        store: store,
                        onCookieImported: { accountID in
                            webViewStore?.existingWebView(
                                for: accountID
                            )?.reload()
                        }
                    )
                }

                // 更新与关于.
                Section(store.t("settings_group_updates_about")) {
                    Button {
                        checkUpdates()
                    } label: {
                        HStack {
                            SettingsRowLabel(
                                title: store.t("check_updates"),
                                subtitle: nil,
                                systemImage: "arrow.up.circle.fill",
                                color: .green
                            )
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
                            Text(
                                "\(store.t("update_available"))"
                                + ": \(version)"
                            )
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

                    HStack {
                        SettingsRowLabel(
                            title: store.t("version"),
                            subtitle: nil,
                            systemImage: "info.circle.fill",
                            color: .gray
                        )
                        Spacer()
                        Text(UpdateChecker.displayVersion)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(store.t("settings"))
            .navigationBarTitleDisplayMode(.large)
            // 1.5.7 (60): opaque navigation bar + explicit
            // scroll-content top margin. The sheet is presented
            // from a 0x0 background host view, and with the
            // default translucent bar the Form's first row sat
            // half-clipped under the bar and scrolling text
            // ghosted through it （真机录屏： 顶部遮挡半行+滚动
            // 重影）. An opaque grouped-background bar makes
            // the scroll edge deterministic on iOS 17.1.2
            // regardless of presenter geometry; the margin
            // keeps the first section clear of the bar at rest.
            // Retained with the 68 design (large title).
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
            // The 68 design's cards are exactly these opaque
            // secondary-grouped rows on the grouped ground.
            .scrollContentBackground(.visible)
            .background(
                Color(uiColor: .systemGroupedBackground)
            )
            .listRowBackground(
                Color(uiColor: .secondarySystemGroupedBackground)
            )
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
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

/// Settings row label in the 68 design: coloured icon tile,
/// title, optional small-print subtitle. Shared by the
/// settings rows defined in FeatureSystem/FeatureWeb.
struct SettingsRowLabel: View {
    var title: String
    var subtitle: String?
    var systemImage: String
    var color: Color

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(
                    cornerRadius: 8, style: .continuous
                )
                .fill(color)
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundColor(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(
                            horizontal: false, vertical: true
                        )
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// The one Settings row that reads SharedSpaceStore, isolated so
/// that store's publishes re-render this toggle alone.
private struct SpaceEnabledToggle: View {
    @ObservedObject var spaceStore: SharedSpaceStore
    var title: String
    var subtitle: String

    var body: some View {
        Toggle(isOn: Binding(
            get: { spaceStore.isEnabled },
            set: { spaceStore.setEnabled($0) }
        )) {
            SettingsRowLabel(
                title: title,
                subtitle: subtitle,
                systemImage: "folder.fill",
                color: .yellow
            )
        }
    }
}
