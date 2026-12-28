# Muse Launcher for iOS

一个 SwiftUI + WKWebView 的 Muse 多账号启动器。每个账号使用独立的 `WKWebsiteDataStore`，Cookie、网页存储和缓存互不共用，可在同一台 iPhone 上切换多个 muse.ai 登录状态。

功能行为以本文功能清单为准，代码为净室重写；加密凭证文件 `.musecred` 可导入旧版导出的文件（旧字段忽略），新导出不再包含已移除功能的字段。

## 功能（当前版本 1.5.8 (69)）
- 1.5.8 (69) P0–P3 优化（同版本不升号，59 文件白名单：56 + Tests/MuseLauncherTests/ 三个单测文件）：①纯逻辑单测——新增 MuseLauncherTests 单元测试 target（Tests/MuseLauncherTests/ 三文件：LauncherDomainTests/LauncherRuntimeTests/SettingsAndBackupTests，@testable import，Debug ENABLE_TESTABILITY，GitHub macOS CI 在 Release 构建前跑 xcodebuild test，模拟器 destination 从 runner 已装列表解析不写死机型）+ #if DEBUG 自检 PureLogicSelfTests（ML_SELFTEST=1 触发，Release 不含，覆盖 XCTest 未含的重试/sendState/blob 用例）+ 可运行的 `Scripts/validate-swift-syntax.sh --selftest`（Python 镜像用例 + 抽取 26 段 JS 字面量 node --check + bundle 宿主门禁实跑，CI guard/Codemagic/默认校验均执行）；覆盖 URLPolicy、WorkflowPlanParser、sendState/重试纯决策 WorkflowRetryDecision（handleRetry 改为执行该决策）/replan 合并、ZipArchive、CredentialArchive、AccountQuota.parseResetDate、blob 文件名清洗与目的地预留。②度量——OSSignposter 标冷启动→首帧、切号→首屏（commit 结束）、makeWebView→didFinish、performCommitIO、TaskBoard probe 与整轮 refresh、进后台释放、外部下载确认等待、blob finish/finalize（均无账号/URL 载荷）；MetricKit 订阅 hang/crash/CPU/磁盘诊断与 launch/memory/hang 聚合，仅计数写统一日志、不上传不落盘（无直接 jetsam 诊断，以 peakMemory 为近似）。③B 串行化核对——外部 blob 确认队列 exactly-once、槽位释放、跨账号 presenter 重试串行均无残留，未改。④末帧快照——切号/淘汰/重建前 takeSnapshot（400pt、最多 3 张、仅内存、内存警告清空、失败静默），切回未 commit 前铺静态图且不挡触摸。⑤导航状态剥离——selectedNavigationState 移入独立 NavigationStateStore，仅前进钮/外链栏/页面覆盖层/进度条订阅，ContentView 整树不再因导航翻转重求值。⑥UserScript 合并——9 个脚本按注入时机合并为 documentStart/documentEnd 两个 bundle IIFE（location.host 门禁分发、逐模块 try/catch、顺序不变、头像模块源码字节不变）；跨时机不合并。⑦TaskBoard 事件推送——探针状态变化 1.2 秒去抖经 message handler 推送（仅 muse 主 frame、变化才发），轮询降为 15/30/45 秒兜底。取舍：不加后台保活 WebView（beginBackgroundTask 共两处：原删账号清理 + 进后台时 blob 写盘 8 秒收尾 grace，仅在有传输/确认进行中时取、回前台即结束）、不调 maxLiveWebViews、不上 SQLite/SwiftData；JS 抽资源文件会破白名单故不拆（以 node --check 替代）；SharedSpace/AccountStore 同步写盘均为回滚语义（Bool 合同），异步迁移风险高不改，自动路径本已异步。不加回代理/仪表盘/B5/液态玻璃/主题色。
- 1.5.8 (69) 全面提升（ke 批准七项）：①观察者拆分——头像刷新与登录态从 AccountStore 的 @Published 拆为窄信号（AvatarRefreshSignal/LoginStateSignal），头像解码落地/登录探针只重绘磁贴与列表，不再整页重绘 ContentView，A8 登录提示改由小观察视图驱动；②持久化异步——Workflow 手动创建/删除/清理改即时异步 checked 写（不再 ioQueue.sync 堵主线程），发送前标记仍 await 写盘后才 fill/click，写盘后发送语义不变；③启动异步加载——AccountStore 解析延后到首帧后（约 50ms），首屏为快照账号栏+骨架（点选排队、加载后生效），加载前占位状态被闸门封死（commit/自动提交/切号/快照/登录刷新全部拒绝），空占位绝不覆盖好数据；④WebView 池上限 3——≥5GiB 设备（iPhone 15 6GB）保留当前+最近两页，4GiB 级 2 页、≤3GiB 1 页，低电量或 serious/critical 热状态立即降到 1 并淘汰，内存警告仍清非选中页，LRU+淘汰重试保留，预热仍只暖 1 页省电；⑤注入脚本合并——新增共享 MutationObserver hub，头部头像/附件预览/自动审批三处全文档观察合并为一（各自防抖/门控/预算不变，无 hub 时回退自有观察），自动审批 30 秒 backstop 在页面 hidden 时停表、回可见重启并扫一次；头像脚本逻辑保持初始款不变；⑥图片降采样——选图头像先 ImageIO 降采样 512px 再编码（48MP 原图不再整幅解码），自动头像归一化改 ImageIO thumbnail 512px（4096px 源图不再整幅解码），账号磁贴 192px/预览 2560px 降采样保留；⑦后台任务收敛——切后台取消探针/预热/登录确认/切号延迟任务，前台探针任务有主可取消，切号取消旧预热，任务面板轮询在低电量下限 24 秒。未送达确证才报、选图预览、设置 UI、sheet 挂载修复保留；不加回代理/仪表盘/B5 键盘快捷键/液态玻璃/主题色。
- 1.5.8 (69) 编译修复（合并版）：热状态/低电量通知改 Swift 正确名 ProcessInfo.thermalStateDidChangeNotification/powerStateDidChangeNotification，注册热通知前先读 ProcessInfo.processInfo.thermalState（Apple 要求，否则系统不发通知）。
- 1.5.8 (69) 后台保活修复（ke diff 取优合并）：进后台只释放预热页与隐藏 Meta 探针（存 resume URL，点选重建；blob 下载中的预热页保留），已访问页保留草稿/滚动/历史，缩小挂起足迹防系统杀选中页/整 App；探针取消检查 Task.isCancelled 防取消后空转；WebContent 终止恢复用 lastKnownURL 回原会话而非首页；回前台 5 秒后重新预热次选账号。
- 1.5.8 (69) 审计小毛病修复（合并版）：外部 blob 下载落盘前原生确认（M-1）、replan 超限节点置 failed 一次重试（L-1）、http 升级拒绝 userinfo（L-2）、规划器布尔排除与额度日期 UTC 回退。
- 1.5.8 (69) ke diff 修复（合并版）：evaluate/callAsync 入口 checkCancellation，取消任务不再派发 JS；scenePhase 仅真 background 才暂停媒体/取消探针预热登录确认（.inactive 不误杀）；删 WorkGroupViews 未用 quotaStore 订阅；删自动审批死正则 ALLOW/REVIEW 并同步注释与 risk 门控。
- 1.5.7 (68) 消息框选图预览修复（ke：选择图片无法预览，同版本不升号）：根因两处——页面把所选图片渲染为 composer 上方 blob:/data: 缩略图，该缩略图在本 WKWebView 里可坏图（complete 但 naturalWidth 0）/隐形（淡入未完成）/不出现，且点开预览时页面以 blob:/data: 主框架导航或 _blank 弹窗打开，原导航策略一律静默取消、弹窗直接丢弃，点按无反应。修复：新增附件预览修复脚本（仅 muse.ai、仅图片 file-input change 时唤醒、30 秒有界观察、非常驻），记住所选 File 并基线排除选择前已有图片、候选限定 composer 区（旧消息图片不误判），页面预览健康且数量对应则完全不动，坏图/隐形则用原 File 新 object URL 重源一次并强制可见，页面预览始终不出现则在 composer 上方插入自建预览条（64px 缩略图、点开大图、关闭仅藏条不影响附件状态，发送按钮/Enter/切路由/附件删除/新选择自动清除，页面迟到预览出现自动撤条不重复）；原生侧 blob:/data: 图片点按（主框架 linkActivated 与 muse 来源弹窗）改弹原生全屏预览（捏合/双击缩放、关闭钮），blob 仅同源经页面读回、data 本地解码，均 32MB 上限、ImageIO 降采样 2560px 防解码内存峰值、单飞防叠加、呈现前复核账号可见与未阻断、非图片/超限可见弹窗，脚本自动导航仍取消、a[download] 下载路径不变。
- 1.5.7 (68) 未送达误报修复（ke 截图：消息已送达、助手回复中却弹「消息未确认送达 重新发送(0/3)」，同版本不升号）：根因是 15 秒确认超时即报未送达——慢网/生成中排队、Markdown 渲染后文本不 exact、生成期 composer 被禁用致清空标记永不 latch、stop 按钮元素复用致活动判新失败、工具/助手节点把 user 节点挤出尾 20 窗口、失败后停扫描致迟到送达永不清按钮，任一都把已送达读成未送达。改为确证才报：只有新出现的明确失败标识（捕获时已在页面的旧 toast 按元素基线排除、消息节点内的 alert 不算）且不被送达证据推翻，或 composer 清空后原文被页面恢复且无任何送达证据（仅手动重发），才弹重发；超时永不弹按钮，守卫窗 15→45 秒（生成中延长、上限 5 分钟）后静默过期。送达证据加宽：composer 清空+基线后新 user 节点（相等/包含/Markdown 去标记变体、尾窗 20→40）、清空+捕获后新起生成活动（含 stop 元素 off→on 复用）、基线后新/增长的 assistant 节点（助手回复即验收证明，可推翻失败标识）；composer 读取容忍禁用态；同会话仅 query 变化不丢守卫、切会话/切号仍隔离。失败后守卫低频续跑，迟到送达证据自动清按钮并取消自动重试；真未送达保留：明确失败自动重试≤2/总≤3、5/15 秒退避+8 秒间隔、重发前最后一刻复查、草稿不覆盖。
- 1.5.7 (68) 头像显示恢复初始源码逻辑（ke 明确要求，同版本不升号）：headerAvatarRepairScript 整段回退到初始版（1.5.6 (32) 原始逻辑，与 1.5.7 (43) 版逐字一致，仅一处注释措辞 proxy→network），删除 61–68 头像修复层——不透明胶囊/backdrop、透明框、祖先链染色、伪元素样式、占位盘/SVG 占位处理、空白判定/淡出、SPA 重挂载 rearm、30 秒扫描窗 latch、header observer 收窄等全部移除，零残留；下文 61–63 条目中的头像浮层/加底描述为历史记录，已被本条取代。初始逻辑：仅严格识别的 muse.ai 头部头像（顶部、水平居中、近方形、≥36px，带 muse/avatar 标签或在 header/nav/banner 内或下方有短名牌）才处理，健康头像不动其尺寸/位置；已加载但隐形（淡入未完成）强制可见；加载失败清 srcset 后带 ml_avatar_retry 缓存戳重试一次，仍坏则隐藏空占位容器只留名牌；渲染尺寸 >180px 上限 128px；扫描防抖+4 秒最小间隔、候选限 header 图与 DOM 前图共 24 张、输入法/编辑中跳过。注入点不变（atDocumentEnd、仅主框架、主题切换重装）。账号自动头像探测/抓取、未送达重发、选图预览、设置 UI 等无关功能不变。
- 1.5.7 (68) 设置 UI 按预览落地（settings-ui-preview-68 方案，同版本不升号）：顶部 MuseLauncher 信息卡（渐变 M 图标+版本·深浅随系统）+ 分组（浏览与安全：域名锁/追踪拦截/桌面版网页；通用：界面语言/自动审批；功能：任务面板/共享空间；数据：加密凭证；更新与关于：检查更新/版本）+ 每行彩色图标块+标题+小字说明，大标题+右上完成。防重影保留：不透明导航栏、scrollContentBackground visible、分组底+不透明行底（预览的卡片即此行底），深浅只随系统。
- 1.5.7 (68) 编译修复：Scripts.swift 两段多行字符串（generalPageFixScript、未送达重发脚本）正文缩进不足于关闭定界符层级（Swift 编译错误 Insufficient indentation），正文整体缩进到关闭层级；全仓 49 个多行字符串逐个核对仅此两处违规。Swift 会剥掉关闭定界符缩进，注入 JS 内容字节不变，功能零改动。
- 1.5.7 (68) 合并审计修复（同版本，不升 69）：P1 逻辑——删账号 legacy 映射指向存活账号只清映射不删仓、Cookie 迁移失败读写 fail-closed、未送达 explicitFailure 闩锁在重试前见新用户节点清失败取消重试、群聊绑 conversationKey 异会话不计数、workflowSend 根路径绑定收窄+click 前复核；P1 流畅——发送 capture 全 DOM 扫描预算化（缓存 composer/send、按钮≤50、baseline 最后 20、failure 只 [role=alert]≤20、tick 先查 composer）、骨架 didCommit+settle 消退不等 didFinish；P2——下载确认呈现失败兜底、三条下载路径统一确认+限流、resume 查 loadBlocked+账号存活、auth popup host 收窄、SharedSpace 投喂 entryIDs 全集+导出后复验、凭证导出复核 identity+截断报错、pending 写前查 tombstone、Workflow 证据绑会话、键盘曲线 (0.38,0.7,0.125,1) 且 sheet 内键盘不塌账号栏、预热门控（≥5s/无交互/非 streaming/thermal/非 constrained）、autoApprove mutation 门控收窄、ReadingPosition prune 每账号一次+idle；残留——删排版密度无作用设置全链、README 下载/聊天路由口径修正并补 57/58 条目；P3 廉价项——FaceID 文案、注释版本号、死 L10n/import、evaluateWithTimeout 收敛、关于页 1.5.7 (68)、校验器版本 needle、工具栏 Group、nonisolated(unsafe) 标注、CredentialArchive import Security+NSNumber 严格校验、zip 写侧路径校验、群聊同名消歧+tidy 不折叠代码行、blob alert 队列上限。大重构（ContentView 整树订阅拆分、手动 commit 异步）风险高，本次跳过。
- 1.5.7 (67) 蜂窝下载修复：全仓本无 Wi-Fi-only 约束（URLSession/WKDownload 默认允许蜂窝），失败源于慢网误杀——服务端下载 stall 看门狗自适应（首字节前 180 秒容服务器生成文件/蜂窝慢启动，已有字节后 90 秒无进展才中断，原固定 60 秒）；blob/data 读取截止 30 秒放宽到 120 秒（超时文案同步）；冷启动预连接去掉 expensive 路径禁止、蜂窝也做 SNI 预热（低数据模式仍尊重）；头像与更新检查的 URLSession 显式 allowsCellularAccess/allowsExpensiveNetworkAccess/allowsConstrainedNetworkAccess/waitsForConnectivity=true（更新检查改专用 session，30 秒 resource 超时封顶等待、头像 15 秒封顶，不会无限挂起）；服务端下载失败（stall/中断/网络错误）且系统给出 resumeData 时弹窗加「重新下载」走 resumeDownload(fromResumeData:) 断点续传并复用同一 adopt 上限/看门狗，确定性失败（超上限/HTTP 错误/并发忙碌）维持原提示。
- 1.5.7 (66) 流畅度修复：Workflow checked 持久化改 await 不堵主线程（encode+slim+写合并单次 IO 队列工作、slim 移出主线程，手动/发送前同步耐久不变）；草稿/书签共享解码缓存免 reload 全量解码、未变更免编码；共享空间导入进度拆独立观察对象只重绘 overlay；预热等选中页超时放弃本轮、键盘弹出停未用预热页（选中自动恢复）；WebView 按缓存容器实际尺寸建页（无缓存扣 chrome）；切冷账号逐出 teardown 延下一 runloop、登录刷新延后与探针一致；workflow 快照 JS 有界文本走读不物化全文、候选判空不 trim 全文；未送达守卫 tick 单次读 composer 复用、节流不读文本、hidden 过期清理；键盘折叠 opacity 瞬时切换不再逐帧合成、交互下拉收键盘恢复给短动画；冷启动规则预编译延后到首屏后、头像预解码 utility 并等首屏。
- 1.5.7 (65) 删除外观颜色与外观选择（浅色/深色/外观导入导出），深浅色只随系统主题切换并同步网页；排版密度保留，旧主题数据自动忽略。
- 1.5.7 (64) 合并重复功能：保留更完善的加密凭证（AES-GCM/FaceID/全账号导出导入），Cookie 工具的多格式导入（JSON 数组/Netscape cookies.txt/原始 Cookie 头，自动识别、预览、教程）吸收到加密凭证入口（当前账号）；删除设置页独立「Cookie 工具」区、明文 Cookie JSON 备份导出/导入 UI 与 CookieJSONBackup 层、对应 L10n 残留，底层 CookieImportParser/CookieImportService 解析与写入校验复用保留。
- 1.5.7 (63) 低风险收敛修复：头像浮层 SPA 重挂载重修真正生效（latch 置空 observer 后 rearm 改为重建 observer，限流吞掉的导航定时补一次）；共享空间 CRC 改复用 ZipArchive 实现删副本、文件名清洗补 bidi 控制字符剥离（与下载一致）；账号/工作组标签解析抽 TagParser 共用；fileSize 统一 Int64 防 2GB 截断；身份探测六份邮箱/手机号清洗收敛为一份共享片段插值（诊断脚本双份删除，walkJSON 改谓词参数、各探针 KEY_HINT/KEY_SKIP 口径不变）。
- 1.5.7 (62) 审计修复（未送达重发为主）：送达确认改强信号（失败标识优先于乐观回显、composer 清空+基线后新增 user 节点身份确认、文本 trim 相等/前缀匹配去 +300 长度窗、生成活动排除捕获时已运行状态、强信号须持续约 1.4 秒无失败标识才确认），虚拟列表/同文重发不再误判；新会话首发跳转会话页容忍一次 URL 重绑不丢确认；failed 后停 700ms 全 DOM 扫描、页面隐藏不扫描、打字期降频、活动检测 aria 粗筛；自动重试到期页面不可见时挂起、回可见执行，填充后等发送钮可用再点；二级 24 处 sheet 补不透明背景（全仓 37 处 sheet 全覆盖）；头像浮层 SPA 路由重挂载重修、坏图/小头像也加底、pageBackground 处理 HSL/RGB/OKLCH 分量格式变量；工具栏水平边距 12→15.5pt 与账号胶囊左缘对齐（原差约 3.5pt）；重试等待文案改「请稍候再重试」；captureSend 查 disabled、Enter 须发送钮可用且 composer 未清空不误报；通用页 CSS 收窄去 main-* 通配。
- 1.5.7 (61) 真机视频修复：底部账号栏与工具栏统一节奏（12pt 水平边距、48pt 行高、6pt 间距；工具栏 9 钮改等分 cell 全宽分布、cell 即命中区，账号胶囊 52→48pt/头像 44→40pt，iPhone 15 393pt 单行全显不截断）；键盘弹出状态栏抖动（键盘 transition 参数去 @Published 消除每帧三次失效、折叠槽内账号栏固定全高只动画外层裁剪，高度变化与键盘 duration/curve 同步单调）；设置页滚动重影（Form 强制不透明滚动/行背景）；Sheet 打开/关闭与聊天页重叠闪烁（呈现宿主由 0×0 background 改全屏 overlay 并移入外观修饰器内、所有工具栏/账号 Sheet 加不透明 presentationBackground）；头部头像 XOXO 浮层遮挡消息（浮动 header 加不透明页面色底、非全宽成胶囊、浮动头像上限 56pt）；切号瞬间账号栏叠影（胶囊宽度动画期间 clipShape 裁剪+名称淡入淡出，文字不再溢出压邻座）；通用页（muse.ai settings/general）文字截断重叠（窄视口作用域 CSS：flex 子项可收缩、长标签换行、控件限宽，离开设置路由自动移除）；消息未确认送达无重发（JS 捕获手动发送原文+同文基线计数，送达确认=同文计数增长或助手开始响应；失败标识/15 秒超时注入双语重新发送按钮，明确失败自动重试≤2 次、总重试≤3 次、5/15 秒退避+8 秒最小间隔，重发前最后一刻复查已送达绝不重发、草稿不覆盖、状态仅存当前文档并绑定会话 URL 切号/切会话隔离，工作流发送不接管）。
- 1.5.7 (60) 真机录屏修复：iOS 26 材质特效功能彻底删除（设置开关/持久化字段/环境键/L10n/样式文件全删，旧账号文件里的旧字段读取忽略、下次写入丢弃；界面保留 iOS 17–25 一直在用的普通材质外观）；首次进入/冷启动/切号落聊天消息框页（根因：A9 上次 URL 校验接受任意非根 muse.ai 路径，动态/空间页被记录并恢复——改为聊天路由白名单 /chat、/chat/<id>、/new，旧存的动态/空间 URL 读时清除，淘汰恢复同样过滤，切到停在动态/空间的活页面自动回聊天首页，登录/外链页不动）；冷启动骨架硬超时 8 秒→3.5 秒、settle 300ms→120ms（isLoading 会在首绘后因图片等子资源久不落下，旧上限正是录屏约 9 秒空白卡片），页面 finish 后身份/头像 DOM 探针延后 700ms 让页面先水合出图；账号栏胶囊去共享几何形变（与 scrollTo+标签宽度三动画同帧、LazyHStack 回收致叠影），改为每胶囊自有选中底色、快速切号不叠影；设置页导航栏改不透明+顶部边距（半透明栏下首行半遮、滚动文字重影）；工具栏改单行全显（36pt 定宽圆钮，手动续聊/在 Safari 打开移入工具菜单，iPhone 15 宽度下 9 钮全容纳、无横向滚动半截图标）。
- 1.5.7 (59) 深查修复（四路审计 P1×16+P2）：非 root path hatch_sess 不再永久阻塞首开（isSessionCookie 口径统一、非 root 精确回读删 pending 放行）；pending marker 改 per-account key 消除跨账号 RMW 竞态；legacy store 映射指向现存账号时拒绝迁移防串号删仓；群聊 cancelAll 批量标记再 pump、发送前 page-busy 栅栏等 idle、回复须 ≥3 次连续 idle+文本稳定、额度任一桶 >0 不判耗尽、关 sheet 停扫描激活；Workflow 旧回复须 assistantCount 增长才算新、根会话 wait 内持续绑定并持久化、超时收尾须 idle+稳定 ≥6s；规则列表 applyCached 不再 bump generation 致 fail-open（apply 安装前复查 flags）；切号 resign/pause 只留 BrowserWebView 一处、AutoApprove mutation 总预算 600 节点+interval 30s、HeaderAvatar 观察收窄+12s 窗口、池淘汰清 prewarmed 标记并停脚本；P2：SharedSpace manifest 只认根路径、colorHex 校验、storedFileName 穿越校验、sanitizedFileName 扩展名截断、PendingAccountOpen 未来时间戳下限、TaskProbe 只取前 400 字、低电量监听淘汰、登录探针超时收紧、群聊提交只清 draft 原文。
- 1.5.7 (58) 编译修复：57 版编译失败 5 处最小修复（ContentView 类型检查超时拆链、FeatureSystem NWParameters 正确 API、SharedSpace 遮蔽 self 等），功能口径与 57 一致。
- 1.5.7 (57) 审计修复：hatch_sess 非 root 路径口径统一、pending marker per-account、legacy store 映射指向现存账号拒绝迁移、群聊/Workflow 绑定与 idle 判定、规则列表 generation、AutoApprove/HeaderAvatar 预算等（细节见 59 条目对 57 项的引用）。
- 1.5.7 (56) 审计修复：共享空间索引/manifest 损坏进入 blocked/degraded 禁止覆盖；工作组/合并线程上限统一与全局淘汰防候选丢失；凭证导出/明文/复制前系统二次认证且密码下限提高；预热页预计窗口尺寸、身份探针轻检延后、首导航 Keychain 快路径、切号同步延后去重；群聊回复绑定计数防旧/截断误报成功；下载清理二次确认、drive-by 下载手势/配额、自动审批仅 Allow-once、媒体免提示收窄精确域、JS 弹窗带来源、.musecred 导入预览、骨架首帧武装不挡命中、预连接提前去 api 主机、预热 LRU 不自我强化、头像/草稿/书签保存失败报错与损坏防覆盖、Workflow 去重限节点、ShareExtension 纳入 CI 解析与输入限长等。
- 1.5.7 (55) 冷启动流畅稳定：App init 并行 DNS/TLS 预连接 muse.ai + api.muse.ai（NWConnection .tls，SNI 握手无 HTTP 请求/无 Cookie，utility 队列、4 秒硬超时、低电量跳过；暖系统 DNS 缓存与路由，不冒充 WKWebView 连接池，不做静态预取防旧资源）；首次打开先显静态骨架首屏（账号磁贴+占位条，无 shimmer 动画/零定时器/零解码），动态页后台加载、首 finish+300ms settle 后淡出，错误/拦截/回收/切号即撤、8 秒硬超时不卡死，工具栏与账号栏保持可用；预热池复核：次账号预热等选中页加载完成才启动（2.5 秒后起等、上限约 14.5 秒），不再固定 2.5 秒与冷启动首载抢 CPU/网络；启动入口审计：骨架在首个 WebView 创建前武装（首帧即静态首屏）、全账号登录态 cookie 扫描等首载完成再跑（上限约 12 秒），App init 同步账号恢复/辅助 store 异步加载/JS 注入时机（5 脚本实例缓存、documentStart 仅 IME+下载钩子）复核无首帧重活。

