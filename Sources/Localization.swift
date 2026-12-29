import Foundation
import UIKit

/// Pasteboard writes stay on this device (no Universal
/// Clipboard sync to other devices); sensitive copies also
/// expire. Reads are unaffected.
enum LocalPasteboard {
    static func setString(
        _ value: String, sensitive: Bool = false
    ) {
        var options: [UIPasteboard.OptionsKey: Any] = [
            .localOnly: true
        ]
        if sensitive {
            options[.expirationDate] = Date()
                .addingTimeInterval(600)
        }
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": value]],
            options: options
        )
    }

    static func setImage(_ image: UIImage) {
        guard let data = image.pngData() else {
            UIPasteboard.general.image = image
            return
        }
        UIPasteboard.general.setItems(
            [["public.png": data]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(600),
            ]
        )
    }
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
        "settings_group_browse_security": Entry(zh: "浏览与安全", en: "Browsing & Security"),
        "settings_group_general": Entry(zh: "通用", en: "General"),
        "settings_group_features": Entry(zh: "功能", en: "Features"),
        "settings_group_data": Entry(zh: "数据", en: "Data"),
        "settings_group_updates_about": Entry(zh: "更新与关于", en: "Updates & About"),
        "settings_appearance_system": Entry(zh: "深浅随系统", en: "Follows system appearance"),
        "account_list": Entry(zh: "账号列表", en: "Accounts"),
        "return_to_claude": Entry(zh: "返回 Muse", en: "Back to Muse"),
        "external_site": Entry(zh: "外部网站", en: "External site"),
        "page_recycled": Entry(zh: "页面已回收，点按恢复", en: "Page was recycled; tap to restore"),
        "reload_now": Entry(zh: "重新加载", en: "Reload now"),
        "retry": Entry(zh: "重试", en: "Retry"),
        "cold_start_loading": Entry(
            zh: "正在打开…", en: "Opening…"
        ),
        "page_load_failed": Entry(
            zh: "页面加载失败",
            en: "Page failed to load"
        ),
        "load_blocked_cookie": Entry(
            zh: "Cookie 未就绪，已阻止加载",
            en: "Cookies are not ready; loading blocked"
        ),
        "load_blocked_migration": Entry(
            zh: "旧 Cookie 存储迁移未完成，已阻止加载，请重试",
            en: "Legacy cookie store migration did not finish; loading blocked, please retry"
        ),
        // Downloads
        "download_failed": Entry(zh: "下载失败", en: "Download failed"),
        "download_blocked": Entry(
            zh: "当前账号加载被阻止（Cookie 未就绪），已取消下载。",
            en: "This account's loading is blocked (cookies not ready); the download was cancelled."
        ),
        // Reason-specific blocked-download messages: only
        // download_blocked above is about cookies; the rest
        // name their actual cause so users do not chase a
        // cookie fix for a subframe/popup/scheme rejection.
        "download_blocked_subframe": Entry(
            zh: "页面内嵌框架自动发起的下载已被拦截，未保存。请直接点击页面上的下载按钮重试。",
            en: "A download auto-started by an embedded frame was blocked; nothing was saved. Tap the download button on the page to retry."
        ),
        "download_blocked_popup": Entry(
            zh: "页面自动弹出的下载已被拦截，未保存。请直接点击页面上的下载按钮重试。",
            en: "A download from an auto-opened popup was blocked; nothing was saved. Tap the download button on the page to retry."
        ),
        "download_unsupported_scheme": Entry(
            zh: "此链接的下载方式不受支持（非 https/blob/data），已取消，未保存。",
            en: "This link's download type is not supported (not https/blob/data); it was cancelled and nothing was saved."
        ),
        "download_cleartext_blocked": Entry(
            zh: "服务器以明文 http 返回文件，已拦截，未保存。请改用 https 链接下载。",
            en: "The server returned the file over cleartext http; it was blocked and nothing was saved. Use the https link instead."
        ),
        "download_blob_frame_blocked": Entry(
            zh: "内嵌框架或非 https 页面生成的文件无法在此保存，未下载。请在主页面点击下载重试。",
            en: "Files generated by an embedded frame or a non-https page cannot be saved here; nothing was downloaded. Tap download on the main page to retry."
        ),
        "download_busy": Entry(
            zh: "已有下载正在进行，已取消本次下载，未保存。请等当前下载完成后再点击下载。",
            en: "Other downloads are already in progress; this one was cancelled and nothing was saved. Wait for them to finish, then tap download again."
        ),
        "download_too_large": Entry(
            zh: "文件超过 32MB，无法通过此方式保存到本地。",
            en: "The file exceeds 32 MB and cannot be saved this way."
        ),
        "download_blob_failed": Entry(
            zh: "无法读取页面生成的文件，请重试。",
            en: "Could not read the file generated by the page; please retry."
        ),
        "download_missing": Entry(
            zh: "文件未能保存到本地，请重试。",
            en: "The file could not be saved on this device; please retry."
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
        "reorder_hint": Entry(zh: "点「编辑」可拖动排序、多选删除", en: "Tap Edit to reorder or multi-select delete"),
        "delete_selected": Entry(zh: "删除所选", en: "Delete Selected"),
        "delete_selected_title": Entry(zh: "删除所选账号？", en: "Delete the selected accounts?"),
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
        "avatar_text_placeholder": Entry(zh: "最多 2 字，留空用名称首字", en: "Up to 2 characters; blank uses the name initial"),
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
        "tags_placeholder": Entry(zh: "逗号分隔，每条最多 8 字", en: "Comma separated, max 8 characters each"),
        "cancel": Entry(zh: "取消", en: "Cancel"),
        "save": Entry(zh: "保存", en: "Save"),
        "delete": Entry(zh: "删除", en: "Delete"),
        "edit": Entry(zh: "编辑", en: "Edit"),
        "done": Entry(zh: "完成", en: "Done"),
        "ok": Entry(zh: "好", en: "OK"),
        // Settings
        "language": Entry(zh: "界面语言", en: "Language"),
        "language_system": Entry(zh: "跟随系统", en: "System"),
        "language_zh": Entry(zh: "简体中文", en: "Simplified Chinese"),
        "language_en": Entry(zh: "English", en: "English"),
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
            zh: "导出文件（.musecred）包含账号资料与 muse.ai 登录 Cookie。请妥善保管文件和密码。也可把 JSON 数组、Netscape cookies.txt 或原始 Cookie 头导入当前账号（自动识别格式）。",
            en: "The export file (.musecred) contains account profiles and muse.ai sign-in cookies. Keep the file and password safe. You can also import a JSON array, Netscape cookies.txt or a raw Cookie header into the current account (format auto-detected)."
        ),
        "check_updates": Entry(zh: "检查更新", en: "Check for updates"),
        "up_to_date": Entry(zh: "已是最新版本", en: "You are up to date"),
        "update_available": Entry(zh: "有新版本", en: "Update available"),
        "resend_undelivered": Entry(zh: "消息未确认送达", en: "Message not confirmed delivered"),
        "resend_action": Entry(zh: "重新发送", en: "Resend"),
        "resend_retrying": Entry(zh: "请稍候再重试", en: "Please wait before retrying"),
        "resend_draft_present": Entry(zh: "输入框已有草稿，未重发", en: "Composer has a draft; not resent"),
        "resend_failed_final": Entry(zh: "多次重发仍未送达", en: "Still undelivered after retries"),
        "open_download_page": Entry(zh: "打开下载页", en: "Open download page"),
        "update_check_failed": Entry(zh: "检查失败，请稍后再试", en: "Check failed, please try again later"),
        "version": Entry(zh: "版本", en: "Version"),
        // Credential flows
        "export_password_title": Entry(zh: "设置导出密码", en: "Set export password"),
        "import_password_title": Entry(zh: "输入导入密码", en: "Enter import password"),
        "password": Entry(zh: "密码", en: "Password"),
        "password_again": Entry(zh: "再次输入密码", en: "Enter password again"),
        "password_min_length": Entry(zh: "密码至少 12 个字符", en: "Password must be at least 12 characters"),
        "device_auth_reason": Entry(zh: "验证是你本人操作后再导出凭证", en: "Verify it is you before exporting credentials"),
        "device_auth_failed": Entry(zh: "身份验证未通过，未导出任何内容。请确认已设置锁屏密码/Face ID 后重试。", en: "Authentication failed; nothing was exported. Make sure a passcode/Face ID is set up and try again."),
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
        "export_failed": Entry(zh: "导出失败，未生成文件。请换一个密码重试。", en: "Export failed; no file was created. Try a different password."),
        "export_write_failed": Entry(zh: "导出文件写入失败，未导出。请确认设备存储空间充足后重试。", en: "Could not write the export file; nothing was exported. Check free storage and retry."),
        "export_save_to_files": Entry(zh: "保存到文件", en: "Save to Files"),
        "export_saved": Entry(zh: "已保存到文件。", en: "Saved to Files."),
        "export_save_failed": Entry(zh: "保存失败，文件未保存。请重试或用下方分享按钮。", en: "Save failed; the file was not saved. Retry or use the share button below."),
        "password_too_long": Entry(zh: "密码过长，最多 1024 个字符", en: "Password is too long (max 1024 characters)"),
        // Task board
        "task_board": Entry(zh: "任务面板", en: "Task board"),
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
        "space_recover_manifest": Entry(zh: "恢复空间清单", en: "Recover Manifest"),
        "space_degraded_note": Entry(
            zh: "该空间的清单文件损坏，文件保留在磁盘上，导出已暂停；点「恢复空间清单」重建清单，损坏的清单会另存保留、不会覆盖备份。请勿删除空间。",
            en: "This space's manifest is damaged. Files remain on disk and export is paused; tap Recover Manifest to rebuild it, archiving the damaged copy aside without overwriting the backup. Do not delete the space."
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
        "workflow_attempts": Entry(zh: "尝试 %ld 次", en: "%ld attempts"),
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
        "workflow_manual_placeholder": Entry(zh: "粘贴或编辑内容…", en: "Paste or edit content…"),
        "workflow_submit_manual": Entry(zh: "提交手动内容", en: "Submit manual content"),
        "workflow_verdict_pass": Entry(zh: "判定通过", en: "Mark PASS"),
        "workflow_verdict_rework": Entry(zh: "判定返工", en: "Mark REWORK"),
        "workflow_verdict_replan": Entry(zh: "判定重规划", en: "Mark REPLAN"),
        "workflow_request_replan": Entry(zh: "重新规划剩余部分", en: "Replan the remainder"),
        "workflow_raw_reply": Entry(zh: "原始回复", en: "Raw reply"),
        "workflow_breakers": Entry(zh: "能力熔断冷却中", en: "Capability breakers cooling down"),
        "workflow_clear_breakers": Entry(zh: "解除全部熔断", en: "Clear all breakers"),
        "workflow_graph_version": Entry(zh: "图版本 v%ld · 已重规划 %ld 次", en: "Graph v%ld · replanned %ld times"),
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
        "workflow_parse_invalid_id": Entry(zh: "子任务 id 不合法", en: "Invalid subtask id"),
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
        // MARK: - 1.5.7 (49) feature pack (A1-A9/B1-B8/C1-C5)
        // FeatureWeb
        "feature_desktop_ua": Entry(zh: "桌面版网页（桌面 UA）", en: "Desktop site (desktop user agent)"),
        "feature_desktop_ua_note": Entry(zh: "开启后以桌面 Safari 的身份加载页面，布局可能变为桌面版；切换会刷新当前页面。", en: "Loads pages as desktop Safari; the layout may switch to the desktop version. Toggling reloads the current page."),
        "feature_find_in_page": Entry(zh: "页内查找", en: "Find in page"),
        "feature_login_title": Entry(zh: "这个账号尚未登录", en: "This account is not signed in"),
        "feature_login_message": Entry(zh: "登录后即可继续使用该账号的对话。登录状态只保存在本机，并与其他账号隔离。", en: "Sign in to continue with this account's conversations. The sign-in state stays on this device and is isolated from other accounts."),
        "feature_login_continue": Entry(zh: "前往登录", en: "Go to sign in"),
        "feature_login_dismiss": Entry(zh: "稍后再说", en: "Not now"),
        "feature_login_account": Entry(zh: "账号", en: "Account"),
        // FeatureData
        "fd_cookie_import_title": Entry(zh: "Cookie 导入", en: "Cookie Import"),
        "fd_cookie_import_note": Entry(zh: "粘贴或选择文件，自动识别 JSON 数组、Netscape cookies.txt、原始 Cookie 头。导入到当前账号，覆盖同名 Cookie。", en: "Paste or pick a file; JSON array, Netscape cookies.txt and raw Cookie header are auto-detected. Imports into the current account, replacing same-name cookies."),
        "fd_cookie_paste_placeholder": Entry(zh: "在此粘贴 Cookie 文本…", en: "Paste cookie text here…"),
        "fd_cookie_pick_file": Entry(zh: "从文件导入", en: "Import from File"),
        "fd_cookie_paste_clipboard": Entry(zh: "粘贴剪贴板", en: "Paste from Clipboard"),
        "fd_cookie_only_muse": Entry(zh: "仅导入 muse.ai 域名", en: "Only import muse.ai domains"),
        "fd_cookie_preview_format": Entry(zh: "识别格式：%@", en: "Detected format: %@"),
        "fd_cookie_format_json": Entry(zh: "JSON 数组", en: "JSON array"),
        "fd_cookie_format_netscape": Entry(zh: "Netscape cookies.txt 格式", en: "Netscape cookies.txt"),
        "fd_cookie_format_header": Entry(zh: "原始 Cookie 头", en: "Raw Cookie header"),
        "fd_cookie_preview_count": Entry(zh: "可导入 %ld 个，已跳过 %ld 个（过期/无效/域名不符）", en: "%ld ready to import, %ld skipped (expired/invalid/domain)"),
        "fd_cookie_has_session": Entry(zh: "含登录会话 Cookie（hatch_sess）", en: "Includes the sign-in session cookie (hatch_sess)"),
        "fd_cookie_no_session": Entry(zh: "未发现登录会话 Cookie，导入后可能仍需登录", en: "No sign-in session cookie found; you may still need to sign in after import"),
        "fd_cookie_import_button": Entry(zh: "导入到当前账号", en: "Import into Current Account"),
        "fd_cookie_import_done": Entry(zh: "已导入 %ld 个 Cookie", en: "Imported %ld cookies"),
        "fd_cookie_import_failed": Entry(zh: "导入失败：没有可导入的 Cookie，或写入未通过校验", en: "Import failed: nothing importable, or the write did not verify"),
        "fd_cookie_parse_failed": Entry(zh: "无法识别这段文本，请确认是 JSON 数组、cookies.txt 或 Cookie 头", en: "Could not recognize this text; make sure it is a JSON array, cookies.txt, or a Cookie header"),
        "fd_cookie_tutorial": Entry(zh: "导入教程", en: "Import Guide"),
        "fd_cookie_tutorial_title": Entry(zh: "如何从电脑导出 Cookie", en: "How to Export Cookies from a Computer"),
        "fd_cookie_tutorial_body": Entry(zh: "1. 在电脑浏览器登录 muse.ai，确认已进入对话页。\n2. 用浏览器扩展导出该站 Cookie（如 Cookie-Editor / EditThisCookie 的 Export），选 JSON 格式；或导出 Netscape cookies.txt。也可以在开发者工具的网络请求里复制 Cookie 请求头。\n3. 把导出的文件传到手机（隔空投送、文件 App、微信文件等），或把文本复制过来。\n4. 回到本页：点「从文件导入」选文件，或粘贴文本。先看预览：格式识别正确、可导入数量合理，并提示「含登录会话 Cookie」。\n5. 点「导入到当前账号」，然后打开该账号页面确认已登录。\n\n注意：Cookie 等同登录凭证，不要发给他人；导出后请删除电脑和聊天记录里的副本。原始 Cookie 头没有域名信息，会按 muse.ai 导入。", en: "1. Sign in to muse.ai in a desktop browser and open a conversation.\n2. Export the site's cookies with a browser extension (e.g. Cookie-Editor / EditThisCookie Export) as JSON, or as a Netscape cookies.txt. Copying the Cookie request header from DevTools also works.\n3. Transfer the file to this phone (AirDrop, Files, etc.) or copy the text over.\n4. Back here, tap Import from File or paste the text. Check the preview first: format detected, a sensible count, and \"includes the sign-in session cookie\".\n5. Tap Import into Current Account, then open the account page to confirm you are signed in.\n\nNote: cookies are sign-in credentials — never share them, and delete the copies on your computer and in chats afterwards. A raw Cookie header carries no domain, so it is imported as muse.ai."),
        "fd_drafts_title": Entry(zh: "本地草稿箱", en: "Local Drafts"),
        "fd_draft_new": Entry(zh: "新建草稿", en: "New Draft"),
        "fd_draft_empty": Entry(zh: "还没有草稿，点右上角新建。草稿只存在本机，按账号隔离。", en: "No drafts yet; tap + to create one. Drafts stay on this device, isolated per account."),
        "fd_draft_title_placeholder": Entry(zh: "标题（可选，留空取首行）", en: "Title (optional; blank uses the first line)"),
        "fd_draft_body_placeholder": Entry(zh: "在此写草稿…", en: "Write your draft…"),
        "fd_draft_use": Entry(zh: "填入输入框", en: "Fill into Composer"),
        "fd_draft_copy": Entry(zh: "复制草稿", en: "Copy Draft"),
        "fd_draft_copied": Entry(zh: "已复制", en: "Copied"),
        "fd_draft_saved": Entry(zh: "已保存", en: "Saved"),
        "fd_draft_untitled": Entry(zh: "无标题草稿", en: "Untitled draft"),
        "fd_draft_chars": Entry(zh: "%ld 字", en: "%ld characters"),
        "fd_bookmarks_title": Entry(zh: "书签", en: "Bookmarks"),
        "fd_bookmark_add_current": Entry(zh: "收藏当前页", en: "Bookmark Current Page"),
        "fd_bookmark_added": Entry(zh: "已收藏", en: "Bookmarked"),
        "fd_bookmark_empty": Entry(zh: "还没有书签。打开对话页后点「收藏当前页」即可保存，之后一键跳回。", en: "No bookmarks yet. Open a conversation and tap Bookmark Current Page to save it for one-tap return."),
        "fd_bookmark_search": Entry(zh: "搜索书签", en: "Search bookmarks"),
        "fd_bookmark_title_placeholder": Entry(zh: "书签标题", en: "Bookmark title"),
        "fd_bookmark_no_current": Entry(zh: "当前没有可收藏的页面", en: "No page to bookmark right now"),
        "fd_bookmark_remove": Entry(zh: "取消收藏", en: "Remove Bookmark"),
        "fd_common_copy": Entry(zh: "复制", en: "Copy"),
        // FeatureSystem
        "feature_domain_lock": Entry(zh: "域名锁", en: "Domain Lock"),
        "feature_domain_lock_note": Entry(zh: "开启后网页只能在 muse.ai 及其子域名内跳转，外部链接与第三方登录页会被拦截。", en: "When on, pages can only navigate within muse.ai and its subdomains; external links and third-party sign-in pages are blocked."),
        "feature_tracker_blocking": Entry(zh: "追踪拦截", en: "Tracker Blocking"),
        "feature_tracker_blocking_note": Entry(zh: "拦截已知追踪域名的第三方脚本、图片等子资源，不影响页面跳转。", en: "Blocks third-party scripts, images and other subresources from known tracking domains. Page navigation is unaffected."),
        // FeatureGroup
        "group_dispatch_title": Entry(zh: "群聊调度", en: "Group dispatch"),
        "group_dispatch_mode_parallel": Entry(zh: "并行", en: "Parallel"),
        "group_dispatch_mode_review": Entry(zh: "审查", en: "Review"),
        "group_dispatch_mode_a2a": Entry(zh: "接力 (A2A)", en: "Relay (A2A)"),
        "group_dispatch_note_parallel": Entry(zh: "同一消息同时派发给所有目标账号。", en: "The same message goes to every target at once."),
        "group_dispatch_note_review": Entry(zh: "目标账号先作答，再由另一账号审查汇总。", en: "Targets answer first; another account reviews and sums up."),
        "group_dispatch_note_a2a": Entry(zh: "按 @ 顺序逐个接力，后一位在前一位产出上继续。", en: "Targets relay in @ order, each building on the previous output."),
        "group_dispatch_placeholder": Entry(zh: "输入消息，用 @成员 或 @all 指定账号", en: "Message… use @member or @all to pick accounts"),
        "group_dispatch_send": Entry(zh: "派发", en: "Dispatch"),
        "group_dispatch_all": Entry(zh: "所有人", en: "Everyone"),
        "group_dispatch_auto_pick": Entry(zh: "未 @ 成员：将按额度自动选一个账号（无额度数据时轮询）。", en: "No mention: one account is picked by quota (round-robin without quota data)."),
        "group_dispatch_targets": Entry(zh: "将派发给", en: "Will dispatch to"),
        "group_dispatch_unresolved": Entry(zh: "未识别的 @", en: "Unrecognized mentions"),
        "group_dispatch_empty_body": Entry(zh: "@ 后面还没有正文。", en: "Add a message after the mention."),
        "group_dispatch_queue": Entry(zh: "派发队列", en: "Dispatch queue"),
        "group_dispatch_running": Entry(zh: "运行中", en: "Running"),
        "group_dispatch_queued": Entry(zh: "排队中", en: "Queued"),
        "group_dispatch_succeeded": Entry(zh: "已完成", en: "Done"),
        "group_dispatch_failed": Entry(zh: "失败", en: "Failed"),
        "group_dispatch_skipped": Entry(zh: "已跳过", en: "Skipped"),
        "group_dispatch_cancelled": Entry(zh: "已取消", en: "Cancelled"),
        "group_dispatch_pause": Entry(zh: "暂停派发", en: "Pause dispatch"),
        "group_dispatch_resume": Entry(zh: "继续派发", en: "Resume dispatch"),
        "group_dispatch_cancel_job": Entry(zh: "取消此任务", en: "Cancel job"),
        "group_dispatch_clear_finished": Entry(zh: "清除已结束", en: "Clear finished"),
        "group_dispatch_no_jobs": Entry(zh: "暂无派发任务", en: "No dispatch jobs yet"),
        "group_dispatch_quota_unknown": Entry(zh: "额度未知", en: "Quota unknown"),
        "group_dispatch_no_account": Entry(zh: "没有可用账号（额度耗尽或不可用），未派发。", en: "No account available (quota exhausted or unavailable); nothing dispatched."),
        "group_dispatch_review_degraded": Entry(zh: "没有可用审查账号，已按并行派发。", en: "No reviewer available; dispatched in parallel instead."),
        "group_dispatch_role_executor": Entry(zh: "执行", en: "Executor"),
        "group_dispatch_role_reviewer": Entry(zh: "审查", en: "Reviewer"),
        "group_dispatch_role_relay": Entry(zh: "接力", en: "Relay"),
        // integration
        "feature_tools": Entry(zh: "工具", en: "Tools"),
        "feature_no_account_selected": Entry(zh: "请先选择一个账号", en: "Select an account first"),
        "feature_share_received": Entry(zh: "已收到分享内容", en: "Shared content received"),
        "feature_share_filled": Entry(zh: "分享内容已填入当前账号输入框，未自动发送。", en: "The shared content was filled into the current account's composer; it was not sent automatically."),
        "feature_share_fill_failed": Entry(zh: "分享内容未能填入输入框，已复制到剪贴板。", en: "The shared content could not be filled into the composer; it was copied to the clipboard."),
        "group_dispatch_executor_not_ready": Entry(zh: "账号页面未就绪，未发送。", en: "The account page was not ready; nothing was sent."),
        "group_dispatch_executor_draft": Entry(zh: "该账号输入框里有未发送草稿，未覆盖、未发送。", en: "That account's composer holds an unsent draft; it was not overwritten or sent."),
        "group_dispatch_executor_timeout": Entry(zh: "已发送，但等待回复超时；请打开该账号查看。", en: "Sent, but waiting for the reply timed out; open that account to check."),
        "group_dispatch_executor_failed": Entry(zh: "发送未确认，请打开该账号查看。", en: "The send was not confirmed; open that account to check."),
    ]
}
