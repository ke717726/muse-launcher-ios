# Muse Launcher for iOS

一个 SwiftUI + WKWebView 的 Muse 多账号启动器。每个账号使用独立的 `WKWebsiteDataStore`，Cookie、网页存储和缓存互不共用，可在同一台 iPhone 上切换多个 muse.ai 登录状态。

功能行为以本文功能清单为准，代码为净室重写；加密凭证文件 `.musecred` 与 Windows 版互通。

## 功能（v1.4.0 一期 + 二期第一、二、三批）

- 多账号隔离登录 `https://muse.ai`，底部账号栏切换并保留页面状态
- 账号新增/编辑/删除：名称、文字或图片头像、颜色、标签；账号列表支持搜索过滤、拖动排序、滑动编辑/删除
- 登录状态点：按 `hatch_sess` Cookie 判定已登录/未登录/未知
- 账号自动显示注册邮箱/手机号：登录后多路识别并显示（cookie/会话接口/设置页抓取/RSC 页面数据/IndexedDB 抽样，只存本机；邮箱实际显示在 Meta 账号页（*.meta.com 任意子域，含 auth.meta.com），打开该页自动深扫识别并记住该页路径，muse.ai 内未命中时还会用同账号隐藏页面优先加载记住的路径、再试 Meta 账号中心与 auth.meta.com 账号路径轮询深扫兜底（可见文本+页面源码，必要时自动打开账号入口）；编辑账号页可手动重新识别，仍失败可生成诊断报告复制发回定位），手动改过的名称优先且不被覆盖，清空名称恢复自动显示
- 账号数据文件持久化（Application Support/accounts.json），三代文件备份（accounts.json.bak、.bak.1、.bak.2，另含 list_prev/list_corrupt），损坏时从备份恢复并提示，不静默当首次运行
- 外链分流：Muse、登录认证域名与普通外链（弹窗/window.open）都留在应用内当前账号的 WebView 打开，不自动跳系统浏览器（避免丢每账号代理与数据隔离、暴露真实出口 IP）；同页跳到外部站点时顶部显示返回栏（后退/返回 Muse/在浏览器打开），只有用户点「在 Safari 打开」或点按 tel:/mailto: 等非网页链接才交给系统
- 主题跟随系统/日间/夜间，同步到 muse.ai 页面（theme Cookie + DOM class），切换即时生效
- 界面语言跟随系统/简体中文/English，原生文案即时切换（网页语言跟随系统）
- 加密凭证导入/导出 `.musecred`：PBKDF2-HMAC-SHA256（60 万次）+ AES-256-GCM，与 Windows 版互通；导入永远追加新账号，登录状态恢复失败会明确提示
- 自动审批 L0/L1：关闭，或仅对当前账号自动点击权限审批卡片的允许类按钮（永不点击拒绝类）；更高档位因 iOS 后台限制不支持
- 检查更新：查 GitHub Releases，有新版在设置页提示并跳转下载页
- 每账号代理：HTTP/HTTPS/SOCKS5、账密认证、测试代理并显示出口 IP；密码存系统钥匙串，`.musecred` 导入导出包含完整代理配置；代理不可用时不自动改走直连
- 任务面板（前台版）：设置中开启后，汇总已激活账号的待审核/进行中/空闲/未知状态与最近完成记录；后台不监测
- 工作组（合并会话基础版）：2 个以上账号组成工作组，统一对话列表从成员页面抓取并持久登记；失效对话可见并可恢复；支持显式手动续聊（填入目标输入框，不自动发送）
- 不包含额度探测、额度用完自动切号或无感续聊
- 后退、前进、刷新、在 Safari 打开、加载进度条、下拉刷新
- 下载到本机：http/https 附件与 muse.ai 页面生成的 blob/data 文件都保存到应用沙盒 `Documents/Downloads`（「文件 → 我的 iPhone → Muse Launcher → Downloads」可见），下载完成弹窗可导出副本到其他位置、清理旧下载或直接关闭；https 下载上限 512MB（声明长度预检 + 流式超限取消），blob/data 上限 32MB，超限与保存失败都会弹窗提示、不静默丢失
- 液态玻璃（Liquid Glass，iOS 26+）：工具栏玻璃按钮（后退/前进/刷新固定左侧，其余横向滑动、两端渐隐）、浮动玻璃账号栏（圆形头像在胶囊内居中，未选中只显示头像，选中展开为头像+邮箱名并形变切换）、横幅与主要按钮玻璃化；设置中可关闭回退普通材质，iOS 17–25 自动使用材质回退
- 账号头像自动取自该账号 muse.ai 页面里 Muse 回复旁的头像（页面加载/切账号时限频刷新，抓不到回退字母头像）；从相册选的自定义头像优先且不被自动覆盖，编辑账号页可恢复自动头像
- 仅支持 iPhone，最低 iOS 17.0