- 1.5.7 (54) 下载修复：子 frame 服务端附件（隐藏 iframe/表单 target 导出）放行走 WKDownload（每账号并发上限 4、512MB 上限、60 秒无进展 stall 中断），不再一律杀；blob 子 frame/非 https 主 frame 的 begin 被拒必弹窗（muse.ai 不受 3 秒节流、外部站节流防刷），chunk/end 未知 id 仍静默（begin 已报）；下载完成/失败/导出弹窗呈现重试 20×0.5 秒延长到 120×0.5 秒（60 秒）；stall watchdog 300 秒→60 秒并修进度打点（completed 恒 0 不再刷新 lastProgressAt，只认字节增长）；JS fetchBlob 加 AbortController 30 秒总时限（超时弹窗带重试）；拦截文案按因区分（子 frame 自动下载/弹窗下载/不支持 scheme/明文 http/blob frame/并发忙碌，双语），Cookie 文案只留真正 load-blocked。
- 1.5.7 (53) 补记：该版本为 52 清理版之后的递增发布，功能口径与相邻版本一致（多账号隔离、共享空间、工作流、群聊与下载），无新增入口；具体修复以 54/55/56 条目为准。
- 1.5.7 (52) 清理版（三路审计落地，低编译风险优先、不改语义）：删死代码 26 符号（CookieService/FeatureData/FeatureGroup/FeatureSystem/FeatureWeb/样式层/SharedSpace/WebViewStore/KeychainHelper）+ 密度指标与环境键（保留 Picker 与持久化字段）、RequestGovernor 统计链、ColdStartAccountBarView 头像参数分支、Feature 文件头过时集成注释、4 个死 L10n key、FeatureWeb 无用 import；重复合并（EvaluationRace、pruneCorruptArchives、appendUInt16/32、颜色选择器 UI、投喂守卫、manifest.json 常量、指纹/代理 Keychain service 常量、AccountLimits 常量，值不变）；冷启动优化（pending-open 消费提前到建 WebView 前、mergedThreads 延迟解码+raw 回退门控、groups/threads 整表解码快路径、WKUserScript 实例缓存、更新检查延迟 5 秒、代理 Keychain/proxyConfigurations 清理完成标记、SharedSpace/Workflow 加载降 utility 且目录 syscall 移出 init、头像预热去重、快照构造移 detached、PendingShare suite 缓存）。proxy 兼容清理保留。
- 1.5.7 (51) 审计修复：恢复 hardened 解包工作流（精确版本 1.5.7 (51)、56 文件清单、拒绝符号链接/穿越/垃圾条目、不执行 zip 内脚本）；无手势弹窗不劫持当前页（自动开窗关、弹窗仅链接点按或 muse/登录域）、主框架禁 data/javascript/blob 导航、下载仅用户手势/主框架、非 Web scheme 白名单（tel/mailto/sms/facetime）；Workflow 发送验证 30 秒有界+取消检查、页面绑定改 host+path 防重复发送、active run 不覆盖不丢弃、fillComposer 等待后复查 host；草稿/书签 persist 前 reload 合并、corrupt 归档保留上限、Cookie 超时与空区分且 session path 口径统一、SharedSpace 重复 ID 校验与导入/删除竞态复查；流畅度：阅读位置 scroll 不读布局、HeaderAvatar observer 缩范围+dirty flag、已知身份头像停探且预热页不探、WorkflowStore 异步加载、autoApprove 键盘只 pause/resume、TaskBoard idle 降频。
- 1.5.7 (50) 审计修复：WebView 回收死循环、CI 清单缩进与逐字比对校验、Cookie 迁移期望二次检查、自动提交捕获围栏、凭证 pending 清理入链复查、自动头像代次令牌；流畅度：Workflow 备份校验移后台、自动批准暂停真断开观察器、阅读位置定时器合并、登录状态限流刷新；另删死代码与重复 L10n 表等。

