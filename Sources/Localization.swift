import Foundation

enum ThemeMode: String, Codable, CaseIterable {
    case system
    case light
    case dark
}

enum LanguageMode: String, Codable, CaseIterable {
    case system
    case zh
    case en
}

/// In-code bilingual string table (clean-room wording). Switching language
/// re-renders native UI immediately; the web page language follows iOS.
enum L10n {
    static func resolvedLanguage(_ mode: LanguageMode) -> LanguageMode {
        switch mode {
        case .zh, .en:
            return mode
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.lowercased().hasPrefix("zh") ? .zh : .en
        }
    }

    static func text(_ key: String, language: LanguageMode) -> String {
        guard let entry = table[key] else { return key }
        return resolvedLanguage(language) == .zh ? entry.zh : entry.en
    }

    private struct Entry {
        let zh: String
        let en: String
    }

    private static let table: [String: Entry] = [
        // Toolbar / navigation
        "back": Entry(zh: "后退", en: "Back"),
        "forward": Entry(zh: "前进", en: "Forward"),
        "reload": Entry(zh: "刷新", en: "Reload"),
        "open_in_safari": Entry(zh: "在 Safari 打开", en: "Open in Safari"),
        "settings": Entry(zh: "设置", en: "Settings"),
        "account_list": Entry(zh: "账号列表", en: "Accounts"),
        "return_to_claude": Entry(zh: "返回 Muse", en: "Back to Muse"),
        "external_site": Entry(zh: "外部网站", en: "External site"),
        "page_recycled": Entry(zh: "页面已回收，点按恢复", en: "Page was recycled; tap to restore"),
        "reload_now": Entry(zh: "重新加载", en: "Reload now"),
        "retry": Entry(zh: "重试", en: "Retry"),
        "load_blocked_proxy": Entry(
            zh: "代理不可用，已阻止加载（不会改走直连）",
            en: "Proxy unavailable; loading blocked (no direct fallback)"
        ),
        "load_blocked_cookie": Entry(
            zh: "Cookie 未就绪，已阻止加载",
            en: "Cookies are not ready; loading blocked"
        ),
        // Account bar / list
        "add": Entry(zh: "添加", en: "Add"),
        "add_account": Entry(zh: "新增账号", en: "Add Account"),
        "edit_account": Entry(zh: "编辑账号", en: "Edit Account"),
        "delete_account": Entry(zh: "删除账号", en: "Delete Account"),
        "delete_account_title": Entry(zh: "删除这个账号？", en: "Delete this account?"),
        "delete_account_message": Entry(
            zh: "该账号的登录状态、Cookie 和网页数据都会被删除，此操作不可恢复。",
            en: "This account's sign-in state, cookies and web data will be deleted. This cannot be undone."
        ),
        "search_accounts": Entry(zh: "搜索名称或标签", en: "Search name or tag"),
        "no_matching_accounts": Entry(zh: "没有匹配的账号", en: "No matching accounts"),
        "logged_in": Entry(zh: "已登录", en: "Signed in"),
        "logged_out": Entry(zh: "未登录", en: "Signed out"),
        "login_unknown": Entry(zh: "登录状态未知", en: "Sign-in state unknown"),
        "empty_title": Entry(zh: "还没有账号", en: "No accounts yet"),
        "empty_message": Entry(
            zh: "添加一个账号，或从加密凭证文件导入。每个账号的登录状态互相隔离。",
            en: "Add an account, or import from an encrypted credential file. Each account's sign-in state is isolated."
        ),
        "import_from_file": Entry(zh: "从加密文件导入账号", en: "Import from credential file"),
        "reorder_hint": Entry(zh: "点「编辑」可拖动排序、滑动删除", en: "Tap Edit to reorder or swipe to delete"),
        // Account form
        "name": Entry(zh: "名称", en: "Name"),
        "name_placeholder": Entry(zh: "账号名称（可选，最多 16 字）", en: "Account name (optional, max 16 characters)"),
        "name_too_long": Entry(zh: "名称最多 16 个字", en: "Name is limited to 16 characters"),
        "name_auto_hint": Entry(
            zh: "留空则自动显示登录账号的邮箱或手机号；填写后始终显示填写的名称。",
            en: "Leave blank to show the signed-in email or phone number automatically; a typed name always wins."
        ),
        "restore_auto_name": Entry(zh: "恢复自动显示邮箱/手机号", en: "Show email/phone automatically"),
        "identity_label": Entry(zh: "登录账号", en: "Signed-in account"),
        "identity_not_detected": Entry(zh: "尚未识别（登录后自动识别）", en: "Not detected yet (detected after sign-in)"),
        "identity_not_detected_logged_in": Entry(zh: "已登录，尚未识别到邮箱/手机号", en: "Signed in, email/phone not detected yet"),
        "identity_not_logged_in": Entry(zh: "未登录", en: "Not signed in"),
        "identity_redetect": Entry(zh: "重新识别", en: "Detect again"),
        "identity_detected_now": Entry(zh: "已识别到登录账号", en: "Signed-in account detected"),
        "identity_still_not_detected": Entry(
            zh: "仍未识别到。可以先在网页里打开 Meta 账号页或设置页（邮箱显示在那里），再回来点重新识别。",
            en: "Still not detected. Open the Meta account page or settings in the web view (the email is shown there), then tap Detect again."
        ),
        "identity_page_not_ready": Entry(
            zh: "页面还没加载好，稍等片刻再试。",
            en: "The page has not finished loading yet; try again in a moment."
        ),
        "identity_probe_busy": Entry(zh: "正在识别中，请稍候。", en: "Detection is already running; please wait."),
        "identity_diagnostic": Entry(zh: "诊断报告", en: "Diagnostics"),
        "identity_diagnostic_copy": Entry(zh: "复制报告", en: "Copy report"),
        "identity_diagnostic_copied": Entry(zh: "已复制", en: "Copied"),
        "identity_diagnostic_share": Entry(zh: "分享报告", en: "Share report"),
        "identity_diagnostic_hint": Entry(
            zh: "报告只含页面结构信息，不含密码或登录凭证；复制后发回即可帮助定位识别问题。",
            en: "The report contains page structure only, no passwords or sign-in credentials; copy and send it back to help pinpoint detection issues."
        ),
        "identity_hint": Entry(
            zh: "登录后自动识别注册邮箱或手机号，只保存在本机。",
            en: "The registered email or phone number is detected after sign-in and stored only on this device."
        ),
        "avatar_text": Entry(zh: "文字头像", en: "Text avatar"),
        "avatar_text_placeholder": Entry(zh: "最多 2 字，留空用名称首字", en: "Up to 2 characters; blank uses the name initial"),
        "avatar_image": Entry(zh: "图片头像", en: "Image avatar"),
        "pick_image": Entry(zh: "从相册选择", en: "Choose from Photos"),
        "remove_image": Entry(zh: "移除图片", en: "Remove image"),
        "restore_auto_avatar": Entry(
            zh: "恢复自动头像（Muse 头像）",
            en: "Restore automatic avatar (Muse avatar)"
        ),
        "auto_avatar_hint": Entry(
            zh: "自动头像取自该账号页面里 Muse 回复旁的头像；从相册选图后不会被自动覆盖。",
            en: "The automatic avatar comes from the Muse avatar beside replies in this account; a photo you pick is never overwritten."
        ),
        "color": Entry(zh: "颜色", en: "Color"),
        "tags": Entry(zh: "标签", en: "Tags"),
        "tags_placeholder": Entry(zh: "逗号分隔，每条最多 8 字", en: "Comma separated, max 8 characters each"),
        "proxy": Entry(zh: "每账号代理", en: "Per-account proxy"),
        "proxy_placeholder": Entry(zh: "主机", en: "Host"),
        "force_proxy": Entry(zh: "强制代理（跨端保留）", en: "Force proxy (kept for other platforms)"),
        "cancel": Entry(zh: "取消", en: "Cancel"),
        "save": Entry(zh: "保存", en: "Save"),
        "delete": Entry(zh: "删除", en: "Delete"),
        "edit": Entry(zh: "编辑", en: "Edit"),
        "done": Entry(zh: "完成", en: "Done"),
        "ok": Entry(zh: "好", en: "OK"),
        // Settings
        "appearance": Entry(zh: "外观", en: "Appearance"),
        "theme": Entry(zh: "主题", en: "Theme"),
        "theme_system": Entry(zh: "跟随系统", en: "System"),
        "theme_light": Entry(zh: "日间", en: "Light"),
        "theme_dark": Entry(zh: "夜间", en: "Dark"),
        "language": Entry(zh: "界面语言", en: "Language"),
        "language_system": Entry(zh: "跟随系统", en: "System"),
        "language_zh": Entry(zh: "简体中文", en: "Simplified Chinese"),
        "language_en": Entry(zh: "English", en: "English"),
        "liquid_glass": Entry(zh: "液态玻璃", en: "Liquid Glass"),
        "liquid_glass_note": Entry(
            zh: "iOS 26 的液态玻璃效果：工具栏、账号栏与横幅使用玻璃材质。关闭后回退到普通材质，可对比效果或省电。",
            en: "iOS 26 Liquid Glass for the toolbar, account bar and banners. Turn it off to fall back to plain materials, for comparison or battery saving."
        ),
        "liquid_glass_unavailable": Entry(
            zh: "液态玻璃需要 iOS 26 或更高版本，当前系统使用普通材质。",
            en: "Liquid Glass requires iOS 26 or later; this system uses plain materials."
        ),
        "auto_approve": Entry(zh: "自动审批", en: "Auto-approve"),
        "auto_approve_off": Entry(zh: "关闭（L0）", en: "Off (L0)"),
        "auto_approve_l1": Entry(zh: "仅当前账号（L1）", en: "Current account only (L1)"),
        "auto_approve_note": Entry(
            zh: "自动点击 Muse 的权限审批卡片（永不点击拒绝类按钮）。更高档位需要后台保活，iOS 后台会冻结网页脚本，因此不支持。",
            en: "Automatically taps Muse permission approval cards (never taps deny buttons). Higher levels need background keep-alive, which iOS does not allow for web pages."
        ),
        "auto_approve_confirm_title": Entry(zh: "开启自动审批？", en: "Turn on auto-approve?"),
        "auto_approve_confirm_message": Entry(
            zh: "开启后，当前账号页面出现权限审批卡片时会自动点击允许类按钮。请确认这符合你的使用习惯。",
            en: "When on, permission approval cards on the current account page will be approved automatically. Make sure this matches how you want to work."
        ),
        "enable": Entry(zh: "开启", en: "Turn On"),
        "credentials": Entry(zh: "加密凭证", en: "Encrypted credentials"),
        "export_credentials": Entry(zh: "导出全部账号", en: "Export all accounts"),
        "import_credentials": Entry(zh: "导入账号", en: "Import accounts"),
        "credentials_note": Entry(
            zh: "导出文件（.musecred）包含账号资料与 muse.ai 登录 Cookie，与 Windows 版互通。请妥善保管文件和密码。",
            en: "The export file (.musecred) contains account profiles and muse.ai sign-in cookies, compatible with the Windows app. Keep the file and password safe."
        ),
        "updates": Entry(zh: "更新", en: "Updates"),
        "check_updates": Entry(zh: "检查更新", en: "Check for updates"),
        "checking": Entry(zh: "正在检查…", en: "Checking…"),
        "up_to_date": Entry(zh: "已是最新版本", en: "You are up to date"),
        "update_available": Entry(zh: "有新版本", en: "Update available"),
        "open_download_page": Entry(zh: "打开下载页", en: "Open download page"),
        "update_check_failed": Entry(zh: "检查失败，请稍后再试", en: "Check failed, please try again later"),
        "about": Entry(zh: "关于", en: "About"),
        "version": Entry(zh: "版本", en: "Version"),
        // Credential flows
        "export_password_title": Entry(zh: "设置导出密码", en: "Set export password"),
        "import_password_title": Entry(zh: "输入导入密码", en: "Enter import password"),
        "password": Entry(zh: "密码", en: "Password"),
        "password_again": Entry(zh: "再次输入密码", en: "Enter password again"),
        "password_min_length": Entry(zh: "密码至少 8 个字符", en: "Password must be at least 8 characters"),
        "password_mismatch": Entry(zh: "两次输入的密码不一致", en: "Passwords do not match"),
        "export": Entry(zh: "导出", en: "Export"),
        "import": Entry(zh: "导入", en: "Import"),
        "working": Entry(zh: "处理中…", en: "Working…"),
        "export_done": Entry(zh: "导出文件已生成", en: "Export file is ready"),
        "export_missing_login": Entry(
            zh: "以下账号没有抓到登录状态，导入后需要重新登录：",
            en: "These accounts had no sign-in state captured and will need to sign in again after import:"
        ),
        "import_done": Entry(zh: "导入完成", en: "Import complete"),
        "imported_count": Entry(zh: "已追加导入账号数：", en: "Accounts imported: "),
        "import_need_relogin": Entry(
            zh: "以下账号登录状态恢复失败，资料已保留，请手动重新登录：",
            en: "Sign-in state could not be restored for these accounts; profiles were kept, please sign in again:"
        ),
        "credential_error": Entry(zh: "密码错误或文件损坏", en: "Wrong password or corrupted file"),
        "credential_version_error": Entry(zh: "不支持此账号归档版本", en: "Unsupported credential archive version"),
        "credential_too_large": Entry(
            zh: "账号数据超过 .musecred 安全上限，未导出/未导入。请减少账号数或头像后重试。",
            en: "Account data exceeds the .musecred safety limit; nothing was exported/imported. Reduce accounts or avatars and retry."
        ),
        "no_accounts_to_export": Entry(zh: "没有可导出的账号", en: "No accounts to export"),
        // Proxy (phase 2)
        "proxy_enabled": Entry(zh: "启用代理", en: "Use proxy"),
        "proxy_scheme": Entry(zh: "协议", en: "Protocol"),
        "proxy_host": Entry(zh: "主机", en: "Host"),
        "proxy_port": Entry(zh: "端口", en: "Port"),
        "proxy_username": Entry(zh: "用户名", en: "Username"),
        "proxy_password": Entry(zh: "密码", en: "Password"),
        "proxy_invalid": Entry(zh: "代理配置无效，请检查主机和端口", en: "Invalid proxy configuration; check host and port"),
        "proxy_test": Entry(zh: "测试代理", en: "Test proxy"),
        "proxy_test_ok": Entry(zh: "代理可用，出口 IP", en: "Proxy works, exit IP"),
        "proxy_test_failed": Entry(zh: "代理测试失败，请检查配置与网络", en: "Proxy test failed; check configuration and network"),
        "proxy_note": Entry(
            zh: "代理只对这个账号生效，保存后该账号页面会重建。密码保存在系统钥匙串，不写入账号文件；导出加密凭证时会包含代理账密。代理不可用时不会自动改走直连。HTTPS 指与代理服务器之间使用 TLS。强制代理为跨端保留字段，iOS 无本机地址绕过控制。",
            en: "The proxy applies to this account only; saving rebuilds its page. The password is kept in the Keychain, not the account file, and is included in encrypted credential exports. If the proxy is unreachable the app will not silently go direct. HTTPS means TLS to the proxy server. Force proxy is kept for other platforms; iOS has no loopback bypass control."
        ),
        "proxy_password_save_failed": Entry(zh: "代理密码保存到钥匙串失败，请重试", en: "Failed to save the proxy password to the Keychain; please retry"),
        "proxy_invalid_imported": Entry(zh: "导入文件中有无效的代理配置，已忽略该代理", en: "The import contained an invalid proxy configuration, which was ignored"),
        "proxy_on": Entry(zh: "代理开", en: "Proxy on"),
        "proxy_off": Entry(zh: "代理关", en: "Proxy off"),
        "edit_proxy": Entry(zh: "编辑代理", en: "Edit proxy"),
        "proxy_link_placeholder": Entry(
            zh: "粘贴代理链接 socks5://user:pass@host:port",
            en: "Paste a proxy link: socks5://user:pass@host:port"
        ),
        "proxy_import_link": Entry(zh: "从链接导入", en: "Import from link"),
        "proxy_link_invalid": Entry(zh: "链接无效，检查格式", en: "Invalid link; check the format"),
        "proxy_link_error_empty": Entry(zh: "链接为空，先粘贴代理链接", en: "The link is empty; paste a proxy link first"),
        "proxy_link_error_too_long": Entry(zh: "链接太长，不是有效的代理链接", en: "The link is too long to be a proxy link"),
        "proxy_link_error_whitespace": Entry(zh: "链接里有空格或换行，删掉后再导入", en: "The link contains spaces or line breaks; remove them and retry"),
        "proxy_link_error_scheme": Entry(
            zh: "协议 %@ 不支持，只支持 http / https / socks5",
            en: "Protocol %@ is not supported; use http, https, or socks5"
        ),
        "proxy_link_error_missing_host": Entry(zh: "链接里缺少主机地址", en: "The link is missing the host address"),
        "proxy_link_error_invalid_host": Entry(
            zh: "主机地址无效，检查域名或 IP（IPv6 要用 [ ] 包住）",
            en: "Invalid host; check the domain or IP (wrap IPv6 in [ ])"
        ),
        "proxy_link_error_invalid_port": Entry(zh: "端口不是数字，检查冒号后的端口", en: "The port is not a number; check the part after the colon"),
        "proxy_link_error_port_range": Entry(zh: "端口超出范围，应在 1–65535 之间", en: "The port is out of range; it must be 1-65535"),
        "proxy_link_error_username_encoding": Entry(
            zh: "用户名里的 % 编码无效，检查转义写法",
            en: "Invalid % encoding in the username; check the escapes"
        ),
        "proxy_link_error_password_encoding": Entry(
            zh: "密码里的 % 编码无效，检查转义写法",
            en: "Invalid % encoding in the password; check the escapes"
        ),
        "proxy_link_error_path": Entry(
            zh: "链接不能带路径、参数或 # 片段，只保留到端口为止",
            en: "The link must not contain a path, query, or # fragment; keep only up to the port"
        ),
        "proxy_link_imported": Entry(
            zh: "已导入 %@，点测试验证",
            en: "Imported %@; tap Test to verify"
        ),
        "proxy_stage_tcp_ok": Entry(zh: "① 代理端口连通 ✓", en: "① Proxy port reachable ✓"),
        "proxy_stage_tcp_failed": Entry(zh: "① 代理端口不通 ✗", en: "① Proxy port unreachable ✗"),
        "proxy_stage_direct": Entry(zh: "① 直连（无代理）", en: "① Direct (no proxy)"),
        "proxy_stage_exit_ip": Entry(zh: "② 出口 IP %@ · %@ ms ✓", en: "② Exit IP %@ · %@ ms ✓"),
        "proxy_stage_exit_ip_failed": Entry(zh: "② 出口 IP 失败（%@）✗", en: "② Exit IP failed (%@) ✗"),
        "proxy_stage_muse_ok": Entry(zh: "③ muse.ai 可达 ✓", en: "③ muse.ai reachable ✓"),
        "proxy_stage_muse_failed": Entry(zh: "③ muse.ai 不可达 ✗", en: "③ muse.ai unreachable ✗"),
        // Task board
        "task_board": Entry(zh: "任务面板", en: "Task board"),
        "task_board_enabled": Entry(zh: "启用任务面板", en: "Enable task board"),
        "task_board_note": Entry(
            zh: "仅在应用前台时读取已激活账号页面的运行状态；iOS 后台会冻结网页脚本，无法后台监测。状态靠页面标记判断，可能显示未知。",
            en: "Reads running state from activated account pages only while the app is in the foreground; iOS freezes web-page scripts in the background. State is inferred from page markers and may show as unknown."
        ),
        "task_board_accounts": Entry(zh: "账号状态", en: "Account states"),
        "task_board_recent": Entry(zh: "最近完成", en: "Recently finished"),
        "task_board_empty": Entry(zh: "暂无状态，点右上角刷新", en: "No states yet; tap refresh"),
        "task_status_waiting": Entry(zh: "待审核", en: "Waiting for approval"),
        "task_status_running": Entry(zh: "进行中", en: "Running"),
        "task_status_idle": Entry(zh: "空闲", en: "Idle"),
        "task_status_unknown": Entry(zh: "状态未知", en: "Unknown"),
        "task_status_not_activated": Entry(zh: "未激活", en: "Not activated"),
        "task_status_dormant": Entry(zh: "休眠", en: "Dormant"),
        // Work groups
        "work_groups": Entry(zh: "工作组", en: "Work groups"),
        "group_create": Entry(zh: "新建工作组", en: "New work group"),
        "group_edit": Entry(zh: "编辑工作组", en: "Edit work group"),
        "group_name_placeholder": Entry(zh: "工作组名称（最多 16 字）", en: "Group name (max 16 characters)"),
        "group_members": Entry(zh: "成员账号", en: "Members"),
        "group_members_hint_new": Entry(zh: "至少选择 2 个账号；一个账号只能属于一个工作组。", en: "Select at least 2 accounts; an account can belong to only one group."),
        "group_members_hint_edit": Entry(zh: "至少保留 1 个成员；移出成员后，其对话会标记为失效但保留在列表中。", en: "Keep at least 1 member; removed members' conversations stay listed as invalid."),
        "group_already_in": Entry(zh: "已在工作组", en: "Already in group"),
        "group_member_conflict": Entry(zh: "所选账号已属于其他工作组，保存未生效", en: "A selected account already belongs to another group; nothing was saved"),
        "group_dissolve": Entry(zh: "解散工作组", en: "Dissolve group"),
        "group_dissolve_title": Entry(zh: "解散这个工作组？", en: "Dissolve this group?"),
        "group_dissolve_message": Entry(zh: "成员账号本身不受影响，统一对话列表记录会被删除。", en: "Member accounts are unaffected; the unified conversation registry will be deleted."),
        "group_gone": Entry(zh: "工作组不存在或已解散", en: "This group no longer exists"),
        "group_refresh_threads": Entry(zh: "激活成员并刷新对话", en: "Activate members and refresh"),
        "group_threads": Entry(zh: "统一对话列表", en: "Unified conversations"),
        "group_threads_empty": Entry(zh: "还没有抓到对话。点上方刷新会激活成员账号并读取其页面侧栏链接。", en: "No conversations captured yet. Refresh activates member accounts and reads their sidebar links."),
        "group_threads_note": Entry(
            zh: "对话从成员页面可见链接抓取，未激活或侧栏未展开时可能抓不到；抓到的记录会保留，成员移出或账号删除后标记失效。",
            en: "Conversations are harvested from visible member-page links; unactivated accounts or a collapsed sidebar may yield nothing. Captured records are kept and marked invalid if a member is removed or deleted."
        ),
        "group_threads_invalid": Entry(zh: "失效对话", en: "Invalid conversations"),
        "group_thread_untitled": Entry(zh: "未命名对话", en: "Untitled conversation"),
        "group_thread_open": Entry(zh: "打开对话", en: "Open conversation"),
        "group_thread_rejoin": Entry(zh: "重新加入工作组", en: "Rejoin group"),
        "group_thread_open_standalone": Entry(zh: "以独立账号打开", en: "Open as standalone account"),
        "group_thread_open_login": Entry(zh: "打开并登录", en: "Open and sign in"),
        "group_thread_open_anyway": Entry(zh: "仍然打开", en: "Open anyway"),
        "group_thread_clear_invalid": Entry(zh: "清除失效标记", en: "Clear invalid mark"),
        "group_thread_remove": Entry(zh: "移除记录", en: "Remove record"),
        "group_invalid_member_removed": Entry(zh: "成员已移出工作组", en: "Member removed from group"),
        "group_invalid_account_deleted": Entry(zh: "账号已删除", en: "Account deleted"),
        "group_invalid_logged_out": Entry(zh: "账号未登录", en: "Account signed out"),
        "group_invalid_thread_missing": Entry(zh: "对话可能不存在", en: "Conversation may no longer exist"),
        "group_scan_none": Entry(zh: "没有可扫描的已激活成员页面", en: "No activated member page to scan"),
        // Manual continuation
        "manual_continue": Entry(zh: "手动续聊", en: "Manual continuation"),
        "manual_continue_source": Entry(zh: "来源账号", en: "Source account"),
        "manual_continue_target": Entry(zh: "目标账号", en: "Target account"),
        "manual_continue_text": Entry(zh: "要带过去的文本", en: "Text to carry over"),
        "manual_continue_note": Entry(
            zh: "文本只会填入目标账号输入框，不会自动发送；请检查后再手动发送。原页面选中文字可自动带入。",
            en: "The text is only filled into the target composer, never sent automatically. Review it, then send manually. Text selected on the source page is carried over."
        ),
        "manual_continue_copy": Entry(zh: "复制文本", en: "Copy text"),
        "manual_continue_copied": Entry(zh: "已复制到剪贴板", en: "Copied to clipboard"),
        "manual_continue_fill": Entry(zh: "填入目标账号", en: "Fill into target"),
        "manual_continue_filled": Entry(zh: "已填入目标账号输入框，请检查后手动发送", en: "Filled into the target composer; review and send manually"),
        "manual_continue_fill_failed": Entry(zh: "没找到目标输入框，文本已复制到剪贴板，请手动粘贴", en: "Target composer not found; text copied to clipboard for manual pasting"),
        // Persistence / recovery
        "recovered_notice": Entry(
            zh: "账号数据主文件损坏，已从备份恢复。损坏文件已留底保存。",
            en: "The main account data file was corrupted and has been restored from backup. The corrupted file was kept aside."
        ),
        "load_failed_title": Entry(zh: "账号数据无法读取", en: "Account data cannot be read"),
        "load_failed_message": Entry(
            zh: "主文件和备份都已损坏。为避免覆盖原有登录数据，应用已停止加载账号。损坏文件保留在应用数据目录中，可尝试手动修复后重启应用；或归档损坏文件后从空白开始（登录状态将丢失）。",
            en: "Both the main file and its backup are corrupted. To avoid overwriting existing sign-in data, account loading has stopped. Corrupted files are kept in the app data folder; fix them manually and relaunch, or archive them and start fresh (sign-in states will be lost)."
        ),
        "start_fresh": Entry(zh: "归档损坏文件并从空白开始", en: "Archive corrupted files and start fresh"),
        "backup_frozen_notice": Entry(
            zh: "账号数据曾有缺失且未能全部从备份找回，为保护旧备份，备份轮转已暂停。请先核对当前账号列表：确认无误后可恢复备份轮转；不确认则保持暂停，旧备份不会被覆盖。",
            en: "Some account data was missing and could not all be recovered from backup, so backup rotation is paused to protect the old backups. Check the current account list: if it is complete, resume backup rotation; otherwise keep it paused and the old backups stay untouched."
        ),
        "backup_unfreeze_confirm": Entry(
            zh: "当前账号无误，恢复备份轮转",
            en: "Current accounts are complete, resume backups"
        ),
        "backup_keep_frozen": Entry(zh: "保持暂停", en: "Keep paused"),
        "save_failed": Entry(zh: "保存失败，修改未生效", en: "Save failed; changes were not applied"),
        // Shared spaces
        "shared_spaces": Entry(zh: "共享空间", en: "Shared Spaces"),
        "space_enabled": Entry(zh: "启用共享空间", en: "Enable shared spaces"),
        "space_enabled_note": Entry(
            zh: "跨账号本地文件接力区。每个空间绑定固定账号，只有绑定账号能查看和投喂其中文件。",
            en: "A local file relay between accounts. Each space is bound to fixed accounts; only they can view and feed its files."
        ),
        "space_create": Entry(zh: "新建共享空间", en: "New Shared Space"),
        "space_name_placeholder": Entry(zh: "空间名称（最多 32 字）", en: "Space name (max 32 characters)"),
        "space_bind_accounts": Entry(zh: "绑定账号", en: "Bound accounts"),
        "space_bind_locked_note": Entry(
            zh: "绑定在创建时锁定，之后不可修改；要调整绑定只能删除空间重建。",
            en: "The binding locks at creation and cannot be changed; delete and recreate the space to change it."
        ),
        "space_bound_to": Entry(zh: "绑定：", en: "Bound: "),
        "space_bound_accounts": Entry(zh: "绑定账号（已锁定）", en: "Bound accounts (locked)"),
        "space_files": Entry(zh: "文件", en: "Files"),
        "space_files_unit": Entry(zh: "个文件", en: "files"),
        "space_no_files": Entry(zh: "还没有文件，点上方添加。", en: "No files yet. Add some above."),
        "space_list_note": Entry(
            zh: "文件只存在本机。投喂只把文件填入目标账号输入框附件，不会自动发送。",
            en: "Files stay on this device. Feeding only attaches files to the target composer; it never sends."
        ),
        "space_empty_title": Entry(zh: "还没有共享空间", en: "No shared spaces yet"),
        "space_empty_message": Entry(
            zh: "创建空间并绑定账号，即可在绑定账号之间接力文件和文本。",
            en: "Create a space and bind accounts to relay files and text between them."
        ),
        "space_gone": Entry(zh: "空间不存在或已删除", en: "This space no longer exists"),
        "space_options": Entry(zh: "空间选项", en: "Space options"),
        "space_rename": Entry(zh: "重命名空间", en: "Rename space"),
        "space_delete": Entry(zh: "删除空间", en: "Delete space"),
        "space_delete_title": Entry(zh: "删除这个共享空间？", en: "Delete this shared space?"),
        "space_delete_message": Entry(
            zh: "空间内所有文件都会被删除，绑定关系解除，此操作不可恢复。",
            en: "All files in the space will be deleted and the binding dissolved. This cannot be undone."
        ),
        "space_select_files": Entry(zh: "多选文件", en: "Select files"),
        "space_add_file": Entry(zh: "添加文件", en: "Add file"),
        "space_import_files": Entry(zh: "从「文件」导入", en: "Import from Files"),
        "space_import_photos": Entry(zh: "从相册导入图片", en: "Import photos"),
        "space_import_video": Entry(zh: "从相册导入视频", en: "Import video"),
        "space_paste_text": Entry(zh: "粘贴剪贴板文本", en: "Paste clipboard text"),
        "space_add_text": Entry(zh: "添加文本", en: "Add text"),
        "space_add_text_note": Entry(
            zh: "文本会存为空间内的 .txt 文件（JSON 内容存为 .json）。",
            en: "Text is stored as a .txt file in the space (.json for JSON content)."
        ),
        "space_clipboard_empty": Entry(zh: "剪贴板里没有文本", en: "No text on the clipboard"),
        "space_import_done": Entry(zh: "导入完成", en: "Import complete"),
        "space_import_partial": Entry(zh: "部分导入成功：", en: "Partially imported: "),
        "space_import_failed": Entry(zh: "导入失败，文件无法读取", en: "Import failed; the file could not be read"),
        "space_file_too_large": Entry(zh: "文件超过 256MB 上限，未导入", en: "File exceeds the 256 MB limit and was not imported"),
        "space_full": Entry(zh: "空间文件数已达上限", en: "This space has reached its file limit"),
        "space_not_bound": Entry(zh: "当前账号不在该空间的绑定名单内，操作未执行", en: "The current account is not bound to this space; nothing was done"),
        "space_locked_title": Entry(zh: "当前账号未绑定此空间", en: "Current account is not bound to this space"),
        "space_locked_message": Entry(
            zh: "只有绑定账号能查看和投喂空间文件。切换到绑定账号后即可使用。",
            en: "Only bound accounts can view and feed files here. Switch to a bound account to continue."
        ),
        "space_switch_to": Entry(zh: "切换到", en: "Switch to"),
        "space_orphaned_note": Entry(
            zh: "绑定账号都已删除：可预览、分享、导出或删除文件，但不能再投喂或导入。",
            en: "All bound accounts were deleted: preview, share, export or delete still work, but feeding and importing are disabled."
        ),
        "space_degraded": Entry(zh: "空间数据损坏", en: "Space data damaged"),
        "space_degraded_note": Entry(
            zh: "该空间的清单文件损坏，文件保留在磁盘上但暂不显示，导出已暂停；新增文件会重建清单，损坏的清单会另存保留、不会覆盖备份。",
            en: "This space's manifest is damaged. Files remain on disk but are hidden and export is paused; adding a file rebuilds the manifest, archiving the damaged copy aside without overwriting the backup."
        ),
        "space_preview": Entry(zh: "预览", en: "Preview"),
        "space_share": Entry(zh: "分享", en: "Share"),
        "space_share_file": Entry(zh: "分享文件", en: "Share file"),
        "space_copy_image": Entry(zh: "复制图片到剪贴板", en: "Copy image to clipboard"),
        "space_rename_file": Entry(zh: "重命名文件", en: "Rename file"),
        "space_delete_file_title": Entry(zh: "删除这个文件？", en: "Delete this file?"),
        "space_feed": Entry(zh: "投喂到账号", en: "Feed to account"),
        "space_feed_to": Entry(zh: "投喂到哪个账号", en: "Feed to which account"),
        "space_feed_note": Entry(
            zh: "只把文件填入该账号输入框附件，不会自动发送；接力提示词会复制到剪贴板，可粘贴后一起发送。",
            en: "Files are only attached to that account's composer, never sent. The handoff prompt is copied to the clipboard to paste."
        ),
        "space_current_account": Entry(zh: "当前账号", en: "Current"),
        "space_feed_attached": Entry(
            zh: "文件已填入目标账号输入框附件，接力提示词已复制到剪贴板，请检查后手动发送。",
            en: "Attached to the target composer. The handoff prompt is on the clipboard; review and send manually."
        ),
        "space_feed_failed": Entry(
            zh: "自动投喂没成功。文件已暂存，可分享出去，或在页面附件按钮里从「文件 → 我的 iPhone → Muse Launcher → SharedSpaceFeed」手动选取；接力提示词已复制到剪贴板。",
            en: "Automatic feeding did not work. The file is staged: share it, or pick it manually via the page attachment button from Files > On My iPhone > Muse Launcher > SharedSpaceFeed. The handoff prompt is on the clipboard."
        ),
        "space_feed_too_large": Entry(
            zh: "文件超过 10MB 自动投喂上限。文件已暂存，可分享出去，或在页面附件按钮里从「文件 → 我的 iPhone → Muse Launcher → SharedSpaceFeed」手动选取；接力提示词已复制到剪贴板。",
            en: "Over the 10 MB automatic-feed limit. The file is staged: share it, or pick it manually via the page attachment button from Files > On My iPhone > Muse Launcher > SharedSpaceFeed. The handoff prompt is on the clipboard."
        ),
        "space_feed_too_large_hint": Entry(zh: "超过自动投喂上限", en: "Over the automatic-feed limit"),
        "space_feed_unavailable": Entry(zh: "文件不存在或无法读取，投喂未执行", en: "The file is missing or unreadable; nothing was fed"),
        "space_handoff_prompt": Entry(
            zh: "这是从共享空间接力过来的文件，请先阅读附件内容再继续：",
            en: "These files were relayed from a shared space. Please read the attachments first:"
        ),
        "space_export_zip": Entry(zh: "导出 .musespace.zip", en: "Export .musespace.zip"),
        "space_import_zip": Entry(zh: "导入 .musespace.zip", en: "Import .musespace.zip"),
        "space_import_invalid": Entry(zh: "不是有效的 .musespace.zip 包", en: "Not a valid .musespace.zip bundle"),
        "space_import_too_large": Entry(zh: "包内容超过安全上限，未导入", en: "Bundle exceeds safety limits and was not imported"),
        "space_import_missing": Entry(zh: "包内清单引用的文件缺失，整包未导入", en: "Files referenced by the manifest are missing; nothing was imported"),
        "workflows": Entry(zh: "多账号工作流", en: "Workflows"),
        "workflow_new": Entry(zh: "新建工作流", en: "New workflow"),
        "workflow_title": Entry(zh: "标题（可选）", en: "Title (optional)"),
        "workflow_task": Entry(zh: "总任务描述", en: "Overall task"),
        "workflow_task_placeholder": Entry(zh: "描述要完成的总任务，Planner 会拆成子任务图", en: "Describe the overall task; the planner splits it into a subtask graph"),
        "workflow_participants": Entry(zh: "参与账号（至少 2 个）", en: "Participants (at least 2)"),
        "workflow_planner": Entry(zh: "Planner 账号", en: "Planner account"),
        "workflow_save_template": Entry(zh: "同时保存为模板", en: "Also save as template"),
        "workflow_template_name": Entry(zh: "模板名称", en: "Template name"),
        "workflow_templates": Entry(zh: "模板", en: "Templates"),
        "workflow_history": Entry(zh: "运行记录", en: "Run history"),
        "workflow_no_runs": Entry(zh: "还没有工作流记录", en: "No workflow runs yet"),
        "workflow_no_templates": Entry(zh: "还没有模板", en: "No templates yet"),
        "workflow_start_planning": Entry(zh: "开始规划", en: "Start planning"),
        "workflow_start_execution": Entry(zh: "确认计划，开始执行", en: "Confirm plan & execute"),
        "workflow_resume": Entry(zh: "继续", en: "Resume"),
        "workflow_pause": Entry(zh: "暂停", en: "Pause"),
        "workflow_cancel_run": Entry(zh: "取消工作流", en: "Cancel workflow"),
        "workflow_delete_run": Entry(zh: "删除记录", en: "Delete record"),
        "workflow_foreground_note": Entry(zh: "工作流执行期间请保持应用在前台；切到后台会自动暂停，回到前台继续。每一步都会把任务消息发到对应账号的对话里，过程可见、可取消。", en: "Keep the app in the foreground while a workflow runs; backgrounding pauses it and returning resumes. Each step sends a task message into the chosen account's conversation, visibly and cancellably."),
        "workflow_need_two_accounts": Entry(zh: "至少需要 2 个账号才能使用工作流", en: "At least 2 accounts are needed for workflows"),
        "workflow_dag": Entry(zh: "子任务图", en: "Subtask graph"),
        "workflow_no_nodes": Entry(zh: "暂无子任务，可手动添加", en: "No subtasks yet; add them manually"),
        "workflow_add_node": Entry(zh: "添加子任务", en: "Add subtask"),
        "workflow_edit_node": Entry(zh: "编辑子任务", en: "Edit subtask"),
        "workflow_node_title": Entry(zh: "子任务标题", en: "Subtask title"),
        "workflow_node_instructions": Entry(zh: "执行说明", en: "Instructions"),
        "workflow_node_acceptance": Entry(zh: "验收标准", en: "Acceptance criteria"),
        "workflow_node_capability": Entry(zh: "能力", en: "Capability"),
        "workflow_node_dependencies": Entry(zh: "依赖（逗号分隔子任务 id）", en: "Dependencies (comma-separated subtask ids)"),
        "workflow_node_assignee": Entry(zh: "指定执行账号", en: "Pinned executor"),
        "workflow_node_auto_assign": Entry(zh: "自动轮换", en: "Rotate automatically"),
        "workflow_node_depends_on": Entry(zh: "依赖", en: "Depends on"),
        "workflow_executor": Entry(zh: "执行", en: "Executor"),
        "workflow_critic": Entry(zh: "审查", en: "Reviewer"),
        "workflow_attempts": Entry(zh: "尝试 %d 次", en: "%d attempts"),
        "workflow_output": Entry(zh: "产出", en: "Deliverable"),
        "workflow_review": Entry(zh: "审查结论", en: "Review"),
        "workflow_summary": Entry(zh: "结果汇总", en: "Summary"),
        "workflow_copy_summary": Entry(zh: "复制汇总", en: "Copy summary"),
        "workflow_share_summary": Entry(zh: "分享汇总", en: "Share summary"),
        "workflow_attention": Entry(zh: "需要处理", en: "Needs your decision"),
        "workflow_retry": Entry(zh: "重试这一步", en: "Retry this step"),
        "workflow_skip": Entry(zh: "跳过", en: "Skip"),
        "workflow_abort": Entry(zh: "终止工作流", en: "Abort workflow"),
        "workflow_accept_output": Entry(zh: "接受这份产出", en: "Accept this output"),
        "workflow_manual_input": Entry(zh: "手动填写", en: "Enter manually"),
        "workflow_manual_placeholder": Entry(zh: "粘贴或编辑内容…", en: "Paste or edit content…"),
        "workflow_submit_manual": Entry(zh: "提交手动内容", en: "Submit manual content"),
        "workflow_verdict_pass": Entry(zh: "判定通过", en: "Mark PASS"),
        "workflow_verdict_rework": Entry(zh: "判定返工", en: "Mark REWORK"),
        "workflow_verdict_replan": Entry(zh: "判定重规划", en: "Mark REPLAN"),
        "workflow_request_replan": Entry(zh: "重新规划剩余部分", en: "Replan the remainder"),
        "workflow_raw_reply": Entry(zh: "原始回复", en: "Raw reply"),
        "workflow_breakers": Entry(zh: "能力熔断冷却中", en: "Capability breakers cooling down"),
        "workflow_clear_breakers": Entry(zh: "解除全部熔断", en: "Clear all breakers"),
        "workflow_graph_version": Entry(zh: "图版本 v%d · 已重规划 %d 次", en: "Graph v%d · replanned %d times"),
        "workflow_open": Entry(zh: "打开工作流", en: "Open workflow"),
        "workflow_step_planning": Entry(zh: "Planner（%@）拆解任务中…", en: "Planner (%@) is breaking down the task…"),
        "workflow_step_replanning": Entry(zh: "Planner（%@）重新规划中…", en: "Planner (%@) is replanning…"),
        "workflow_step_executing": Entry(zh: "执行「%@」（%@）…", en: "Executing \"%@\" (%@)…"),
        "workflow_step_reviewing": Entry(zh: "盲审「%@」（%@）…", en: "Blind-reviewing \"%@\" (%@)…"),
        "workflow_plan_review": Entry(zh: "计划已生成，请确认子任务图", en: "Plan ready — please review the subtask graph"),
        "workflow_paused": Entry(zh: "已暂停", en: "Paused"),
        "workflow_background_paused": Entry(zh: "已切后台，工作流暂停；回前台自动继续", en: "Backgrounded — workflow paused; resumes in foreground"),
        "workflow_cancelled": Entry(zh: "已取消", en: "Cancelled"),
        "workflow_completed": Entry(zh: "全部子任务已完成", en: "All subtasks completed"),
        "workflow_blocked": Entry(zh: "没有可执行的子任务（依赖失败或图有环），请处理后重试", en: "No runnable subtask (failed dependency or cycle); fix and retry"),
        "workflow_another_running": Entry(zh: "已有工作流在运行，先暂停或取消它", en: "Another workflow is running; pause or cancel it first"),
        "workflow_invalid_run": Entry(zh: "工作流配置无效（参与账号或 Planner 有问题）", en: "Invalid workflow setup (participants or planner)"),
        "workflow_planner_missing": Entry(zh: "Planner 账号不存在或已被删除", en: "Planner account is missing or deleted"),
        "workflow_no_worker": Entry(zh: "没有可派发的执行账号（熔断冷却或账号被删）", en: "No eligible executor (breaker cooldown or deleted account)"),
        "workflow_no_critic": Entry(zh: "没有可用的异号审查账号", en: "No eligible reviewer account (must differ from executor)"),
        "workflow_composer_draft": Entry(zh: "目标账号输入框里有未发送的草稿，为避免覆盖已停下；请先处理草稿再重试", en: "The target composer holds an unsent draft; stopped to avoid overwriting it. Clear it and retry"),
        "workflow_composer_missing": Entry(zh: "找不到输入框（页面未加载完或未登录）", en: "Composer not found (page not loaded or signed out)"),
        "workflow_not_muse_page": Entry(zh: "目标账号当前不在 muse.ai 页面", en: "Target account is not on a muse.ai page"),
        "workflow_send_unconfirmed": Entry(zh: "发送未确认，请先看一眼该账号页面是否已发出，再决定重试", en: "Send not confirmed; check the account page before retrying"),
        "workflow_reply_timeout": Entry(zh: "等待回复超时", en: "Timed out waiting for the reply"),
        "workflow_waiting_approval": Entry(zh: "页面在等待权限审批，请到该账号处理后重试", en: "The page is waiting for a permission approval; handle it in that account, then retry"),
        "workflow_verdict_unparsed": Entry(zh: "审查回复无法解析出结论", en: "Could not parse a verdict from the review reply"),
        "workflow_rework_exhausted": Entry(zh: "返工次数已达上限", en: "Rework limit reached"),
        "workflow_replan_exhausted": Entry(zh: "重规划次数已达上限", en: "Replan limit reached"),
        "workflow_review_skipped": Entry(zh: "用户跳过审查", en: "Review skipped by user"),
        "workflow_manual_verdict": Entry(zh: "用户手动判定", en: "Manual verdict by user"),
        "workflow_breaker_tripped": Entry(zh: "%@ 连续失败，已熔断冷却，子任务转给其他账号", en: "%@ failed repeatedly; breaker tripped, subtask moved to another account"),
        "workflow_poison_breaker": Entry(zh: "同一子任务已在两个账号上触发熔断，判定为毒丸节点，已隔离", en: "This subtask tripped breakers on two accounts; treated as a poison node and isolated"),
        "workflow_not_ready": Entry(zh: "工作流引擎未就绪", en: "Workflow engine not ready"),
        "workflow_edit_while_running": Entry(zh: "运行中不能编辑子任务，请先暂停", en: "Pause before editing subtasks"),
        "workflow_committed_locked": Entry(zh: "已完成的子任务已固化，不能删除", en: "Committed subtasks are locked and cannot be removed"),
        "workflow_parse_no_json": Entry(zh: "回复里找不到 JSON", en: "No JSON found in the reply"),
        "workflow_parse_no_nodes": Entry(zh: "JSON 里没有子任务列表", en: "No subtask list in the JSON"),
        "workflow_parse_node_count": Entry(zh: "子任务数量不合法（1–30）", en: "Invalid subtask count (1-30)"),
        "workflow_parse_duplicate_id": Entry(zh: "子任务 id 重复或与已完成节点重名", en: "Duplicate subtask id, or reuse of a committed id"),
        "workflow_parse_empty_node": Entry(zh: "有子任务标题或说明为空", en: "A subtask has an empty title or instructions"),
        "workflow_parse_bad_dependency": Entry(zh: "依赖引用不存在或指向自己", en: "Dependency references a missing node or itself"),
        "workflow_parse_cycle": Entry(zh: "子任务图存在环", en: "The subtask graph contains a cycle"),
        "workflow_poison_empty": Entry(zh: "产出为空，已隔离，未向下游传播", en: "Empty output isolated; not propagated downstream"),
        "workflow_poison_oversized": Entry(zh: "产出过长，已隔离，未向下游传播", en: "Oversized output isolated; not propagated downstream"),
        "workflow_poison_error_marker": Entry(zh: "产出疑似错误信息，已隔离，未向下游传播", en: "Output looks like an error message; isolated, not propagated"),
        "workflow_node_pending": Entry(zh: "待依赖", en: "Pending"),
        "workflow_node_ready": Entry(zh: "就绪", en: "Ready"),
        "workflow_node_running": Entry(zh: "执行中", en: "Running"),
        "workflow_node_verifying": Entry(zh: "审查中", en: "Verifying"),
        "workflow_node_committed": Entry(zh: "已完成", en: "Committed"),
        "workflow_node_rework": Entry(zh: "待返工", en: "Rework"),
        "workflow_node_failed": Entry(zh: "失败", en: "Failed"),
        "workflow_node_skipped": Entry(zh: "已跳过", en: "Skipped"),
        "workflow_status_draft": Entry(zh: "草稿", en: "Draft"),
        "workflow_status_planning": Entry(zh: "规划中", en: "Planning"),
        "workflow_status_planReview": Entry(zh: "待确认计划", en: "Plan review"),
        "workflow_status_running": Entry(zh: "运行中", en: "Running"),
        "workflow_status_paused": Entry(zh: "已暂停", en: "Paused"),
        "workflow_status_needsAttention": Entry(zh: "需要处理", en: "Needs attention"),
        "workflow_status_completed": Entry(zh: "已完成", en: "Completed"),
        "workflow_status_failed": Entry(zh: "失败", en: "Failed"),
        "workflow_status_cancelled": Entry(zh: "已取消", en: "Cancelled"),
        "workflow_capability_research": Entry(zh: "研究", en: "Research"),
        "workflow_capability_browser": Entry(zh: "浏览", en: "Browser"),
        "workflow_capability_writing": Entry(zh: "写作", en: "Writing"),
        "workflow_capability_code": Entry(zh: "代码", en: "Code"),
        "workflow_capability_image_gen": Entry(zh: "生图", en: "Image gen"),
        "workflow_capability_video_gen": Entry(zh: "生视频", en: "Video gen"),
    ]
}