- 共享空间：本地文件/文本接力区，创建时显式绑定账号且绑定锁定（删除重建才能改）；只有绑定账号能查看、导入与投喂，绑定账号被删后空间转为只读恢复
- 空间文件：从「文件」/相册图片/相册视频/剪贴板文本导入（单文件 ≤256MB，后台复制带进度），支持预览、分享、重命名、删除、多选
- 投喂到绑定账号：单文件直投、多文件打包 ZIP（含 manifest 与接力说明），接力提示词复制到剪贴板；JS 构造 File 填入输入框附件（≤10MB），不自动发送；失败或超限时文件暂存到「文件 → 我的 iPhone → Muse Launcher → SharedSpaceFeed」供手动选取，也可分享或复制图片到剪贴板
- .musespace.zip 导入导出：导出整个空间；导入时重新选择绑定账号并重映射条目 ID，带条目数/大小/路径穿越等安全校验，失败整包回滚

- 多账号工作流：选参与账号与 Planner 账号并输入总任务，Planner 拆出子任务 DAG（确认/可编辑后执行），Worker 按依赖轮换派发、异号盲审（PASS/REWORK/REPLAN，重规划上限 3 次），能力熔断冷却 12 小时、毒丸节点隔离；每步超时停下给重试/跳过/终止/手动填写，汇总可复制分享，模板与运行历史可回看。执行期间须保持应用前台，切后台自动暂停；消息仅在用户显式启动后逐步发送，过程可见可取消

额度用完自动切号续聊不在计划内。

## 云端编译

仓库包含 XcodeGen 配置和 GitHub Actions 工作流。把项目推送到 GitHub 的 `main` 分支或 `v*` 标签后，工作流会自动运行；也可以在 GitHub 的 **Actions** 页面手动运行 **Build unsigned iOS IPA**。

工作流会：

1. 在 `macos-26` runner 上选择最新 Xcode（iOS 26 SDK，液态玻璃 API 需要）并安装 XcodeGen。
2. 根据 `project.yml` 生成 `MuseLauncher.xcodeproj`。
3. 以 Release 配置构建未签名的 iPhone 应用。
4. 打包为 `MuseLauncher-unsigned.ipa`。
5. 上传 Actions artifact，并发布到名为 `v<版本号>` 的 GitHub Release（版本号取自 `project.yml` 的 `MARKETING_VERSION`；同版本重跑时同名 IPA 覆盖更新，不发布 `latest` 标签）。

本地有 Mac 时也可以手动构建：

```bash
brew install xcodegen
xcodegen generate
open MuseLauncher.xcodeproj
```

## 使用 AltStore 签名安装

GitHub Actions 产出的是**未签名 IPA**，不能直接安装，需要先用自己的 Apple ID 签名。

1. 按 AltStore 官方说明，在电脑上安装 AltServer，并在 iPhone 上安装 AltStore。
2. 确保 iPhone 与电脑位于同一 Wi-Fi，或按 AltStore 要求使用数据线连接。
3. 从 GitHub Releases 的最新版本（`v<版本号>`）下载 `MuseLauncher-unsigned.ipa` 到 iPhone。
4. 打开 AltStore，进入 **My Apps**，点左上角 `+`，选择刚下载的 IPA。
5. 按提示输入 Apple ID 完成签名和安装。建议使用 AltStore 官方推荐的登录方式，不要把 Apple ID 密码发给任何人。
6. 首次打开如提示不受信任，按 iOS 提示到 **设置 → 通用 → VPN 与设备管理** 中信任开发者。

免费 Apple ID 签名的应用有效期为 **7 天**。AltStore 和 AltServer 正常工作、且手机与电脑能互通时，AltStore 可在到期前自动续签；也可以在 AltStore 的 **My Apps** 中手动刷新。免费账号同时可签名的自装应用数量有限，超过限制时需要先停用或删除其他自装应用。

## 说明

- Bundle ID：`com.misskey24.muselauncher`
- 版本：`1.5.3 (19)`
- 账号资料与设置保存在应用沙盒 `Application Support/accounts.json`（含备份文件），头像图片保存在 `Application Support/Avatars/`；网页登录数据由 WebKit 按账号隔离保存；待恢复的导入 Cookie 与代理密码保存在系统钥匙串，账号文件只保存脱敏代理端点。
- 本项目与 Meta / muse.ai 官方无关，请遵守目标服务条款。