- 多账号隔离登录 `https://muse.ai`，底部账号栏切换并保留页面状态
- 账号新增/编辑/删除：名称、文字或图片头像、颜色、标签；账号列表支持搜索过滤、拖动排序、滑动编辑/删除
- 登录状态点：按 `hatch_sess` Cookie 判定已登录/未登录/未知
- 账号自动显示注册邮箱/手机号：登录后多路识别并显示（cookie/会话接口/设置页抓取/RSC 页面数据/IndexedDB 抽样，只存本机；邮箱实际显示在 Meta 账号页（*.meta.com 任意子域，含 auth.meta.com），打开该页自动深扫识别并记住该页路径，muse.ai 内未命中时还会用同账号隐藏页面优先加载记住的路径、再试 Meta 账号中心与 auth.meta.com 账号路径轮询深扫兜底（可见文本+页面源码，必要时自动打开账号入口）；编辑账号页可手动重新识别，仍失败可生成诊断报告复制发回定位），手动改过的名称优先且不被覆盖，清空名称恢复自动显示
- 账号数据文件持久化（Application Support/accounts.json），三代文件备份（accounts.json.bak、.bak.1、.bak.2，另含 list_prev/list_corrupt），损坏时从备份恢复并提示，不静默当首次运行
- 外链分流：Muse、登录认证域名与普通外链（弹窗/window.open）都留在应用内当前账号的 WebView 打开，不自动跳系统浏览器（避免丢每账号数据隔离）；同页跳到外部站点时顶部显示返回栏（后退/返回 Muse/在浏览器打开），只有用户点「在 Safari 打开」或点按 tel:/mailto: 等非网页链接才交给系统
- 深浅色跟随系统主题切换，同步到 muse.ai 页面（theme Cookie + DOM class），切换即时生效；无排版密度设置（68 审计清理：该设置无任何视图消费，已全链删除，旧持久化键忽略）
- 界面语言跟随系统/简体中文/English，原生文案即时切换（网页语言跟随系统）
- 加密凭证导入/导出 `.musecred`：PBKDF2-HMAC-SHA256（60 万次）+ AES-256-GCM；可导入旧版导出的文件（其中已移除功能的字段会被忽略），新导出不再写这些字段；导入永远追加新账号，登录状态恢复失败会明确提示
- 自动审批 L0/L1：关闭，或仅对当前账号自动点击权限审批卡片的允许类按钮（永不点击拒绝类）；更高档位因 iOS 后台限制不支持
- 检查更新：查 GitHub Releases，有新版在设置页提示并跳转下载页
- 任务面板（前台版）：设置中开启后，汇总已激活账号的待审核/进行中/空闲/未知状态与最近完成记录；后台不监测
- 工作组（合并会话基础版）：2 个以上账号组成工作组，统一对话列表从成员页面抓取并持久登记；失效对话可见并可恢复；支持显式手动续聊（填入目标输入框，不自动发送）
- 不包含额度用完自动切号或无感续聊（额度只读探针仅供群聊选号，见下）
- 后退、前进、刷新、在 Safari 打开、加载进度条、下拉刷新
- 下载到本机：https 附件（主 frame 与子 frame 均可，http 先升级 https）与页面生成的 blob/data 文件（https 主 frame，muse.ai 及外部站用户手势）都保存到应用沙盒 `Documents/Downloads`（「文件 → 我的 iPhone → Muse Launcher → Downloads」可见），下载完成弹窗可导出副本到其他位置、清理旧下载或直接关闭；https 下载上限 512MB（声明长度预检 + 流式超限取消）、每账号并发上限 4、首字节前 180 秒/已有字节后 90 秒无进展判定 stall 中断（蜂窝慢启动容忍，失败带 resumeData 可断点续传），blob/data 上限 32MB 且读取 120 秒超时；超限、被拦截与保存失败都会按因弹窗提示、不静默丢失
- 界面材质：工具栏单行全显圆钮（后退/前进/刷新/任务/工作流/空间/账号/工具/设置，手动续聊与在 Safari 打开在工具菜单内）、浮动账号栏（圆形头像在胶囊内居中，未选中只显示头像，选中展开为头像+邮箱名）、横幅与主要按钮普通材质；iOS 17 起全系统一致
- 账号头像自动取自该账号 muse.ai 页面里 Muse 回复旁的头像（页面加载/切账号时限频刷新，抓不到回退字母头像）；从相册选的自定义头像优先且不被自动覆盖，编辑账号页可恢复自动头像
- 仅支持 iPhone，最低 iOS 17.0

