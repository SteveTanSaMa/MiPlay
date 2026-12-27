# Wine 窗口与输入法

WineForge 0.6.0.9 在 macOS 27 的原生全屏会把游戏视图限制在摄像头安全区以内。匹配 MiPlay 注册包的游戏在刘海屏上使用整屏无边框窗口，并随前台状态隐藏或恢复菜单栏和 Dock。移动游戏窗口或调整显示器配置时，按目标显示器重新选择全屏模式。游戏仍请求全屏时，转回普通屏可恢复原生全屏。使用 `build_wineforge_driver.sh` 构建窗口驱动，脚本会核对原版驱动和配套 Unix 模块的指纹。[Apple 全屏安全区域](https://developer.apple.com/documentation/appkit/nsscreen/safeareainsets)

游戏窗口所属的 Wine 进程通过 Wine 的具名加载器启动，并采用对应游戏的名称和圆角应用图标。官方图标缓存可用时，MiPlay 会为窗口进程生成并本地签名一个应用包，将游戏名称和图标写入签名。匹配实际 Windows 可执行文件的进程会在 AppKit 注册前进入该应用包，并从托管运行时加载 `ntdll.so`。应用包与运行时的原生加载器共享同一个文件节点，启动监督仍可识别游戏进程。缓存缺失时，程序坞使用游戏可执行文件的图标。窗口最小化时缺少缩略图的 Dock 项用同一应用图标显示。

应用包的 `CFBundleVersion` 由图标内容和游戏名哈希得到。bundle 路径与标识在每次启动时保持不变，只有版本变化才能让 LaunchServices 和程序坞丢弃旧图标缓存。兼容清单的 `windowRegistration.providesGameIdentity` 标记窗口驱动是否读取 `MIPLAY_GUI_GAME_NAME` 与 `MIPLAY_GUI_GAME_ICON`；WineForge 驱动只从签名应用包取名称和图标，因此该值为 `false`，这些环境变量不会再被下发。

WineForge 11.22 x86_64 使用对应发行版的原生加载器。在工作进程的可执行文件路径匹配游戏时，加载器进入由 MiPlay 签名的 `GameWindow.app`，让 macOS 读取应用名与 `AppIcon.icns`。匹配同时接受 `MIPLAY_GUI_GAME_EXECUTABLE` 的 `Z:` Windows 形式和首进程实际收到的 Unix 形式；`.direct` 路由的首进程在 Wine server socket 和 `WINELOADERNOEXEC` 建立之前启动，因此 loader 只用「三者同 inode + argv[1] 匹配游戏」证明身份。加载器通过现有图形部署日志在游戏退出后还原。`./Tools/WineWindow/build_wineforge_loader.sh` 会从固定的 WineForge 源码版本构建并核对架构和依赖，产物写入 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9`。[WineForge 0.6.0.9 源码](https://github.com/Alien4042x/WineForge/tree/0.6.0.9)

MiPlay 的 `GameAppRegistration` 模块负责后台助手与窗口应用包的注册。每次启动从兼容清单读取实际 Wine 版本的窗口策略、补丁路径和原版指纹。通过校验后，模块生成应用包和对应启动环境。新增游戏时沿用 `GameType` 的名称、可执行文件与图标规则。经兼容验证的 Wine 版本可以在清单中引用同一补丁文件。 [Wine 兼容清单](../../RuntimeAssets/wine-compatibility.json)

macOS 输入法补丁使窗口驱动的按键回调、布局映射和组合文本更新使用托管 `win32u.so` 支持的 Wine 11.0 接口。候选框优先使用 Windows 控件提供的组合文本位置或系统光标。未提供坐标的自绘输入框使用游戏窗口内最后一次点击的位置，否则使用窗口下方。已选候选词交给拥有该输入上下文的焦点控件。用苹果拼音验证了原生编辑框、自绘输入框和独立线程编辑控件。 [Wine 11.0 macOS 键盘驱动](https://github.com/wine-mirror/wine/blob/wine-11.0/dlls/winemac.drv/keyboard.c) · [Wine 候选框定位](https://gitlab.winehq.org/wine/wine/-/merge_requests/12074)

`macos27-mission-control.patch`、`game-presentation.patch`、`macos-ime-*.patch` 和 `game-window-loader.patch` 属于 CrossOver 时代的窗口/品牌/IME/加载器补丁。运行时迁移到 WineForge 后它们不再参与构建，仅作为回退参考保留；当前唯一构建路径是 `build_wineforge_driver.sh` 与 `build_wineforge_loader.sh`。

`focus-reconcile.patch` 处理窗口层级和显示选项切换后 macOS 可能保持应用活跃、但短时间没有 key window 的窗口。Wine 只通过 `windowDidBecomeKey:` 感知焦点，key window 丢失会让键盘或鼠标捕获一直停在旧状态，直到用户切换一次应用。补丁只在签名游戏窗口进程、应用活跃且当前没有 key window 时，把最前面的游戏窗口重新设为 key，让 Wine 补发一次焦点；真正切换到别的应用会让 `NSApp.active` 为假，不会被抢回。该补丁只用于 WineForge 窗口驱动。

MiPlay 在每款游戏的独立 Wine prefix 内通过 `HKCU\Software\Wine\Mac Driver` 设置 `AllowImmovableWindows=n` 和 `CursorClippingLocksWindows=n`。这两个设置取消 Wine 对最大化窗口和鼠标限制期间的窗口移动限制，保留游戏本身的鼠标限制行为。

`wineforge-first-frame.patch` 在 DXMT 和 GPTK 共用的 `WineMetalLayer` 注册 Metal 的 `addPresentedHandler`。只有签名 `GameWindow.app` 的游戏窗口进程、且 `presentedTime` 为有限正数时，才会向 `MIPLAY_FIRST_FRAME_PATH` 写入一次首帧通知。取得 drawable 或丢弃的帧不会触发通知，已有的通知文件不会被覆盖。该信号表示首张真正显示的画面，不能判断画面是否已经显示游戏 logo。通用组件 `GameLaunchNetworkWindow` 按游戏启动配置控制原生网络辅助；默认收到通知后立即请求恢复联网（零延迟），延迟与最大断网时长均可配置。旧的 `first-presented-frame.patch` 依赖 CrossOver 的 `miplay_game_name`，已不再参与构建。

MiPlay 在 `LaunchCompatibilityEnvironment.additionalEnvironment` 中设置 `MIPLAY_HIDDEN_TITLEBAR`。WineForge 11.22 的 `wineforge-hidden-titlebar.patch` 在内容视图安装完成、Wine 更新窗口特征、首次显示和退出全屏时同步应用隐藏标题栏样式。窗口从无边框变为有标题栏时也会更新透明度和标题可见性，无需等到窗口取得焦点。原生全屏仍移除 FullSizeContentView。

窗口模式下红绿灯默认隐藏。游戏窗口获得焦点后，鼠标进入内容区左上角 88 × 36 点范围并停留 1.5 秒，才显示原生按钮。提前按下鼠标会取消等待。游戏捕获鼠标时，按住左 Command 或左 Control 可悬停并点击已显示的原生按钮。移出该区域或窗口失去焦点时收起按钮。鼠标直接移到其他应用时，已显示的按钮每 0.15 秒检查一次鼠标位置，收起后停止检查。进入原生全屏前恢复系统按钮。

Wine 会先处理鼠标事件，再交给 AppKit。补丁在向游戏投递左键按下前，用窗口视图树的 hitTest 检查实际命中的视图。命中关闭、最小化、缩放按钮或其子视图时交给 AppKit，Wine 不记录这次按下，因此不会向游戏发送孤立的松开事件。按钮的可用状态和关闭请求仍由 AppKit 和 Wine 管理。游戏捕获鼠标时沿用 Wine 的捕获逻辑。运行 `python3 Tools/WineWindow/test_hidden_titlebar.py` 可检查未聚焦窗口的样式，并模拟悬停、提前点击、按钮命中和移出窗口。

`memory-diagnostics.patch` 是 CrossOver 时代的版本，已由 `wineforge-memory-diagnostics.patch` 取代；后者在同一个 `WineMetalLayer` 取得 drawable 后调用 `miplay_memory_observe_drawable`。只有设置 `MIPLAY_MEMORY_DIRECTORY` 时才启用；未设置时不启动采样。内存诊断独立于首帧通知，保留原有首帧网络恢复行为。构建脚本在窗口补丁之后依次应用内存和首帧补丁，并将 header 复制到 Wine 源码目录；不增加驱动导出或动态库依赖。

当前 MiPlay 会为新游戏会话显式传入 `MIPLAY_MEMORY_AUTOMATIC=1`，启用进程自身 allocator 的自动回收策略。驱动仍要求这个明确的环境开关：未设置或设置为 `0` 时只采样，手动 `relief` 命令仍可请求独立实验。自动回收不会清理系统缓存、其他进程或 Metal 游戏资源；呈现回调只记录帧统计，回收工作在后台队列执行。

自动决策随每 10 秒的内存采样执行。新会话先预热 60 秒，再要求首个观测 Metal layer 仍存活、最近 30 秒至少 30 帧且最近两秒的后台采样桶仍记录到呈现间隔。满足这些条件后，系统内存压力为 warning／critical，或 `phys_footprint` 相对预热后基线增长至少 1 GiB 且连续三个采样保持该增长，才会请求一次 64 MiB allocator relief。自动和手动请求共享单次在途状态与至少五分钟冷却；未观察到收益或证据不足时，自结果记录起分别退避 10／20／40／60 分钟。检测到帧退步，或 allocator 调用耗时超过 8 ms，会暂停本会话后续自动回收。是否有收益仍以保留的内存和前后帧记录为准，触发条件本身不代表已经有效释放内存。

CrossOver 时代补丁来自 [Alexander Theißen 的 Wine 提交](https://github.com/athei/wine/commit/9869bf8e4da40d863ab4a2acf9c53f8ecda78195)，在 [CrossOver Wine 11.0 源码快照](https://github.com/RRichardsDev/winecx/tree/686ba8b9978048a22087c77ade6a803b9a9515ce) 上构建；对应二进制只作为回退参考保留，不参与 WineForge 路径。Wine 代码遵循 LGPL-2.1-or-later，许可证随二进制提供。

WineForge 的窗口驱动使用独立的 `wineforge-memory-diagnostics.patch` 和 `wineforge-first-frame.patch`：两者都不依赖 `miplay_game_name`，而是在 `WineMetalLayer nextDrawable` 之后分别调用自包含的 `miplay_memory_observe_drawable` 与 `miplay_observe_first_frame`。内存采样由 `MIPLAY_MEMORY_DIRECTORY` 决定，首帧通知由 `MIPLAY_FIRST_FRAME_PATH` 决定。`build_wineforge_driver.sh` 在窗口补丁之后依次应用这两个补丁并复制 `miplay_memory.h`；WineForge profile 的 `providesMemoryDiagnostics` 已置 true。

安装 Xcode 命令行工具、Bison 和 MinGW-w64 后，在项目目录运行 `./Tools/WineWindow/build_wineforge_driver.sh`。脚本默认使用 MiPlay 数据目录中的 WineForge 固定运行时。也可传入运行时目录以及可选的源码归档。构建结果写入 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9`。

`python3 Tools/WineWindow/test_first_frame.py` 从旧的 `first-presented-frame.patch` 提取通知代码，验证进程筛选、丢弃帧、只通知一次、已有文件保护和失败重试；WineForge 版本 (`wineforge-first-frame.patch`) 已在该构建与 `MIPLAY_FIRST_FRAME_PATH` 字符串检查中覆盖。添加 `--real-presentation` 会短暂显示一个独立 Metal 测试窗口，验证实际呈现回调，不启动 Wine 或游戏，也不改变网络。

`python3 Tools/WineWindow/test_memory_metal.py` 运行独立 x86_64 Metal 小窗口，依次验证关闭监测、只读监测和显式 64 MiB allocator relief。三个进程均分配、逐页写入并释放 128 MiB malloc 内存，只有最后一个进程发布正式 relief 请求。测试沿用正式采样周期和前后 30 秒窗口，约需 100 秒；不启动 Wine 或游戏，不改变系统压力。冻结的 header／fixture、二进制哈希、逐帧 `presentedTime`、同步 hook 调用耗时、当前进程真实 `phys_footprint` 和实验结果保存在私有 `/tmp` 证据目录。该小型 clear 工作负载只能检查原生 hook 自身，不能证明真实游戏性能或没有卡顿。

添加 `--automatic-startup` 只运行 16 秒的自动模式启动契约：传入明确的自动开关，不分配额外 malloc 负载、不发布手动请求、不制造系统压力，验证原生 status／start 确认自动模式、持续采样且仍在 60 秒预热期，没有触发回收。它会冻结编译输入并记录哈希，但不触发 allocator，也不评价自动策略性能。完整触发、冷却、退避和暂停逻辑由 `test_memory.py` 的受控原生场景验证。

内存自动策略的验证构建冻结 header 为 `4c40ec9d567f…`，当时的 `winemac.so` SHA-256 为 `84eaea5bdbd0…`。35 个原生场景以普通和 ASan／UBSan 构建共通过 70 项，包含原有手动场景及自动触发、缺失证据、冷却、退避和暂停；首帧四个场景继续通过。驱动严格签名、原版导出与依赖路径校验全部通过，原签名 loader 仍为 `27e8af72b2ca…`。本轮只新增一次 16 秒真实 Metal 启动契约：880 个完成帧、零额外 malloc 负载，原生 status／start 明确声明自动模式，两次采样均为 enabled／warmup，且没有回收事件。该验证没有实际触发自动 allocator relief，不能说明新版自动策略在真实游戏中有收益或没有卡顿。

本轮自动策略证据位于 `/private/tmp/miplay-memory-automatic-wcm6riqe`：`source/` 与 `build-inputs.json` 冻结构建输入，`wine-build.log` 和 `driver-verification.json` 保存产物校验，`contract/source/` 与 `contract/build.json` 冻结真实启动契约的编译输入和二进制哈希，`contract/summary.json` 保存启动契约结果。复现命令为 `python3 Tools/WineWindow/test_memory_metal.py --automatic-startup`。

2026-11-21 原手动策略的历史验证使用冻结 header `305dc5b6b593…`，构建的 `winemac.so` 为 `14619a118ec8…`。代码签名严格验证、原版导出符号及依赖路径对比全部通过，没有新增导出或 framework。原生 18 个场景分别以普通构建和 ASan／UBSan 构建通过，共 36 项；`test_first_frame.py` 的四个首帧场景也全部通过。原有签名 loader 保留，SHA-256 仍为 `27e8af72b2ca…`；重新链接的 loader 仅 UUID 与随之变化的签名字节不同，已规范化比对确认代码和其他元数据一致。以下真实 Metal 结果属于该历史手动策略，不能作为新版自动策略或真实游戏性能的验证。

历史真实 Metal 验证分别运行 16／16／67 秒，每个场景都取得足够的有限正 `presentedTime`。显式实验使用与 Swift 一致的大写 UUID 会话目录和 `launch.json`，在第 32 秒运行实际 `Tools/GameMemory/diagnose.py --root <caseRoot> relief --session <小写 UUID>`；第 65 秒的实际 `report` 验证了仍运行的进程、启动时间和持有的锁，并读到了原生实验结果。64 MiB relief 实际返回 **0 B**、耗时 **1.909 ms**，前后 30 秒 `phys_footprint` 从 151,345,384 增至 151,619,840 B，结果为 `no_benefit`。前后帧窗口的 p95 均约 25 ms，max 均约 33.33 ms，没有超过 50／100 ms 的有效呈现间隔。当时的构建未启用自动回收；这些数据不证明自动回收会带来收益。

只读监测场景仍出现了约 **800 ms** 的有效呈现间隔，其中 44 个 drawable 回调的 `presentedTime` 为零，提交持续进行。该间隔的提交时间为 4.911–5.701 秒，与 malloc 分配负载的 5.016–5.058 秒重叠，未靠近日志采样点 0.045／10.054 秒；关闭监测的场景运行相同 malloc 负载时未出现该长尾。同步 hook 调用 p95／p99 约为 8／24 微秒，但这不能排除异步 allocator、文件日志或桌面呈现调度的影响，也不能将长尾归因于监测。该证据不支持“没有卡顿”或真实游戏性能的结论。

本轮证据位于 `/private/tmp/miplay-memory-metal-3vwjswyw`：`summary.json` 保存各场景统计，`timing-analysis.json` 对照长尾、负载和原生日志时间，`driver-verification.json` 保存产物哈希及签名／导出／依赖校验，`relief/cli-report.txt` 保存真实 CLI 报告，`source/` 保存参与编译的冻结源码。

macOS 27 上用独立 Wine 环境验证了原版和补丁版的普通窗口与无边框全屏窗口。两种构建均创建窗口并正常退出，普通窗口层级均为 0。全屏窗口的大小和位置一致，窗口层级由 26 降至 0。实际游戏的调度中心跨桌面拖动仍需手动验证。

### 星布谷地公告

按 YAAGL 的 hyg 启动流程（c75ad3b），在 Wine 前缀最终关闭前，仅清除当前区服 SDK 的 WebView 渲染方式和渲染实验缓存。国服和 B 服使用 Software\\miHoYo\\星布谷地，国际服使用 Software\\miHoYo\\PetitPlanet。保留浏览器默认图形后端和窗口行为。

## ARM Wine 窗口

绝区零在 macOS 27 上退出时，AppKit 的菜单栏代理曾在后台线程调用 NSMenu.itemArray。arm_menu.h 只在目标游戏进程中检查 _agent_pushMenuBarItems 的方法签名。正常主线程调用直接执行，后台请求交给主运行循环。仅在收到 NSApplicationWillTerminateNotification 后停止后台更新，避免用户取消退出后菜单失效。私有方法缺失或签名不匹配时保留系统行为。运行 python3 Tools/WineWindow/test_arm_menu.py 验证后台投递、退出竞态和接口回退。排查时按 PID 对照 launch.log 与系统 AppKit 日志中的 Termination commencing 和 NSMenu.m 断言时间。

CrossOver Preview 使用签名的原始 wine.app。MiPlay 通过 MIPLAY_GUI_GAME_ICON_BUNDLE 指向本次游戏的 LaunchApps 应用包。窗口适配层在 AppKit 首次注册前核对进程参数、应用包标识和 AppIcon.icns，再用进程级 LaunchServices 注册指定图标来源和本地化名称。加载器的标识、可执行文件、签名与授权描述文件保持不变。私有接口不可用时保留原来的 AppKit 图标和名称处理。日志中的 MiPlay ARM icon registration 记录注册结果。运行 python3 Tools/WineWindow/test_arm_artwork.py 检查注册参数和回退路径。

macOS 27 上，普通全屏游戏窗口使用正常层级，完全隐藏菜单栏与程序坞，鼠标触边时保持隐藏。全屏前台禁用触发角，保留触控板手势、Command‑Tab 和强制退出。绝区零窗口左上角红色按钮在按钮内释放鼠标后走 Wine 正常退出流程。最小化前、切出或退出全屏后恢复系统显示。正常层级避免遮挡调度中心图标。原生全屏空间及已捕获显示器的屏蔽层级由系统和 Wine 管理。升级 macOS 或 Wine 后，应检查前后台切换、调度中心、程序坞、强制退出列表以及实际加载器的 codesign --verify --strict 结果。

运行 `Tools/WineWindow/build_arm_window.sh` 生成 ARM64 适配层。它通过 Mach-O 的 re-export 引用同一代 Wine 原版 winemac.so，只对启动参数匹配目标游戏的进程处理窗口和 Metal 回调。启动前核对驱动摘要和独立 prefix 标记，退出或异常恢复时还原。不要重签带 CrossArchitecture 权限的 Wine 启动器。

标准模式保留系统标题栏，沉浸模式在左上角停留 1.5 秒显示按钮。运行 `python3 Tools/WineWindow/test_arm_window.py` 检查标题栏、悬停、失焦、点击取消和全屏状态。首帧由实际 Metal 呈现时间触发，窗口存在、申请 drawable 或被丢弃的帧都不算首帧。

MetalSharp 16 的 kernelbase 会为 chrome_elf.dll 所在目录的子进程附加浏览器参数。原神专用的 metalsharp-zf-browser.patch 让 ZFGameBrowser.exe 保留原始参数。它和 ARM 触觉模块使用同一版源码及工具链构建，独立部署、恢复。检查 launch.zf_browser 和 launch.arm_window 事件以及 launch.log 中的 MiPlay ARM window 记录。是否解决登录后等待仍需在游戏中验证。
