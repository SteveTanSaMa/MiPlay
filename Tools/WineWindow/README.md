# Wine 窗口与输入法

WineForge 0.6.0.9 在 macOS 27 的原生全屏会把游戏视图限制在摄像头安全区以内。匹配 MiPlay 注册包的游戏在刘海屏上使用整屏无边框窗口，并随前台状态隐藏或恢复菜单栏和 Dock。移动游戏窗口或调整显示器配置时，按目标显示器重新选择全屏模式。游戏仍请求全屏时，转回普通屏可恢复原生全屏。使用 `build_wineforge_driver.sh` 构建窗口驱动，脚本会核对原版驱动和配套 Unix 模块的指纹。[Apple 全屏安全区域](https://developer.apple.com/documentation/appkit/nsscreen/safeareainsets)

游戏窗口所属的 Wine 进程通过 Wine 的具名加载器启动，并采用对应游戏的名称和圆角应用图标。MiPlay 为窗口进程生成并本地签名应用包。包内使用游戏名称，有已缓存的游戏图标时一并加入。匹配实际 Windows 可执行文件的进程会在 AppKit 注册前进入该应用包，并从托管运行时加载 `ntdll.so`。应用包与运行时的原生加载器共享同一个文件节点，启动监督仍可识别游戏进程。缓存缺失时，程序坞使用游戏可执行文件的图标。窗口最小化时缺少缩略图的 Dock 项用同一应用图标显示。

WineForge 11.22 x86_64 使用对应发行版的原生加载器。在工作进程的完整 Windows 可执行文件路径匹配游戏时，加载器进入由 MiPlay 签名的 `GameWindow.app`，让 macOS 读取应用名与 `AppIcon.icns`。加载器通过现有图形部署日志在游戏退出后还原。`./Tools/WineWindow/build_wineforge_loader.sh` 会从固定的 WineForge 源码版本构建并核对架构和依赖，产物写入 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9`。[WineForge 0.6.0.9 源码](https://github.com/Alien4042x/WineForge/tree/0.6.0.9)

MiPlay 的 `GameAppRegistration` 模块负责后台助手与窗口应用包的注册。每次启动从兼容清单读取实际 Wine 版本的窗口策略、补丁路径和原版指纹。通过校验后，模块生成应用包和对应启动环境。新增游戏时沿用 `GameType` 的名称、可执行文件与图标规则。经兼容验证的 Wine 版本可以在清单中引用同一补丁文件。 [Wine 兼容清单](../../RuntimeAssets/wine-compatibility.json)

macOS 输入法补丁使窗口驱动的按键回调、布局映射和组合文本更新使用托管 `win32u.so` 支持的 Wine 11.0 接口。候选框优先使用 Windows 控件提供的组合文本位置或系统光标。未提供坐标的自绘输入框使用游戏窗口内最后一次点击的位置，否则使用窗口下方。已选候选词交给拥有该输入上下文的焦点控件。用苹果拼音验证了原生编辑框、自绘输入框和独立线程编辑控件。 [Wine 11.0 macOS 键盘驱动](https://github.com/wine-mirror/wine/blob/wine-11.0/dlls/winemac.drv/keyboard.c) · [Wine 候选框定位](https://gitlab.winehq.org/wine/wine/-/merge_requests/12074)

Wine 11.0 会抬高覆盖屏幕的前台窗口。macOS 27 上，抬高后的窗口会干扰调度中心。这个补丁保留普通窗口层级，使用 AppKit 的显示选项在游戏位于前台时隐藏菜单栏和 Dock。开启「显示器具有单独的空间」时，主屏和副屏适用相同的全屏规则。共用空间时，沿用只在游戏覆盖主显示器时隐藏的规则。独占屏幕捕获沿用 Wine 的屏蔽层级。

MiPlay 在每款游戏的独立 Wine prefix 内通过 `HKCU\Software\Wine\Mac Driver` 设置 `AllowImmovableWindows=n` 和 `CursorClippingLocksWindows=n`。这两个设置取消 Wine 对最大化窗口和鼠标限制期间的窗口移动限制，保留游戏本身的鼠标限制行为。

`first-presented-frame.patch` 在 DXMT 和 GPTK 共用的 `WineMetalLayer` 注册 Metal 的 `addPresentedHandler`。只有与 `MIPLAY_GUI_GAME_EXECUTABLE` 匹配的游戏进程、且 `presentedTime` 为有限正数时，才会向 `MIPLAY_FIRST_FRAME_PATH` 写入一次首帧通知。取得 drawable 或丢弃的帧不会触发通知，已有的通知文件不会被覆盖。该信号表示首张真正显示的画面，不能判断画面是否已经显示游戏 logo。

`memory-diagnostics.patch` 在同一 `WineMetalLayer` 取得 drawable 后，将匹配实际游戏可执行文件的进程交给 `miplay_memory.h` 采集内存诊断。只有设置 `MIPLAY_MEMORY_DIRECTORY` 时才启用；未设置时不启动采样。内存诊断独立于首帧通知，保留原有首帧网络恢复行为。构建脚本在首帧补丁之后应用内存补丁，并将 header 复制到 Wine 源码目录；不增加驱动导出或动态库依赖。

当前 MiPlay 会为新游戏会话显式传入 `MIPLAY_MEMORY_AUTOMATIC=1`，启用进程自身 allocator 的自动回收策略。驱动仍要求这个明确的环境开关：未设置或设置为 `0` 时只采样，手动 `relief` 命令仍可请求独立实验。自动回收不会清理系统缓存、其他进程或 Metal 游戏资源；呈现回调只记录帧统计，回收工作在后台队列执行。

自动决策随每 10 秒的内存采样执行。新会话先预热 60 秒，再要求首个观测 Metal layer 仍存活、最近 30 秒至少 30 帧且最近两秒的后台采样桶仍记录到呈现间隔。满足这些条件后，系统内存压力为 warning／critical，或 `phys_footprint` 相对预热后基线增长至少 1 GiB 且连续三个采样保持该增长，才会请求一次 64 MiB allocator relief。自动和手动请求共享单次在途状态与至少五分钟冷却；未观察到收益或证据不足时，自结果记录起分别退避 10／20／40／60 分钟。检测到帧退步，或 allocator 调用耗时超过 8 ms，会暂停本会话后续自动回收。是否有收益仍以保留的内存和前后帧记录为准，触发条件本身不代表已经有效释放内存。

补丁来自 [Alexander Theißen 的 Wine 提交](https://github.com/athei/wine/commit/9869bf8e4da40d863ab4a2acf9c53f8ecda78195)，在 [CrossOver Wine 11.0 源码快照](https://github.com/RRichardsDev/winecx/tree/686ba8b9978048a22087c77ade6a803b9a9515ce) 上构建。原版 `wine-crossover-11.0-1-signed` 的 `winemac.so` SHA-256 为 `61ab4fabe3beb557f87e806224dd3e84ead33a1c8b096b29e930cb7513e601e0`。构建使用该运行时的 `ntdll.so` 和 `win32u.so` 链接并核对导出符号及依赖库。Unix 调用表和 DXMT／D3DMetal 使用的 192 字节 `macdrv_functions` 表保持兼容。Wine 代码遵循 LGPL-2.1-or-later，许可证随二进制提供。

安装 Xcode 命令行工具、Bison 和 MinGW-w64 后，在项目目录运行 `./Tools/WineWindow/build_driver.sh`。脚本默认使用 MiPlay 数据目录中的原版 Wine。也可传入运行时目录以及可选的源码归档。构建结果写入 `RuntimeAssets/wine-window/wine-crossover-11.0-1-signed`。

`python3 Tools/WineWindow/test_first_frame.py` 从补丁提取同一份通知代码，验证进程筛选、丢弃帧、只通知一次、已有文件保护和失败重试。添加 `--real-presentation` 会短暂显示一个独立 Metal 测试窗口，验证实际呈现回调，不启动 Wine 或游戏，也不改变网络。

`python3 Tools/WineWindow/test_memory_metal.py` 运行独立 x86_64 Metal 小窗口，依次验证关闭监测、只读监测和显式 64 MiB allocator relief。三个进程均分配、逐页写入并释放 128 MiB malloc 内存，只有最后一个进程发布正式 relief 请求。测试沿用正式采样周期和前后 30 秒窗口，约需 100 秒；不启动 Wine 或游戏，不改变系统压力。冻结的 header／fixture、二进制哈希、逐帧 `presentedTime`、同步 hook 调用耗时、当前进程真实 `phys_footprint` 和实验结果保存在私有 `/tmp` 证据目录。该小型 clear 工作负载只能检查原生 hook 自身，不能证明真实游戏性能或没有卡顿。

添加 `--automatic-startup` 只运行 16 秒的自动模式启动契约：传入明确的自动开关，不分配额外 malloc 负载、不发布手动请求、不制造系统压力，验证原生 status／start 确认自动模式、持续采样且仍在 60 秒预热期，没有触发回收。它会冻结编译输入并记录哈希，但不触发 allocator，也不评价自动策略性能。完整触发、冷却、退避和暂停逻辑由 `test_memory.py` 的受控原生场景验证。

内存自动策略的验证构建冻结 header 为 `4c40ec9d567f…`，当时的 `winemac.so` SHA-256 为 `84eaea5bdbd0…`。35 个原生场景以普通和 ASan／UBSan 构建共通过 70 项，包含原有手动场景及自动触发、缺失证据、冷却、退避和暂停；首帧四个场景继续通过。驱动严格签名、原版导出与依赖路径校验全部通过，原签名 loader 仍为 `27e8af72b2ca…`。本轮只新增一次 16 秒真实 Metal 启动契约：880 个完成帧、零额外 malloc 负载，原生 status／start 明确声明自动模式，两次采样均为 enabled／warmup，且没有回收事件。该验证没有实际触发自动 allocator relief，不能说明新版自动策略在真实游戏中有收益或没有卡顿。


2026-11-21 原手动策略的历史验证使用冻结 header `305dc5b6b593…`，构建的 `winemac.so` 为 `14619a118ec8…`。代码签名严格验证、原版导出符号及依赖路径对比全部通过，没有新增导出或 framework。原生 18 个场景分别以普通构建和 ASan／UBSan 构建通过，共 36 项；`test_first_frame.py` 的四个首帧场景也全部通过。原有签名 loader 保留，SHA-256 仍为 `27e8af72b2ca…`；重新链接的 loader 仅 UUID 与随之变化的签名字节不同，已规范化比对确认代码和其他元数据一致。以下真实 Metal 结果属于该历史手动策略，不能作为新版自动策略或真实游戏性能的验证。

历史真实 Metal 验证分别运行 16／16／67 秒，每个场景都取得足够的有限正 `presentedTime`。显式实验使用与 Swift 一致的大写 UUID 会话目录和 `launch.json`，在第 32 秒运行实际 `Tools/GameMemory/diagnose.py --root <caseRoot> relief --session <小写 UUID>`；第 65 秒的实际 `report` 验证了仍运行的进程、启动时间和持有的锁，并读到了原生实验结果。64 MiB relief 实际返回 **0 B**、耗时 **1.909 ms**，前后 30 秒 `phys_footprint` 从 151,345,384 增至 151,619,840 B，结果为 `no_benefit`。前后帧窗口的 p95 均约 25 ms，max 均约 33.33 ms，没有超过 50／100 ms 的有效呈现间隔。当时的构建未启用自动回收；这些数据不证明自动回收会带来收益。

只读监测场景仍出现了约 **800 ms** 的有效呈现间隔，其中 44 个 drawable 回调的 `presentedTime` 为零，提交持续进行。该间隔的提交时间为 4.911–5.701 秒，与 malloc 分配负载的 5.016–5.058 秒重叠，未靠近日志采样点 0.045／10.054 秒；关闭监测的场景运行相同 malloc 负载时未出现该长尾。同步 hook 调用 p95／p99 约为 8／24 微秒，但这不能排除异步 allocator、文件日志或桌面呈现调度的影响，也不能将长尾归因于监测。该证据不支持“没有卡顿”或真实游戏性能的结论。


macOS 27 上用独立 Wine 环境验证了原版和补丁版的普通窗口与无边框全屏窗口。两种构建均创建窗口并正常退出，普通窗口层级均为 0。全屏窗口的大小和位置一致，窗口层级由 26 降至 0。实际游戏的调度中心跨桌面拖动仍需手动验证。