- 共享空间：本地文件/文本接力区，创建时显式绑定账号且绑定锁定（删除重建才能改）；只有绑定账号能查看、导入与投喂，绑定账号被删后空间转为只读恢复
- 空间文件：从「文件」/相册图片/相册视频/剪贴板文本导入（单文件 ≤256MB，后台复制带进度），支持预览、分享、重命名、删除、多选
- 投喂到绑定账号：单文件直投、多文件打包 ZIP（含 manifest 与接力说明），接力提示词复制到剪贴板；JS 构造 File 填入输入框附件（≤10MB），不自动发送；失败或超限时文件暂存到「文件 → 我的 iPhone → Muse Launcher → SharedSpaceFeed」供手动选取，也可分享或复制图片到剪贴板
- .musespace.zip 导入导出：导出整个空间；导入时重新选择绑定账号并重映射条目 ID，带条目数/大小/路径穿越等安全校验，失败整包回滚

- 多账号工作流：选参与账号与 Planner 账号并输入总任务，Planner 拆出子任务 DAG（确认/可编辑后执行），Worker 按依赖轮换派发、异号盲审（PASS/REWORK/REPLAN，重规划上限 3 次），能力熔断冷却 12 小时、毒丸节点隔离；每步超时停下给重试/跳过/终止/手动填写，汇总可复制分享，模板与运行历史可回看。执行期间须保持应用前台，切后台自动暂停；消息仅在用户显式启动后逐步发送，过程可见可取消

- 1.5.7 (49) 功能包（入口克制：工具栏只加一个「工具」菜单，其余在设置/群聊内；重功能默认关或按需加载，不常驻扫描/定时器）：
  - 桌面版网页开关（设置，默认关=移动版 Safari UA；切换刷新已打开页面）
  - 额度数据层（无独立界面）：页面只读探针仅当前账号、缓存 15 分钟内不重复扫、键盘弹出时不扫，读不到保留旧值；缓存供群聊未 @ 时按额度选号（无数据轮询）
  - 账号切换预热：按最近使用（7 天衰减）排序，在空闲活页面槽位预热最可能切换的账号，切换即开；切号后延迟复查（选中未变/前台/键盘空闲）才预热，低电量模式或单槽设备不预热
  - Cookie 多格式导入（设置→加密凭证，当前账号）：JSON 数组/Netscape cookies.txt/原始 Cookie 头导入（自动识别、预览、仅 muse.ai 域名、导入教程），走 CookieService 写入并读回校验，含会话 Cookie 时同步待恢复副本。1.5.7 (64) 起与加密凭证合并为同一入口，原独立「Cookie 工具」区与明文 JSON 备份导出删除（导出统一走加密 .musecred；明文 JSON 仍可经此入口导入）
  - 群聊调度（工作组详情右上气泡图标）：@成员/@all 解析，并行/审查/接力（A2A）三种模式，FIFO 队列可暂停/取消；未 @ 时按额度选号（无额度数据轮询），审查者同样按额度挑。执行走既有填入+发送+校验机制并等回复，输入框有草稿时不覆盖。受活页面上限（1–2 个）约束，步骤串行执行，避免第三个成员页面把正在流式回复的页面回收掉
  - 未登录提示：当前账号确知未登录且不在登录页时显示提示卡（前往登录/稍后再说，按账号本会话记住关闭；未知状态不闪现）
  - 最后对话 URL：每账号持久化最后 muse.ai 聊天路由（白名单仅 /chat、/chat/<id>、/new，动态/空间/设置等路径不记录、旧存值读时清除），冷启动/页面回收后回到该对话；删账号一并清除
  - 冷启动快照：账号列表快照（合并写、后台落盘）供快捷指令选号与头像预解码（选中账号+首屏上限、后台解码）；快照不含邮箱/手机号
  - 域名锁（设置，默认关）：开启后顶层跳转只允许 muse.ai 及子域（外部链接与第三方登录页会被拦，界面有说明）；追踪拦截默认开，只拦已知追踪域名的第三方子资源。两条内容规则按需编译（首次建页面时），不在启动时预编译
  - 阅读位置恢复：每对话滚动位置存页面 localStorage（按账号数据仓隔离，7 天过期），事件驱动保存/恢复，无常驻定时器
  - 本地草稿箱与书签（工具菜单，按账号隔离，sheet 按需构建）：草稿填入输入框不自动发送；书签可收藏当前页、一键跳回
  - 页内查找（工具菜单）：系统原生查找栏
  - 下载维持既有单一处理路径（附件/blob/data 到 Documents/Downloads），不双重处理
  - 快捷指令「打开账号」：从快照选号，打开应用并切到该账号（走正常切换路径）
  - 请求治理：头像下载与额度探针经令牌桶限流+有界并发（头像另有退避重试），不堆并发扫描
  - 删账号连带清理草稿、书签、额度缓存与最后对话 URL
  - 分享扩展（可选 overlay，默认不包含）：`project-share.yml` + `ShareExtension/` + 两个 entitlements 文件在源码包内，但默认 `project.yml` 不引用扩展，未签名构建零编译/签名风险。启用需能签 App Group（`group.com.misskey24.muselauncher`）的签名身份，用 `xcodegen generate --spec project-share.yml` 生成工程；分享的文本/链接经 App Group 暂存，打开应用后填入当前账号输入框（不自动发送），默认构建下该通道为空操作

额度用完自动切号续聊不在计划内。

## 云端编译

仓库包含 XcodeGen 配置和 GitHub Actions 工作流。把项目推送到 GitHub 的 `main` 分支后，工作流会自动运行；也可以在 GitHub 的 **Actions** 页面手动运行 **Build unsigned IPA**。推送 `v*` 标签不会触发构建。当前版本 `1.5.8 (69)`，Bundle ID `com.misskey24.muselauncher`，最低 iOS 17.0。

工作流会：

1. 先在 Linux 上跑 guard job。树内仍有源码 zip 时是解包前旧树：guard 把构建/发布 job **跳过**（`proceed=false`，整轮运行保持绿色，不再因 zip 与其他文件混合推送必红），旧源码不会构建/发布，等解包 workflow 提交新树后带 `expected_sha` 触发真正的构建。无 zip 时 guard 校验**文件集恰好等于 59 文件白名单**（跟踪文件、清单文件与 workflow 内硬编码清单三方一致，多一、少一、改名、含 `hidden/` 或符号链接都失败），直推 `main` 不能绕过清单；脚本执行位须在 git 里记为 `100755`；再跑结构化校验器 `Scripts/validate-swift-syntax.sh --structured .`（用 plist 解析器核对版本/Bundle ID/权限文案/文档类型、隐私清单类别与原因码的**确切配对**、双语 `InfoPlist.strings` 可解析且键集齐全、`Localization.swift` 全部键 zh/en 非空且格式符一致且被引用的键都有定义、图标 PNG 为 1024×1024 无 alpha、`project.yml`/`codemagic.yaml` 固定值、workflow action 全部钉死完整 commit SHA），不再靠 grep 子串蒙混（注释里提到键名、原因码配错类别都过不了）。解包触发的构建带 `expected_sha` 输入，guard 校验本次运行的提交恰好是解包刚推送的那个提交，`main` 在解包与触发之间被推进时直接失败、不会构建/发布别的树。推送 `v*` 标签不触发构建（只认 `main` 分支与手动触发），标签只能由 publish job 绑定本次构建提交创建/核对。
2. 发布构建只在 `macos-26` 上跑（工具链固定 Xcode 26.4 / iOS 26.4 SDK，`macos-15` 系列只有 Xcode 16、与固定工具链不符，已移除）。Xcode **固定选 26.4**（`/Applications/Xcode_26.4.app`，镜像上实际为 26.4.1 时接受 26.4.1，`xcode-select` 后校验版本与 iOS 26.4 SDK，不符直接失败），不选「最新」——镜像默认升到 Xcode 27 时仍选 26.4，26.4 被镜像移除时明确失败而不是悄悄换工具链发布；升级 Xcode 须同步改 `build.yml`、`codemagic.yaml`、`project.yml` 的 `xcodeVersion` 与本文。XcodeGen **固定 2.49.1**（官方 release zip 下载并校验 SHA-256，不用版本漂移的 `brew install xcodegen`），根据 `project.yml` 生成 `MuseLauncher.xcodeproj` 后，用校验器结构化核对生成工程（`--pbx`：隐私清单/资产目录/`en.lproj`/`zh-Hans.lproj` 目录资源（或 XcodeGen 由其派生的 `InfoPlist.strings` 变体组）确实在 Copy Bundle Resources、全部 Swift 文件在 Sources、`knownRegions` 恰为 en 与 zh-Hans（`postGenCommand` 生成后钉死）、固定设置值无误），再核对 `xcodebuild -showBuildSettings` 的**解析后**设置值（`--build-settings`），并先跑静态校验（结构化检查 + Swift 语法解析），然后以 Release 配置构建未签名应用，构建时注入 `SOURCE_COMMIT=<本次提交 SHA>`。`project.yml` 里每项都显式写 `buildPhase`（源码 `sources`，`Assets.xcassets`、`PrivacyInfo.xcprivacy`、`en.lproj`、`zh-Hans.lproj` 目录为 `resources`（目录资源方式，不逐文件列 `InfoPlist.strings`）），不靠 XcodeGen 按扩展名猜测、字符串不会平铺到包根目录互相覆盖。`macos-26-intel` 是独立的非阻塞编译检查 job（同样固定 Xcode 26.4 / XcodeGen 2.49.1，`continue-on-error`、超时 25 分钟）：只验证 Intel 主机也能编过，不产 artifact、不在 publish 的依赖里，它失败、超时或排不到 runner 都不挡发布、也不把整轮运行标红。并发只串行 publish job（不串行整轮运行），Intel 或 mac runner 排队不会堵住下一轮发布。
3. 校验 IPA（`Scripts/validate-swift-syntax.sh --ipa ... --expect-commit <SHA>`，构建、publish、Codemagic 共用同一实现）：恰好一个 `.app` 且顶层只有 `Payload`，版本 `1.5.8 (69)`、Bundle ID 不变、最低系统 17.0、仅 iPhone、图标名 `AppIcon` 且 `Assets.car` 已编译、文档类型 `.musecred` 声明完整、双语 `InfoPlist.strings` 在包内可解析且键集齐全、隐私清单三类原因码确切配对、可执行文件为 **thin arm64 Mach-O**（fat binary 直接拒绝）且 `LC_BUILD_VERSION` 最低系统 17.0/平台 iOS、无描述文件、无 zip 穿越/符号链接条目；包内 `Info.plist` 的 `MuseLauncherSourceCommit` 戳必须等于本次构建提交，同版本不同提交的旧 IPA 混不进来。publish 前对要发布的 artifact 再验一遍同样的深校验。
4. 打包为 `MuseLauncher-unsigned.ipa` 并生成 `MuseLauncher-unsigned.ipa.sha256` 校验文件，一起上传 Actions artifact `MuseLauncher-unsigned-ipa-macos-26-<完整提交SHA>`（保留 14 天）；同版本不同提交的手动构建靠 artifact 名、包内提交戳、sha256 三处区分，IPA 文件名本身保持稳定供 AltStore 使用。
5. 只有一个 publish job 发布 Release，且只取 `macos-26` 那份 IPA（来源确定，不竞态），只在 `main` 上发布（其他分支手动触发只构建不发布）。publish 前再验一遍文件集=59 清单与 `expected_sha`。`v1.5.8` 标签绑定本次构建的提交：新标签用该提交创建，已有标签指向别的提交时直接失败、不会覆盖别人的 Release；上传前紧贴着无条件再解析一次标签（标签不存在时也查）：发布途中标签被新建/移动/删除都会停下重跑，不会把 IPA 挂到别人新建的标签上；标签查询的非 404 API 错误直接失败，不当作「无标签」。上传进行中的最后几秒内移动标签只能由发布后校验发现（`gh` 无 compare-and-swap 上传），不能预防；同一提交重跑才覆盖同名 IPA。Release 同时上传 `.ipa.sha256`，发布说明写明构建提交与 IPA sha256（覆盖已有 Release 时说明一并更新绑定新提交），发布后还核对 GitHub 报告的 asset digest 与已验 IPA 的 sha256 一致。要让新提交接管 `v1.5.8`，先手动移动/删除标签。不创建名为 `latest` 的标签（应用内检查更新走 GitHub 的 latest-release 接口，会解析到 `v1.5.8`；Release 若被改成草稿/预发布，publish 会失败提醒手动处理）。各 job 都有超时上限，checkout 不留凭据（`persist-credentials: false`），只有解包 job 因要推送解包提交而保留凭据。

另有 Codemagic 工作流（`codemagic.yaml`，Xcode 固定 26.4 并校验实际版本与 iOS 26.4 SDK）可手动触发构建同一版本未签名 IPA，校验口径与 GitHub 一致且共用同一校验器：59 文件白名单、结构化校验、XcodeGen 2.49.1 固定版下载校验（HTTPS + SHA-256）、生成工程 `--pbx` 与解析后设置校验、注入当前提交戳、打包后 `--ipa --expect-commit` 深验；产物名为 `MuseLauncher-unsigned-<短提交SHA>.ipa` 并附 `.sha256`，同版本不同提交可区分；不发 GitHub Release。Codemagic 上树内仍有源码 zip 或 `hidden/` 时直接失败（手动触发不做跳过）。

### 源码 zip 打包与解包

源码包只从**工作树**按清单打包，不要用 `git archive HEAD`（那是旧提交）、不要从暂存区打包（可能是半暂存的混合状态）、不要裸 `zip -r .`（会带构建垃圾）。HEAD、暂存区、工作树三者不一致时（`MM`/`AM`/未跟踪/未暂存删除、HEAD 或暂存区文件集不等于 59 清单），打包脚本**默认明确报错并逐项列出差异、拒绝打包**，避免把半暂存混合状态或旧树推上去编错版本或被 guard 拦；确实要按工作树打包推给旧 `main` 解包时，显式加 `--allow-diverged-worktree` 表示知情。打包前还会跑结构化校验器，写出的 zip 会复验清单顺序、CRC、脚本执行位与包内 plist/隐私配对。输出路径若指定，文件名必须恰好是 `MuseLauncher-1.5.8-source.zip`，且只能在仓库根目录或仓库外（不能写进仓库子目录或覆盖清单文件）。

```bash
Scripts/package-source.sh --check                        # 只校验（含三方一致性门），不写 zip
Scripts/package-source.sh                                # 三方一致时生成 zip 并打印 sha256
Scripts/package-source.sh --allow-diverged-worktree      # 知情按工作树打包（zip 不等于 HEAD/暂存区）
```

清单是 `Scripts/source-manifest.txt`（59 个文件）；未跟踪且不在清单里的文件会让打包直接失败，避免静默漏包。体积上限：zip ≤16MiB、解压总计 ≤64MiB、单文件 ≤8MiB、条目 ≤512，打包与解包两侧一致。

把 `MuseLauncher-1.5.8-source.zip` 推到 `main` 只触发解包工作流——只改 zip 的推送被构建工作流的 `paths-ignore` 跳过，zip 与其他文件一起推时构建工作流的 guard job 跳过构建/发布（整轮绿色、不再必红），旧源码不会抢先构建/发布。解包工作流只在 `main` 上运行，会拒绝：版本不恰好是 `1.5.8 (69)` 的包（旧包降级、新包冒名都拒）、清单 59 文件缺一或多一、顶层白名单外条目、构建垃圾（`*.ipa`/`*.zip`/`*.xcodeproj`/`build/` 等）、超体积上限、含符号链接/硬链接/特殊文件、绝对或 `..` 路径、大小写折叠后重名、以及 `hidden/` 条目。zip 里的 workflow 文件只作 diff 展示、不会被采用（令牌不能改 workflow）；workflow 有改动时先直接推送 workflow，再推源码 zip。解包在提交前用内嵌的结构化校验核对 zip 树的 plist/隐私配对/双语 strings/项目固定值——**不会执行 zip 里自带的脚本**（写令牌 job 里执行未受信代码等于交出令牌），脚本执行位若 zip 里丢了会在提交前修复为 `755`。解包后触发构建会重试 3 次，仍失败时明确报出手动触发方式（含 `expected_sha`），不会静默留下未构建的解包提交。解包提交（同时删除 zip 与 `hidden/`，提交前校验暂存树恰好等于 59 文件清单）后才自动触发上面的构建，并把解包提交的 SHA 作为 `expected_sha` 传给构建 workflow 绑定校验；若期间 `main` 被别人推进，解包会明确失败而不是强推，也不会为过期提交触发构建。增删文件时须同步更新 `Scripts/source-manifest.txt`、解包 workflow、构建 guard 与 `codemagic.yaml` 四处清单（workflow 先直推）。内部日志工具 `hidden/` 已移出仓库并写入 `.gitignore`，构建与 Codemagic 都会在树内出现 `hidden/` 时直接失败。

本地有 Mac 时也可以手动构建：

```bash
brew install xcodegen        # 或下载官方 2.49.1 release zip
xcodegen --version           # 须为 2.49.1，与 CI 固定版一致（project.yml 有 minimumXcodeGenVersion）
xcodegen generate --spec project.yml
open MuseLauncher.xcodeproj  # 须用 Xcode 26.4 打开/构建，与 CI 一致
Scripts/validate-swift-syntax.sh   # 结构化校验 + Swift 语法解析（不等于真机构建/运行时测试）
Scripts/validate-swift-syntax.sh --structured .   # 只跑结构化校验（无需 swiftc）
```

**测试与并发口径**：MuseLauncherTests 单元测试 target（Tests/MuseLauncherTests/ 三个纯逻辑文件，59 文件清单内）由 GitHub macOS CI 在 Release 构建前以 xcodebuild test 运行（模拟器 destination 动态解析，失败即不产 IPA）；另有 #if DEBUG PureLogicSelfTests 与校验器 --selftest（Python 镜像 + JS node --check）。CI 门是结构化静态校验 + Swift 语法解析 + 单元测试 + Release 编译 + 生成工程/IPA 深验，**不证明 iOS 17 运行时行为**（并发时序等仍需真机验证）。严格并发设为 `targeted`（不是 `minimal`，也不是 `complete`）：`SWIFT_VERSION` 为 5.0，targeted 的发现只是警告、不会编不过；升到 `complete` 前须先有一轮警告清零的 CI 记录。手动本地构建不注入提交戳，包内 `MuseLauncherSourceCommit` 为空，与 CI 产物可区分。

**隐私原因码靠人工复核**：校验器只能核对类别与原因码的配对、并对已知 required-reason API 符号（UserDefaults、磁盘空间、文件时间戳、开机时间、活跃键盘）做静态绊线扫描，新符号出现会让 CI 失败提醒复核；它不能证明某个 API 的实际用途。新增此类 API 时须人工同步更新 `PrivacyInfo.xcprivacy`、校验器期望表与本文说明。

## 使用 AltStore 签名安装

GitHub Actions 产出的是**未签名 IPA**，不能直接安装，需要先用自己的 Apple ID 签名。

1. 按 AltStore 官方说明，在电脑上安装 AltServer，并在 iPhone 上安装 AltStore。
2. 确保 iPhone 与电脑位于同一 Wi-Fi，或按 AltStore 要求使用数据线连接。
3. 从 GitHub Releases 的 `v1.5.8` 版本下载 `MuseLauncher-unsigned.ipa` 到 iPhone（没有名为 `latest` 的标签，不要找 `latest` 下载）。
4. 打开 AltStore，进入 **My Apps**，点左上角 `+`，选择刚下载的 IPA。
5. 按提示输入 Apple ID 完成签名和安装。建议使用 AltStore 官方推荐的登录方式，不要把 Apple ID 密码发给任何人。
6. 首次打开如提示不受信任，按 iOS 提示到 **设置 → 通用 → VPN 与设备管理** 中信任开发者。

免费 Apple ID 签名的应用有效期为 **7 天**。AltStore 和 AltServer 正常工作、且手机与电脑能互通时，AltStore 可在到期前自动续签；也可以在 AltStore 的 **My Apps** 中手动刷新。免费账号同时可签名的自装应用数量有限，超过限制时需要先停用或删除其他自装应用。

## 说明

- Bundle ID：`com.misskey24.muselauncher`
- 版本：`1.5.8 (69)`，最低 iOS 17.0，仅 iPhone
- `.musecred` 已在系统登记为本应用的文档类型（导出类型 `com.misskey24.musecred`，conforms to `public.data`，扩展名 `musecred`；`CFBundleDocumentTypes` 角色 Viewer、处理级别 Owner），可从「文件」打开导入。相机/麦克风/相册读取/相册保存/Face ID 五项权限文案在 `Info.plist`（中文默认）并提供简体中文与英文本地化（`zh-Hans.lproj` / `en.lproj` 的 `InfoPlist.strings`，六键齐全（含 `CFBundleDisplayName` 与五项权限））；不声明定位/通讯录/通知/局域网等未用权限。包内含 `PrivacyInfo.xcprivacy`（不追踪、不收集数据；声明 UserDefaults `CA92.1`、文件时间戳 `C617.1`、磁盘空间 `E174.1` 三类 required-reason API，磁盘空间用于写入/导入前检查剩余容量是否足够（`E174.1`；`85F4.1` 是向用户展示磁盘空间，本应用不做此用途、未声明））
- 账号资料与设置保存在应用沙盒 `Application Support/accounts.json`（含备份文件），头像图片保存在 `Application Support/Avatars/`；网页登录数据由 WebKit 按账号隔离保存；待恢复的导入 Cookie 保存在系统钥匙串。旧版账号文件里已移除功能的字段在读取时忽略、下次写入时丢弃；旧版留下的轮换数据存储会在首次使用该账号时把 Cookie 迁回账号自身标识的存储并删除旧存储与映射（并清一次网络缓存），旧版钥匙串条目会在启动后清理。1.5.7 (48) 起不再有每账号代理功能：旧账号文件/凭证文件中的代理字段只作兼容忽略，旧代理密码与指纹密钥在启动后从钥匙串删除，数据仓上残留的代理配置在建页时清零。
- 有意取舍（复核后保留，非遗漏）：`SharedSpace.writeJSON` 与 `AccountStore.commit` 仍在主线程以 `ioQueue.sync` 等落盘完成——改异步须重做整条回滚链，小改风险大于收益；`headerAvatarRepairScript` 订阅 `__mlMutationHub` 不保存 handle、不 `disconnect()`，收益极低；场景 `.inactive` 时 `workflowStore.setForeground(false)` 会短暂暂停工作流，属保守行为（仅 `.background` 才做后台收敛、释放预热页）。外部 blob 与 WKDownload 的非 Muse 下载确认走同一串行队列（上限 4、60 秒未答自动拒绝并提示），确认等待期间占用外部下载并发额度。
- 本项目与 Meta / muse.ai 官方无关，请遵守目标服务条款。
