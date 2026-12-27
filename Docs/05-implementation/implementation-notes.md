# MiPlay Implementation Notes

> Implementation Agent report for the frozen architecture contracts.
> Source: Architecture Design -> implementation traceability


## 2026-12-09 DLSS 帧生成检查

- 用户实机观察：绝区零内 DLSS 只有超分辨率，没有帧生成；FSR 帧生成可用。检查确认这不是部署补丁损坏。
- GPTK 的 `nvngx-on-metalfx.dll` 导出的是 NGX 通用 D3D11/D3D12 接口，但只承载超分辨率；二进制中没有 DLSSG/Frame Generation 相关实现。游戏目录里存在 NVIDIA 原生 `nvngx_dlssg.dll`、`sl.dlss_g.dll`，但 DLSS-G 需要 NVIDIA 光流/驱动路径，在当前 Wine/GPTK 环境不可用。
- DXMT 的 `nvngx.cpp` 同样只实现 `NVNGX_FEATURE_SUPERSAMPLING`，没有帧生成 Evaluate 路径；研究文档也已注明这一点。FSR 帧生成由游戏原生 `amd_fidelityfx_framegeneration_dx12.dll` 执行，不依赖 NGX，所以可用。
- “DLSS 兼容”设置只准备 vendor 扩展和超分接口，不包含 DLSS 帧生成。已修正设置页误导文案：不再让用户在绝区零中设置 DLSS 帧生成，改为提示使用 FSR 帧生成或 LSFG。
- 若要在绝区零获得帧生成，请使用游戏内 FSR Frame Generation，或在 MiPlay 中开启 LSFG；不要期待当前 DLSS 兼容开关提供 DLSS-G。

## 2026-12-09 Streamline NGX 签名兼容

- 进一步确认：绝区零的 DLSS 帧生成走 Streamline；`sl.common.dll` 内含 `File '%S' does not have the secondary NVIDIA signature` 校验。Apple 的 `nvngx-on-metalfx` 只有 Apple 签名，因此 Streamline 拒绝加载 NGX core。
- 游戏中 `Player.log` 启动时出现 `[streamline] error: Result::eErrorFeatureMissing`、`eErrorFeatureFailedToLoad`、`DLSS is not requested or failed to load`、`DLSSG is not requested or failed to load`；这是 Streamline 找不到可接受的 NGX core。
- Streamline 的加载器还会打印 `NGXCore not found next to the application`，说明它优先在游戏 exe 旁边找 `nvngx.dll`。MiPlay 原来只把 Apple shim 部署到 prefix system32，因此补 `nvngx.dll`/`_nvngx.dll` 到游戏目录，并扩展签名补丁同时接受系统目录和游戏目录的路径。
- 移植 Bridgeplay/NotProton 的 `ngx-signer-patch` 到 WineForge 11.22：patched `crypt32!CryptQueryObject` 与 `wintrust!WinVerifyTrust` 仅当 `NOTPROTON_NGX_SIGNER` 存在时，把对 `nvngx.dll`/`_nvngx.dll` 的校验重定向到游戏 exe 旁的 NVIDIA 签名模块（`sl.common.dll` 等）。
- 兼容清单新增 `crypt32`/`wintrust` 角色；`GraphicsRuntimeDeployment` 成对替换 runtime builtin，`GameLaunchSession` 在 GPTK vendor 扩展启动时向游戏目录注入 Apple `nvngx` shim，并设置 `NOTPROTON_NGX_SIGNER=1`。游戏退出后恢复/删除。
- 合成验证：`WinVerifyTrust` 探针对系统目录和游戏目录的 `nvngx.dll`，普通返回 `0x800b0100`，设置 `NOTPROTON_NGX_SIGNER=1` 后均返回 `0x00000000`。
- 当前待验证：用户最近一次实机（12:27）的 `launch.log` 没有出现 `notproton_ngx_signer`，说明当次运行没有加载 patched `crypt32/wintrust` 或没有进入重定向；已加 `wineNGXSignerApplied` 日志字段，需重新构建/彻底重启 MiPlay 后再测。
- 另：该次实机出现场景/人物纯黑但 UI 正常；先确认是否由 DLSS 选项/超分失败触发，修复 Streamline 后若仍黑，再单独隔离窗口 hidden title bar 与 DLSS 路径。
## 2026-12-09 游戏窗口 hidden title bar

- 参考 PlayCover 的 AKPlugin：游戏窗口在窗口化模式下使用 macOS hidden title bar，内容延伸到标题栏区域。
- WineForge 窗口驱动新增 `wineforge-hidden-titlebar.patch`：仅当进程环境含 `MIPLAY_HIDDEN_TITLEBAR` 且窗口有标题栏时，给窗口加 `NSWindowStyleMaskFullSizeContentView`，设置 `titlebarAppearsTransparent`、`NSWindowTitleHidden`，清空 toolbar/title，并启用 `movable`/`movableByWindowBackground`。WineWindow 的属性 setters 会在游戏或 AppKit 修改这些属性时重新维持样式；不依赖窗口获得焦点，也不轮询重建标题栏。补丁保留 `.closable` 和 AppKit 的标准关闭按钮 action，不拦截红绿灯鼠标事件。
- 只处理 titled（窗口化）窗口；全屏、无边框和弹出窗口保持原行为。`MIPLAY_HIDDEN_TITLEBAR=1` 由 `LaunchCompatibilityEnvironment.additionalEnvironment` 对所有游戏下发。
- 重新构建 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9/winemac.so`，SHA-256 为 `eea16bb0e26e552bd097cd12b701aad8b63bbe44b91e19599491cbe5b73b3e75`；脚本仍通过原版导出/依赖和严格签名校验。
- 2026-12-11：hidden title bar 从创建/焦点时重套改为在 WineWindow 的 style/title/toolbar/movable setters 中维持，不轮询、不拦截鼠标，也不更改 `.closable` 或 AppKit 关闭按钮 action。WineForge 11.22 驱动重新构建并通过导出、依赖和签名校验；SHA-256 为 `55c85a0467f4875ffb9ebff100a4a426b0700bb57b094f08b6408643744170ef`。11.20/11.21 的对应原版 runtime 未安装，构建前的 stock 校验失败，因此这两份可选驱动尚未更新。
- 2026-12-09 追加修复：全屏窗口虽然 styleMask 仍含 Titled，但不应应用 FullSizeContentView；否则游戏场景可能黑屏而 UI 叠加层正常。全屏保护仍保留。2026-12-11 重新向所有游戏下发 `MIPLAY_HIDDEN_TITLEBAR=1`；之前观察到的 ZZZ DLSS 场景黑屏尚未确认与窗口样式的因果，需在当前设置下复测。
- 仍需真实游戏窗口目视验证标题栏视觉、红绿灯位置和拖动行为；全屏切换无回归后即可作为默认外观。

## 2026-12-09 崩铁免密网络辅助

- 每次启动崩铁都会因为 `GameLaunchNetworkWindow` 的启动网络窗口弹出管理员密码；原神/绝区零/PetitPlanet 不走该窗口。
- 改为 YAAGL 同款方案：不再停用系统网络服务，而是由 helper 在 `/etc/hosts` 临时写入崩铁国服/国际服检查域名（`globaldp-prod-cn01.bhsr.com`、`globaldp-prod-os01.starrails.com`）到 `0.0.0.0`；首个有效呈现帧后立即移除，未收到首帧则最多保留 30 秒。只影响这两个域名，其他下载/同步/SSH 不受影响。
- 新增一次性安装的免密辅助：将签名的 `GameNetworkHelper` 安装到 `/Library/PrivilegedHelperTools/dev.miplay.GameNetworkHelper`（root:wheel 0755），并写入 `/etc/sudoers.d/dev.miplay.network`，规则仅放行当前用户执行该固定路径 helper。安装时通过一次 `osascript` 管理员授权完成，不保存密码。
- `GameLaunchNetworkWindow.begin` 优先用 `/usr/bin/sudo -n helper ...`；已安装且输出 `MIPLAY_OFFLINE_READY` 时直接使用，不再弹窗。未安装/校验失败/规则失效时回退原来的单次授权提示，行为不变。
- helper 的 hosts 模式采用原子重写并保留文件权限/所有权，启动时清理上次崩溃遗留的标记块；参数只接受两个已知崩铁域名。
- 设置页的崩铁详情新增「免密启动辅助」安装/重新安装入口；安装后按原 helper 的 SHA-256 与 root 所有权校验，App 更新后 helper 变化会显示未安装并可重装。
- 验证：原生 helper 28 项测试通过，包含双区域名同时屏蔽、首帧恢复、超时恢复、未知域名拒绝和遗留标记清理；Swift 侧域名策略/首帧路径/免密参数测试通过。
- 安全边界：sudoers 只放行当前用户执行该固定路径 helper（参数通配），helper 自身校验参数/路径；密码不进入 App 或配置。

## 2026-12-09 崩铁登录界面网络失败

- 现场：HSR 已正常进入登录界面，但游戏内反复报网络错误；`Player.log` 是 `Curl error 7: Failed to connect to 127.0.0.1 port 7892: Connection refused`。
- 根因：MiPlay 从 Xcode/开发 shell 继承了 `HTTP_PROXY` / `HTTPS_PROXY` 等变量，值为已停止的本地代理 `127.0.0.1:7892`；Wine 和游戏 libcurl 原样继承，导致登录请求全部打到不存在的代理。macOS 系统代理实际是关闭的。
- 修复：`ProcessManager.filteredChildEnvironment` 清除继承的 HTTP/HTTPS/ALL/NO/SOCKS 代理键；`GameLauncher` 将代理键纳入 controlled runtime keys，清除 LaunchServices 叠加回父进程的代理；调用方显式传入的代理仍可通过 allowlist 保留。
- 回归：新增代理污染场景，验证 direct spawn 与 GameLauncher 两条路径都会把继承的 `127.0.0.1:7892` 清除；定向测试通过。正在运行的游戏需要重启才能使用新环境。

## 2026-12-08 兼容 DLL 替换默认恢复开启

- 用户确认：早期版本默认启用「启动时替换兼容 DLL」，因为当时使用 YAAGL 修改过的 CrossOver Wine，不需要社区 DLL；后续因该 Wine 自带兼容性修改而关闭了默认替换。
- 当前固定 WineForge 11.22 没有 YAAGL 的兼容性修改；原神 7.2、绝区零 3.4、PetitPlanet 均需在启动时用社区早期版 `mhypbase.dll` 替换官方 DLL 才能避开反作弊/驱动错误。用户已在这三款游戏中实机启动成功。
- 恢复 `PerGameSettings.compatibilityDLLReplacementEnabled` 默认开启（包括旧 JSON 缺省值），导入兼容 DLL 时自动开启该游戏的开关；没有导入 DLL 时不发生替换，仍按原方式启动。界面说明同步更新。
- 保留导入/移除、官方文件备份、退出恢复和独占锁逻辑。新增持久化默认值回归断言。
- 这也修正了此前把原神失败归因于云端参数/WineForge 版本的判断：云端参数仍保留，但真正让三款游戏跑起来的是兼容 DLL 替换。

## 2026-12-08 绝区零 GPTK 组件被 Finder 元数据判坏

- 现象：绝区零启动失败，`AppData.lastLaunchFailure` 为「图形组件无效：组件清单或文件校验不一致，请重新导入」，`lastLaunchRecoveryKind=graphicsComponents`；启动在图形组件校验阶段终止，尚未进入游戏进程。
- 根因：GPTK 组件目录（及其 `wine/` 子目录）被 Finder 写入 `.DS_Store`。`GraphicsComponentStore.inventory` 原先会递归收录目录内所有普通文件，`.DS_Store` 出现在清单之外，导致 manifest 哈希不一致。实测同一目录删除元数据后旧逻辑可恢复；Finder 打开目录后会再次写入，因此不能靠一次性删除解决。
- 修复：`inventory` 显式忽略 `.DS_Store`（组件清单与框架 inventory 共用同一逻辑）。用户手动导入的组件无需重新导入。
- 验证：新增 `testGraphicsStoreIgnoresFinderMetadataInInstalledComponent`；对现场 GPTK 组件（含重新生成的 `.DS_Store`）用生产 store 代码重新校验，返回 `VALID GPTK / D3DMetal 4.0b3`。构建通过，相关测试通过。
- 注意：已在运行的旧二进制不会自动获得此修复；需要重新构建/启动 MiPlay。

## 2026-12-08 原神 7.2.0 WDFLDR 启动失败与 Steam 存根云端参数

- 现场：原神 7.2.0 启动后约 2 秒退出，退出码 5；`launch.log` 为 `err:module:import_dll Library WDFLDR.SYS ... HoYoKProtect.sys` → `ZwLoadDriver ... c0000142` → `initDriver Failed: Error [4,1114,0]`，`AppData.lastLaunchFailure` 与 `driverError.log` 一致。预检、WineForge 11.22、DXMT 和 Steam 存根 staging 均正常，失败发生在反作弊驱动加载。
- 隔离验证：以 APFS 克隆的原神 prefix 和真实游戏目录，分别用 WineForge 11.22 与 CrossOver 26.3 的 Wine 11.0 启动。WineForge 下 Steam 存根仍加载 HoYoKProtect 并失败；同一 prefix 改用 CrossOver Wine 11.0 可启动到游戏进程；在 WineForge 下把原神云端参数 `-platform_type CLOUD_THIRD_PARTY_PC -is_cloud 1` 经 Steam 存根转发给 `YuanShen.exe`，也不再出现 WDFLDR 错误（图形阶段因隔离 runtime 未部署 DXMT 而失败，符合预期）。证明这是 WineForge 11.22 的驱动加载差异，不是游戏文件或 prefix 授权问题。
- 修复：`LaunchCompatibilityEnvironment.launchInvocation` 的 `.steamStub` 路径现在把 `directLaunchArguments` 追加到游戏 exe 参数之后再交给存根。原神因此获得云端参数；绝区零的该参数为空，调用保持不变。更新 `WineSchedulerTests` 的原神调用断言。
- 验证：Debug arm64 构建通过；针对性的原神启动调用测试通过。没有改动 WineForge 运行时或游戏文件；隔离测试的 prefix 和 Wine 进程均已清理，未操作正在运行的 MiPlay/游戏。
- **后续修正（2026-12-08 晚）**：云端参数并不足以让实际 DXMT 路径绕过 WDFLDR；用户在三款 WineForge 游戏中用社区兼容 `mhypbase.dll` 替换后成功启动。云端参数保留，但本节的“修复”结论以兼容 DLL 替换为准。

## 2026-12-07 窗口身份验证、图标缓存失效与 WineForge 焦点对齐

- 诊断：窗口/全屏优化按 Wine 版本分叉。CrossOver 驱动含游戏名/图标 branding、首帧与内存诊断；WineForge 驱动只有无边框补丁，`MIPLAY_GUI_GAME_NAME`/`MIPLAY_GUI_GAME_ICON` 从未被读取，最小化 Dock 缩略图和图标圆角处理也只在 CrossOver。无边框整屏同样只在 WineForge 且要求刘海屏；CrossOver 仍走原生全屏 Space。清单新增 `windowRegistration.providesGameIdentity`（WineForge 为 `false`），Swift 只在驱动支持时下发名称/图标，避免死配置。
- 图标身份：`prepareAppBundle` 与 `prepareGameWindowBundle` 的 `CFBundleVersion`/`CFBundleShortVersionString` 改为图标内容 + 游戏名的 SHA-256 派生值（`GameIconAssets.bundleVersion`）。bundle 路径与标识稳定，版本变化才能让 LaunchServices/程序坞丢弃旧图标。图标分成两份：主界面继续用 `display.icon` 原始方图（`GameIcons/<GameType>.icns`）；游戏 `.app`（Dock/Finder）另取官方 `display.shortcut`（多尺寸 ICO，256×256，回退 `display.icon`）完整放进 macOS 标准圆角网格（1024 画布、824 内容、R=185，不再额外放大），缓存到 `GameIcons/Dock/v2/<GameType>.icns`。`GameAppRegistration` 的 bundle 图标改用 `dockResolvedURL`，`LibraryViewModel` 仍用 `resolvedURL`。
- 运行时验证：新增 `ApplicationLauncher.gameWindowIdentity(for:)`（按 `dev.miplay.game.<Game>.window` 查询运行中的应用）与 `GameLaunchSession.startWindowIdentityProbe`。游戏进程启动后最多轮询 30 秒记录 `launch.game_window_identity`（命中带 bundle/pid/active，超时记录缺失），不改变启动结果；新增日志字段白名单。用于确认 loader 是否真的让 Wine 进程进入了签名 `GameWindow.app`。
- WineForge 焦点对齐：新增 `Tools/WineWindow/focus-reconcile.patch`（CrossOver 与 WineForge 共用），在 `windowDidResignKey` 和 `applicationDidBecomeActive` 后，仅当签名游戏窗口进程活跃且当前没有 key window 时，把最前面的游戏窗口重新设为 key，让 Wine 补发焦点；真正切到别的应用时 `NSApp.active` 为假，不会被抢回。`build_wineforge_driver.sh` 在无边框补丁之后、`build_driver.sh` 在既有补丁之后应用该补丁。
- 构建与验证：用官方 WineForge 0.6.0.9 DMG 还原原版 runtime（`ntdll.so`/`win32u.so`/`wine`/`winemac.so` 哈希与清单一致），按带补丁流程重建 `winemac.so`（438592 → 438608 字节，SHA-256 `4c7dcd6e…` → `c9896f19…`），导出/依赖校验通过。Swift Debug arm64 构建通过；636 项测试 1 项失败，失败项为既有 WIP 的 `testPerGameDLLSelectionKeepsOfficialPreflightAndRestoresAfterRemoval`（`PreLaunchValidator` + `GameLaunchDLLReplacement`，与本次改动无关），新增和调整的窗口身份与图标版本测试全部通过。
- 待办与实机：CrossOver 驱动尚未应用同一焦点对齐；无边框仅刘海屏生效；CrossOver 尚无边框；焦点对齐必须在真实游戏中复测后再判断收益。

## 2026-12-02 绝区零 3.4 语音分包缺失导致无法启动与修复

- 用户完成 3.4.0 更新后无法启动，完整性检查报告 58 个 Cn 语音 pck 缺失，修复又报“本地与官方清单不匹配”。检查发现 3.4.0 官方分支把每个语音包拆成独立音频分类（matching_field 为 zh-cn-10100、zh-cn-10101 等，共 58 个），而 SophonMetadataClient 只选择 matching_field 恰好等于 zh-cn 的分类，漏掉了这些分包。
- 由此产生的连锁反应：更新清单只包含汇总的 Audio_Chinese_pkg_version，不包含各 pck；差分删除清单把旧 pck 当作已移除而删除；完成后 Audio_Chinese_pkg_version 仍列出这些文件，完整性检查判定缺失；修复时官方清单也被同样的过滤漏掉，所以无法下载缺失文件。
- 修复方式是仅对 CATEGORY_TYPE_AUDIO 接受“语言代码 + 数值后缀”的分类；仍排除 en-us-10100、zh-cn-extra 等非当前语言或非数值字段。资源类型分类和完整清单语义保持不变。
- 已用修复后的构建对真实安装执行一次修复：58 个文件、2,615,345,086 字节下载完成；随后完整性校验 13,636/13,636 文件通过，0 缺失、0 损坏，新增文件按需重新计算 2.6 GB。修复耗时约 23 分钟，主要受官方 CDN 下载速度限制（约 1.8 MB/s），不是本地校验开销。
- 新增音频子分类归属回归测试，覆盖 zh-cn、zh-cn-10100、en-us-10100、zh-cn-extra 和空后缀；构建与相关 Sophon 更新/修复测试通过。真实修复未改动其他游戏或配置。

## 2026-12-02 分批安装性能：逐文件全量落盘与重复校验

- 用户实测 3.3.0→3.4.0 共 1461 个操作、目标内容约 5.8 GB，分批安装阶段约 33 分钟只完成 348 个文件后仍然很慢；官方启动器同版本通常 6–7 分钟。对运行中的 MiPlay 进程采样 3 秒，更新线程约七成样本停在 TaskScheduler.phase → commit → PersistenceStore.updateAppData → JSONEncoder 编码、写盘和回读校验，而不是文件内容处理。
- 旧进度文本包含“已安装 x/y 个文件”，文件号一变就被视为阶段变化，于是每个文件都写一次完整 AppData（当时约 7.4 MB，其中游戏书签约 4 MB），并附加编码后解码、JSON 合法性检查、备份复制和写后读回校验。官方启动器按批次更新进度，不会逐文件重写应用状态。
- 现在同一阶段的数字计数不再触发落盘：游戏安装/更新进度最多每 5 秒或阶段语义变化时落盘一次；进度 tick 跳过写后读回、JSON 合法性和备份复制，阶段变化与终态仍完整校验。终态任务历史只保留最近 500 条，减少持续增长的状态体积。
- 提交单个文件时原本会对暂存新文件和旧文件各重复做多次全量 MD5：安装循环校验一次、提交前再校验一次、旧文件移入备份前再校验一次，差分还会在应用前后各读一次旧源。现在循环内把已校验文件的元数据戳传入提交，重命名只改变 ctime，因此用忽略 ctime 的内容戳即可证明内容未变；差分应用后也以旧源元数据比对替代第二次全量读取。运行时释放不再需要的旧源不再对其重新计算 MD5。
- 缓存清理和旧源释放原先每个文件都对已完成操作做一次线性扫描，其中待处理对象查找还退化为 O(n²)。现在每 8 个文件执行一次清理，待处理差分对象先建立索引；崩溃恢复的独立提交仍立即持久化日志。
- 提交热路径不再为每个文件写两次 journal：循环内保留提交前的写入意图，完成记录由下一个文件的写前日志带出；若在此窗口内崩溃，恢复逻辑会依据 activeIndex 核对已发布目标并补齐计数。恢复入口仍会立即保存完成记录。
- 定向回归：7 项分批安装/恢复/空间压力、6 项调度持久化与新增收据复用测试全部通过；全量测试结果见构建输出。真实 3.4.0 更新需在停止旧构建、改用本次构建后续装后复测实际耗时。

## 2026-12-02 绝区零更新扫描与完整性校验提速

- 现场日志显示绝区零 3.3.0→3.4.0 的正式更新任务在 16 分钟内只产生扫描进度 tick，随后被用户暂停；同一目录的完整性校验已有 12,964/12,971 个文件命中收据，只有 7 个文件状态不一致。更新前的预扫描仍是单线程逐文件读取，并且每个“已检查 x/y 个文件”的计数变化都会触发一次全量 AppData 落盘（写后再读校验），因此界面进度长时间停在同一阶段。
- 更新后的最终校验原本重新对全部 12,892 个目标文件和约 91 GB 内容做 MD5，进度只按每 50 个文件推进；这是“进度最后卡住”的主要来源之一。手动完整性检查还会强制 forceFullScan，即使没有变化也重读全量文件。
- InstalledPackageIntegrityVerifier 新增只读的已安装证据：读取当前 config.ini、全部 *_pkg_version 及上次成功收据，用 lstat 元数据确认文件未变，并据此复用已安装清单 MD5。更新预扫描、差分源选择、最终校验和更新收据播种共用该证据；只有真正新增、损坏或元数据变化的文件才读取内容。
- 更新预扫描改为按卷共享读取窗口的并行扫描；最终校验优先使用安装时记录的元数据戳，其次使用已安装收据，最后才回退 MD5。更新完成后以本次实际验证过的文件戳播种新版本收据，避免下次启动或手动校验再次全量读取。
- 手动完整性检查不再强制全扫，仍以“清单摘要 + 文件元数据”绑定收据；文件元数据变化时照常重新计算。
- 进度落盘节流改为忽略描述中的数字计数：同一阶段内每 1 秒最多落盘一次，阶段语义变化仍立即落盘；task.phase 日志新增 phaseDescription，后续可直接看到扫描/校验阶段文本。
- 定向回归：新增更新预扫描复用收据（文件设为不可读仍成功）、播种收据后完整性校验 0 哈希 3 命中；另运行 9 项 Sophon 更新/校验与 6 项调度/完整性回归，全部通过。Debug arm64 构建成功。真实 3.3.0→3.4.0 更新仍需在用户环境重试确认下载、安装与提交耗时；本轮未改动真实游戏文件。

## 2026-11-19 按游戏复用启动兼容 DLL

- 三款游戏的「游戏详情」均提供「兼容 DLL」导入／移除入口，只接受用户提供的 x64 `mhypbase.dll`。各游戏独立选择，导入副本按 SHA-256 保存在 `GameCompatibility/<game>/imports`，不随应用分发 DLL。
- 启动先恢复上次未完成的替换，再执行官方文件完整性校验。校验通过后按当前 `pkg_version` 的大小和 MD5 确认原文件，创建按内容哈希区分的官方备份，保存恢复记录，最后原子替换。游戏更新后重新绑定当前官方文件，无需硬编码游戏版本。
- 替换期间持有安装目录的独占锁。正常退出、启动失败和取消后，先确认游戏 Wine 环境已停止，再恢复官方 DLL。异常中断的记录可在恢复会话或下次启动时继续处理；移除或更换导入选择不会删除待恢复记录及官方备份。
- 恢复记录按游戏和安装目录分别保存，不覆盖无法识别的文件。旧绝区零 3.3.0 配置在已知哈希匹配时自动迁移，其余游戏需分别导入。设置说明沿用延迟悬停提示，新增文本覆盖中英日韩法。
- 13 项定向回归通过，包含三游戏在外置 exFAT 临时目录中的校验／替换／恢复、旧配置迁移、跨版本备份和六种启动退出／取消／失败场景。真实 DLL 仅复制到临时夹具，Wine 使用本地测试脚本；未启动真实游戏，外置盘测试目录已清理。
- 最终 Debug arm64 构建及全量测试通过，508 项中 493 项通过、15 项按环境条件跳过、0 失败；日志 `/tmp/miplay-reusable-dll-full.log`。未配置兼容 DLL 的普通启动和退出路径也通过既有回归。

## 2026-11-14 原神退出死锁与绝区零 MSYNC 启动失败

- 用户确认原神全屏窗口已可跨桌面拖动。现场保留的原神进程在 `output_log.txt` 中已执行 `QuitApplication`、`OnApplicationQuit` 与 shutdown，游戏窗口已消失，但 Windows 主线程仍等待；后台 helper 正在正常等待仍存活的游戏进程。
- 此现象与 Wine Bug 59178 的退出线程池死锁吻合。回移上游 [e0e8166](https://github.com/wine-mirror/wine/commit/e0e8166da602c823b5039933de8a907461d09be2)：进入 DLL shutdown 后，不再等待已被结束的线程池回调。随包资源、固定源码构建方法、ABI 检查和隔离探针见 [Tools/WineExit](../../Tools/WineExit/README.md)。不依赖游戏窗口数量判断退出。
- 补丁只在原版 PE `ntdll.dll` 和 Unix `ntdll.so` 哈希同时匹配当前固定 Wine 版本时部署到独立 runtime，纳入现有备份／恢复事务；不覆盖 prefix 的 ntdll，也不替换 Unix ntdll。启动日志新增 `wineExitModuleApplied`。已核对全部 1463 项导出与 516 项系统调用桩。
- 独立 runtime／prefix 的合成程序稳定复现原版 DLL detach 永久等待；补丁版完成清理并退出。普通线程池等待、wineboot、cmd 与恢复原版后的启动均通过。此验证不替代真实游戏下一轮退出测试。
- 绝区零连续重试失败，最新日志为 `msync_init Failed bootstrap_look_up ... msync`。之前在 prefix drain 和图形部署之后执行 WebView 注册表命令，会重新拉起不带 `WINEMSYNC` 的 utility server；游戏随后启用 MSYNC 并复用该 server，初始化失败。
- 将 WebView 与崩铁 NV 注册表准备统一移到最终 prefix drain 之前。此后直到游戏启动不再运行 Wine 工具，避免重新创建同步模式不匹配的 server。崩铁图形组件完整性检查继续在部署后执行，缺少必需组件仍阻止启动。
- 独立 stock Wine／prefix 的 MSYNC 对照通过：无 `WINEMSYNC` 的持久 server 与注册表查询成功，随后启用 `WINEMSYNC=1` 的 cmd 退出码为 1；仅关闭该 prefix 的 server 后，相同 cmd 退出码为 0，日志显示 MSYNC Mach port 初始化成功。测试最后已清理临时环境。
- Debug arm64 构建与 12 项定向回归通过，覆盖三游戏准备顺序、注册表／drain 失败阻断、原版 PE 和 Unix 双哈希门槛、DXMT／GPTK 重复部署与恢复，以及日志字段导出。测试使用独立派生目录、临时 runtime 和 prefix，未改变现场的游戏环境。

## 2026-11-14 移除原神与星穹铁道的帧率解锁

- 根据用户要求，删除通用设置的解锁帧率入口、ViewModel 修改接口、全局 `fpsUnlock` 字段及原神／星穹铁道的 `fps_unlock` 性能选项定义。
- 核查发现此前开关尚未接入实际解锁工具，启动参数和环境变量中没有解帧操作。旧配置中的全局字段在解码时忽略，每游戏 DTO 在读写时移除，无法通过历史启用状态恢复选项。
- 保留其他性能设置与游戏原生帧率选项。LSFG 属于单独的插帧设置，其配置继续保留。
- Debug arm64 构建及 7 项定向回归通过，覆盖历史启用配置、读写清理、拒绝重新启用、其他设置持久化和 LSFG 配置保留。

## 2026-11-14 游戏退出、Dock 身份与全屏窗口

- 游戏启动 bundle 改为 `LSUIElement` 后台代理，实际持有窗口的 Wine 进程负责可见游戏图标。辅助进程继续监督会话；原神通过 Steam 存根创建的脱离父子链进程也需要被监督，不能只把 helper `exec` 成 Wine。
- 隔离 LaunchServices 实测中，握手拿到后台 helper PID，`NSWorkspace` 则返回实际窗口的 Wine PID；运行应用列表中只有后者为 `.regular`，最终写入 `exit:0`。原生监督回归覆盖脱离父进程后的退出 0／7，以及同名不同文件、不同 loader 的拒绝匹配，四项通过。
- `GameLauncher` 只接受当前隔离 runtime 的 loader、同用户、本次启动之后创建且映射了目标 PE 文件 inode 的游戏进程。确认已观察到的游戏退出并经过短暂重启缓冲后，关闭该 prefix 的 wineserver；未观察到游戏时保留原有等待路径。通过 kqueue 收集脱离父子链的游戏退出状态。
- prefix 关闭后，额外清理同用户、同隔离 loader、工作目录位于该 prefix、已被 launchd 收养的 `winedevice.exe`。发信号前复核进程创建时间，避免误杀复用 PID 或其他游戏的 Wine。
- 直接进程路径的日志收尾改为非阻塞读取已排队的数据，避免残留设备进程持有 stdout/stderr 导致退出等待无法完成。
- 随包提供 [Wine 窗口补丁](../../Tools/WineWindow/README.md)，让普通无边框全屏窗口保持正常层级，通过 AppKit 隐藏菜单栏和 Dock。部署前核对固定 Wine 原驱动哈希，复用图形部署日志完成备份、退出还原和异常恢复；日志字段为 `wineWindowDriverApplied`。DXMT、GPTK 共用此路径。
- 启动前统一写入 `AllowImmovableWindows=n` 与 `CursorClippingLocksWindows=n`，解除最大化／ClipCursor 状态下 Wine 对原生窗口移动的限制；不关闭鼠标范围限制。两项是固定兼容策略，复用现有注册表差异检查，不增加设置开关或每次重复写入。
- 原版与补丁版的隔离窗口测试已确认：全屏窗口边界不变，层级从 26 降到 0，普通窗口仍为 0；实际游戏在调度中心跨桌面拖动尚需实机验证。此改动没有为游戏创建 macOS 原生全屏 Space。
- 首轮定向 Swift 回归 16 项中 14 项通过，覆盖日志管道、大输出、取消／超时、驱动哈希门禁、DXMT／GPTK 部署和恢复。两项未修改的 Wine 下载调度测试仍超过固定 5 秒等待：模拟下载 32 个分块在当前主机上每块约 0.18～0.24 秒；首项在断言后完成。未将整套测试标记为通过。
- 定稿后重新构建 Debug arm64，最终 11 项启动／设置回归全部通过，含握手授权、异常退出码、Wine 子进程等待、运行环境过滤、后台 bundle、窗口策略、管道后代和真实固定驱动的部署／恢复。
- 再单独运行上述两项下载调度测试，仍触发相同 5 秒超时；保留原测试与超时设置，作为既有测试问题记录。构建产物中的 `GameLauncher`、`winemac.so` 已与仓库资源逐字节核对一致。
- 新建临时 prefix 的 Steam／鼠标锁定探针卡在 Wine 输入设备及 PlugPlay 服务初始化，未进入测试 PE；因此不据此声称已验证真实游戏退出或拖动。已清理临时 Wine 副本，真实游戏需在重新构建后复测。

## 2026-10-07 退出原因误判修正（Codex）

- 用户反馈：闪退与手动强制退出均显示反作弊不兼容。新增 GameExitDiagnostic 统一诊断，先判断真实信号或未知状态；驱动名必须和明确加载失败证据同条出现才显示可能的兼容问题。
- LaunchServices 每次启动前清空本次日志/旧状态，缺失状态改为 -1/false，不再虚构 signal:0；直接子进程启动阶段保留终止信号。正常退出清除旧诊断。
- 6 个针对性测试通过，含真实 SIGKILL 子进程与随包 GameLauncher 测试。全量 124 tests / 2 failures；复测 Wine 用例通过，退出恢复用例仍失败。未宣称全量通过，未改恢复链路或真实游戏。
- 详细原因、能力边界、验证和交接：[退出诊断审查](../06-review/review-exit-diagnosis-2026-10-07.md)。本轮未提交 Git，保留此前 UI 与所有遗留改动。

## 2026-10-07 UI 通透度调整（Codex，第二轮）

- 用户反馈黑色玻璃“不够透”。移除 DarkGlassSurface 的 0.55 黑色固定底色，改用 `.clear.tint(.black.opacity(0.18))`；面板投影减轻，文字和图标添加局部 1pt 阴影。保留选中描边、交互语义和减少透明度 fallback。
- 本轮仍只修改 DarkGlassSurface.swift、PrimaryActionButton.swift、GameSelectionRailView.swift。第一版截图保留，新增 `QAArtifacts/UI-BlackGlass-20261007/*-translucent.png`。
- 验证：同一原生预览检查主题与浅/深背景，Debug arm64 build。纯视觉参数调整未重复上一轮 120 项全量测试。未使用 computer use、未启动游戏、未改应用数据、未提交 Git。
- 当前方案与交接见 [UI 修订第二轮](../03-ui/ui-revision-2026-10-07.md)。

## 2026-10-07 UI 黑色液态玻璃试用（Codex）

- 用户目标：优化白色玻璃的可识别度，尝试黑色；尽量不用 computer use，允许截图。
- 本轮仅新增 `UI/Components/DarkGlassSurface.swift`，修改 `PrimaryActionButton.swift` 和 `GameSelectionRailView.swift`；未修改业务、启动链路或设置窗口。
- 局部黑色底色 + 原生黑 tint 玻璃、白色文字/图标、独立选中描边；禁用按钮移除全局 0.35 opacity，保留系统禁用反馈。减少透明度/提高对比度有对应渲染路径。
- 验证：Debug arm64 120 tests / 0 failures。最后的设置描边对齐修正已重新完成截图和 Debug build。
- 通过独立原生静态预览检查浅/深背景与原神、星穹铁道、绝区零缓存主题；未使用 computer use、未启动游戏、未改应用数据。截图不代表真实应用交互或辅助功能实测。
- 完整计划、参数、证据与轮流协作交接：[UI 修订 2026-10-07](../03-ui/ui-revision-2026-10-07.md)。产物：`QAArtifacts/UI-BlackGlass-20261007/`。本轮尚未提交 Git，保留全部遗留未提交改动；下一步结合用户观感反馈微调。

## 2026-10-07 启动链路修复（对照最新 YAAGL）+ MetalFX 搁置

用户指令：MetalFX 缩放先搁置（去掉 UI 按钮、保留代码并注释清楚）；对照 YAAGL 研究并修复四个启动问题（启动耗时、强制退出菜单命名、启动后随机退出、启动器 app 图标）。测试按用户要求**单线**进行（一次只启动一款游戏）。

### 0. 参考实现更新

`References/YAAGL` 旧快照（2025-06，178 个受版本控制文件）替换为上游 `yaagl/yet-another-anime-game-launcher` 最新浅克隆（`dae126a3`，2026-10-06）。旧快照可随时从 git 恢复。

### 1. MetalFX 空间缩放：搁置（代码保留）

- `PerformanceOption` 新增 `isSuspended`：搁置选项不进入 `getOptionsForLaunch`（启动环境不再注入 `DXMT_METALFX_SPATIAL_SWAPCHAIN` / `DXMT_CONFIG`），设置界面按 `isSuspended` 过滤不展示；选项定义、`{value}` 模板、1.0–2.0 区间校验、环境装配代码全部保留。恢复方式：把该选项的 `isSuspended` 改回 `false`。
- 现场 AppData 中原神/绝区零的 `metalfx_spatial_upscale` 仍保留 `isEnabled=true, value=1.5` 历史状态：即使如此也不会再下发任何 DXMT 变量（有回归测试锁定）。
- 搁置原因见 `Docs/01-research/research-dxmt-metalfx-2026-10-05.md`（系数只放大 Present 画布；RetinaMode=y 下任何 >1 的系数都是超采样）。

### 2. 启动耗时：定位两处固定开销并消除

改造前实测（`Logs/miplay.log`，秒级时间戳 + 本机 `time` 实测组件耗时）：

| 项目 | 改造前成本 | 说明 |
|---|---|---|
| `wine reg add`（每次启动重写 RetinaMode） | **3.70s**（冷启动，warm 0.66s） | 每次拉起 wineserver |
| `wine --version` 探针 | 每次启动 4–6 次 × 约 0.1s | readiness / lease / 编排器 / prefix 准备各调一次 |
| DXMT/存根资产 staging | 每次启动全量覆盖拷贝（约 50–100MB 写入） | 内容未变化也重写 |
| 游戏 .app bundle 组装 | 每次重拷入口程序 + 重写 Info.plist | — |

改造（`LaunchOrchestrator` 阶段事件新增 `durationMs` 字段用于前后对比）：

1. `WineRuntimeProvider.applyManagedDisplaySettings`：先读 `<prefix>/user.reg`，`Mac Driver\RetinaMode=y` 已落盘就跳过 `wine reg add`（注册表在 wineserver 退出时写盘；prefix 重建后文件缺失会自动回到写入路径）。实测日志出现 `wine.display.settings_already_applied`。
2. `WineRuntimeProvider.load(runtime:)`：按 binary 指纹（路径 + 大小 + 修改时间）在进程内缓存验证结果，同一 runtime 只探针一次，runtime 被替换后自动重验。
3. `LaunchCompatibilityEnvironment.copyOutcome`：源与目标（大小 + 修改时间）一致即跳过拷贝，并区分「源缺失 / 已最新 / 已拷贝」，缺失资产统计语义不变；bundle 组装的入口程序与 Info.plist 也按内容跳过。

### 3. 强制退出菜单：根因已定位，按实测保留 Steam 路径

`lsappinfo` 实测两个条目的真实身份（这正是强制退出菜单的判断依据：只有 `type="Foreground"` 的条目会出现在菜单里）：

- **绝区零（直启）**：唯一可见条目是 `ZenlessZoneZero`（pid = 实际游戏进程，`type="Foreground"`，`bundleID=dev.miplay.game.ZenlessZoneZero`，可执行文件路径显示为 `<runtime>/lib/wine/x86_64-unix/wine`）—— LaunchServices 启动的进程 fork 出的那个直接子进程继承了 app 身份。其余 7 个 `wine` 进程全部是 `type="BackgroundOnly"`，不进菜单。
- **原神（Steam 存根）**：可见条目有两个 —— `GenshinImpact`（bundleID `dev.miplay.game.GenshinImpact`，`type="Foreground"`）= LS 启动的 app 进程；`wine`（bundleID 空，可执行文件 = `<runtime>/lib/wine/x86_64-unix/wine`，`type="Foreground"`）= **实际游戏进程**（窗口所有者）。因为它是 `steam.exe` 经 CreateProcess 产生的**孙进程**，不再继承 app 身份，只能以可执行文件名 "wine" 记录。

对照 YAAGL 的两条路径实测（国服 7.1.0 + 托管 CrossOver 11 runtime）：

- **直启 + 云平台参数**（`-platform_type CLOUD_THIRD_PARTY_PC -is_cloud 1`，即 YAAGL `config.bat` 同款）**失败**：`err:module:import_dll Library WDFLDR.SYS ... not found` → `ZwLoadDriver failed c0000142` → `initDriver Failed: Error [4,1114,0]`，退出码 5。与 YAAGL issue #763 一致，属 Wine 无法提供 WDFLDR（WineHQ bug 49193）。
- **Steam 兼容存根**（`C:\windows\system32\steam.exe <exe>`）**成功**：671 行日志、无驱动报错、游戏持续运行。

因此保留存根路径（`usesSteamCompatibilityStub = true`），直启代码与云参数保留（注释记录失败证据）。要让原神与绝区零一样只剩一个「原神」条目，前提是直启能跑通（即上游能提供 WDFLDR 或游戏改行为）；届时把 `usesSteamCompatibilityStub` 置回 `false` 即可。另实测 `WINELOADER` 环境变量不会改变 CreateProcess 子进程的可执行路径，无法用它给游戏进程改名。

### 4. 启动后随机退出：开发环境变量透传（已修复）

证据（`LaunchApps/ZenlessZoneZero.app/Contents/Resources/launch.log`）：两次异常退出（exit 72）前均为 Metal 校验层断言

```
-[MTLDebugBlitCommandEncoder ...]: failed assertion `Copy From Texture Validation
[sourceTexture pixelFormat](MTLPixelFormatBC7_RGBAUnorm) must equal [destinationTexture pixelFormat](MTLPixelFormatBC7_RGBAUnorm_sRGB)`
```

Xcode 运行 MiPlay 时会注入 `MTL_DEBUG_LAYER=1`（Metal API Validation），而编排器把 `ProcessInfo.processInfo.environment` 整体传给游戏 → DXMT 命中校验断言后 abort。修复：`ProcessManager.childEnvironment(overrides:)` 成为唯一的子进程环境边界（直接子进程与 LaunchServices 两条路径共用），剔除继承来的 `MTL_*` / `METAL_*`；调用方显式覆盖在过滤之后合并，因此性能选项自己的 `MTL_HUD_*` 不受影响。启动时记录 `launch.environment`（`reasonCode=metalDebugVariablesRemoved`）便于确认。

### 5. 启动器 .app 官方图标

- 新增 `GameIconProvider`（Infrastructure）：从 HoYoPlay（hyp-connect）官方接口 `getGames` 优先取 `display.shortcut` 的官方快捷方式 ICO（256×256，回退 `display.icon`；国服 `launcher_id=jGHBHlcOq1`、国际服 `VYTpXlbWo8`；按安装目录 `config.ini` 的 `uapc` 字段判定区服，原神额外回退到 `YuanShen.exe`），统一画进 macOS 标准圆角网格（1024 画布、824 内容、R=185、1.16 居中取景），再用 `sips` + `iconutil` 转 `.icns` 缓存到 `RuntimeAssets/GameIcons/v2/<GameType>.icns`。
- `LaunchCompatibilityEnvironment.prepareAppBundle` 把缓存图标挂进 bundle（`CFBundleIconFile=AppIcon` + `Contents/Resources/AppIcon.icns`）；没有缓存时不写该键，保持无图标形态并在下次启动重试。
- 应用启动时并行获取（不阻塞运行时准备）。实测：原神/绝区零各生成 1024×1024 `.icns`（日志 `icon.provisioned`，来源 PNG 17.5KB / 17.0KB）。
- `LogWriter` 模块 allowlist 新增 `GameIconProvider`。

### 6. 测试与验证

- `xcodebuild test`：**120 tests / 0 failures**。新增 `MiPlayTests/LaunchOptimizationTests.swift`（8 个回归测试：搁置选项不下发、RetinaMode 探测、环境过滤、原神启动调用、staging 跳过未变化拷贝、图标区服判定、bundle 图标挂载、runtime 探针只跑一次）。该文件按项目现有方式注册进 `project.pbxproj`（测试 target 不使用文件系统同步目录，新增测试文件必须显式登记）。
- 实机单线测试（一次一款）：原神经 Steam 存根启动成功并保持运行；原神直启按预期失败（证据同上）。测试结束后已清理进程与 `wineserver`。
- `testPendingProcessExitRecoveryCommitsAutomaticallyThroughViewModel` 仍有偶发失败（既有时序问题，单独重跑通过），本次未修改该路径。

### 7. 交接后修复：恢复记录提交顺序不确定（Codex 退出诊断交接项）

Codex 的退出诊断修正（`Docs/06-review/review-exit-diagnosis-2026-10-07.md`）收尾时留下一个失败用例：`testPendingProcessExitRecoveryCommitsAutomaticallyThroughViewModel` 期望 `installed`、实际 `launchFailed`，且偶发通过。

根因（真实缺陷，不只是测试问题）：`GameRegistry.pendingRecoveryRecords()` 只按 `createdAt` 排序，而 AppData 用 `.iso8601` 编码日期（**秒级精度**，小数秒在持久化往返中丢失）。同一秒内创建的 `restartReconciliation`（保守结论 → `launchFailed`）与 `processExit`（具体退出事实 → `installed`）时间戳相等，排序结果由 Swift 排序实现决定；自动恢复按该顺序逐条提交，**最后提交的记录决定最终业务状态**，于是状态在两种结论之间随机摇摆。

修复：`pendingRecoveryRecords()` 改用 `GameRegistry.precedesInRecoveryCommitOrder(_:_:)` 排序 —— 时间相同再按"结论强弱"（`restartReconciliation` 先、`processExit` 后，具体事实最终生效），最后按 kind、id 兜底，保证完全确定。回归测试 `testRecoveryCommitOrderIsDeterministicForEqualTimestamps` 锁定同秒/同 kind 的排序。

验证：该用例连续 3 次通过；全量 **126 tests / 0 failures**（Codex 交接时报告的另一个 `testWineSchedulerReturnsOneReceiptAndRejectsResourceConflict` 失败未复现，属并发下的偶发）。

### 8. 兼容资源随包分发（删除 App Support 后仍能从零启动）

用户指令：把 dxmt 等资源放进项目文件夹（准备清空 App Support 做全流程测试）。

- 项目根新增 `RuntimeAssets/`：`dxmt/`（d3d10core.dll、d3d11.dll、dxgi.dll、winemetal.dll、winemetal.so）+ `protonextras/`（steam64/32.exe、lsteamclient64/32.dll），共 48MB。以**文件夹引用（folder reference）**加入 app target 的 Resources 阶段。
  - 实测教训：Xcode 16 的文件系统同步组会把嵌套资源**拍平**到 `Contents/Resources` 根目录（且会静默漏掉 `winemetal.so`），必须用文件夹引用才能保留 `Contents/Resources/RuntimeAssets/dxmt|protonextras` 结构（已核对构建产物）。
- staging 的资产来源改为解析式：`Bundle.main` 随包 `RuntimeAssets`（优先）→ `<AppSupport>/MiPlay/RuntimeAssets`（历史位置/手工替换回退），判定依据是候选目录中存在 `dxmt/d3d11.dll`。启动日志 `launch.compatibility` 新增 `sourceID` 字段（`bundledRuntimeAssets` / `appSupportRuntimeAssets`）用于确认本次走的是哪条。
- 图标缓存等**生成物**仍写在 App Support（`GameIconProvider`、`prepareAppBundle`），不会写进应用包（应用包可能已签名）。
- 清空 App Support 后首次启动的完整流程（各来源均已核对实时可用）：
  1. 启动时自动下载固定 runtime（`wine-crossover-11.0-1-signed`；上游 release 资产 `wine-crossover-11.0-1-osx64-signed.tar.xz` 已确认存在）；
  2. 首次启动游戏时 `wineboot` 建立共享 prefix；
  3. DXMT / Steam 存根资产直接取自随包资源；
  4. 官方图标重新从 HoYoPlay 接口获取；背景素材重新下载；
  5. **游戏位置（security-scoped bookmark）随 `AppData.json` 一起被删除，需要在界面里重新「定位游戏」**（游戏本体在 CrossOver bottle 里，不受影响）。
- 回归测试：`testAssetSourceResolutionPrefersBundledAssetsAndFallsBackToAppSupport`。全量 **127 tests / 0 failures**。Debug 应用包体积因随包资源增至约 133MB。

### 9. Swift 6 语言模式下的并发隔离修复（用户构建报错）

用户反馈的编译错误（Swift 6 语言模式；项目当前 `SWIFT_VERSION = 5.0`，同样的代码在此模式下只是警告）：

- `LaunchCompatibilityEnvironment.CopyOutcome`（嵌套枚举，默认 MainActor 隔离）的 `Equatable` 一致性在 `nonisolated` 的 static 辅助函数里被使用（10 处：`"main actor-isolated conformance ... cannot be used in nonisolated context"`）。修复：把该枚举声明为 `nonisolated`（一致性随之脱离 MainActor）。已用最小探针确认 `nonisolated enum/struct` 在 Xcode 27 工具链上可用。
- `PerformanceOption.launchEnvironment(for:)` 被 MainActor 隔离，而 `LaunchOrchestrator`（actor）在非主线程装配启动环境，无法调用。修复：`launchEnvironment(for:)`、`launchEnvironment()`、`displayValue` 标为 `nonisolated`（纯计算，不依赖主线程）。
- 测试 target：`MockURLProtocol.configure` 的响应闭包在 `@MainActor` 测试扩展里创建，却由 CFNetwork 后台队列（`com.apple.CFNetwork.CustomProtocols`）调用 → Swift 6 运行时隔离检查直接 trap（崩溃报告：`_swift_task_checkIsolatedSwift` → `_dispatch_assert_queue_fail` → SIGTRAP），表现为 test session 崩溃重启、`testWineDownloaderRejectsUnapprovedRedirectHost` 失败。修复：`MockURLProtocol.Response: Sendable`，handler 类型改为 `@Sendable`（关键：接到 `@Sendable` 参数上的闭包字面量不再被推断为主 actor 隔离，探针已验证三种写法均安全），并把 `wineReleaseJSON`/`wineReleasesJSON` 标为 `nonisolated`。
- 另外把 `withObservationTracking` 中被 `@Sendable` `onChange` 闭包捕获改写的 `var` 换成加锁的 `ObservationFlag`（`TestSupport.swift`），消除 `mutation of captured var in concurrently-executing code`。

验证：Swift 6 语言模式 `build-for-testing` 干净通过；两种模式下各 **127 tests / 0 failures**（Swift 5 为项目当前设置，Swift 6 为用户报告错误的模式）。项目 `SWIFT_VERSION` 未改动。

### 10. Retina / 左 Command 开关 + Wine 前置准备流程 + 遮罩修复（用户指令 2026-10-07 第二轮）

#### 1) Wine "Mac Driver" 开关（对照 YAAGL `config/retina.tsx`、`config/left-cmd.tsx`）

- 新增 `WineMacDriverSettings`（`AppData.wineMacDriverSettings` 持久化）：`retinaMode`（`RetinaMode`）、`leftCommandIsCtrl`（`LeftCommandIsCtrl`）。默认 **Retina 开、左 Command 不映射**（保持 MiPlay 既有行为；YAAGL 的默认是两者都关）。
- `WineRuntimeProvider.applyManagedDisplaySettings` 改为按设置写入两个键：先读 `<prefix>/user.reg`（`macDriverValue(forKey:atPrefixPath:)`），值相同就跳过，只有真正变化时才各拉起一次 `wine reg add`；设置值本身来自 `WineRuntimeProvider(persistenceStore:)` 读取的 AppData。
- 设置页（Wine）新增「显示与按键」两个开关（文案对齐 YAAGL），保存后**下次启动游戏时生效**（与 YAAGL 每次启动前 `setProps` 的时机一致）；同时精简该页：移除下载/任务进度面板（改由启动流程的全屏进度承担），保留状态与失败重试。
- **实测（单线，绝区零 + RetinaMode=n）**：游戏正常启动并渲染 —— 进程存活、453 行日志、0 崩溃断言、MoltenVK 1.4.1 初始化、`lsappinfo` 中单条 `Foreground`。「关闭 Retina 后游戏起不来」在当前代码路径下**未复现**（当时 MetalFX 选项还处于启用状态，可能与旧组合有关）。左 Command 映射按 YAAGL 同款注册表实现，需用户实机按键确认。
- 实测同时确认了两个键都由本应用写入：`user.reg` 中出现 `LeftCommandIsCtrl=n`（本应用写入）与随后的 `RetinaMode=y/n` 切换。

#### 2) 启动流程：Wine 前置 + 全屏进度

- `LibraryViewModel` 新增 `startupPhase`（`preparingWine` → `preparingMedia` → `ready`）与 `startupDetail` / `startupProgress` / `startupFailure`。
- `initialize()`：依赖初始化后先跑 **Wine 阶段**（`setupExistingManagedRuntimeIfPresent()` → 已就绪直接通过 → 否则复用/提交 `wineRuntimeSetup` 任务并轮询到终态，把任务阶段与进度投影到遮罩）→ 成功后进入**背景素材阶段**（三款游戏全部提交并等待终态，按「已完成/总数」显示进度）→ `ready`。
- **Wine 阶段失败时停在准备界面**（展示原因 + 「重试」按钮，`retryStartupPreparation()` 重跑两个阶段），不再放行到主页——旧行为会让启动按钮必然失败。
- 新增 `StartupPreparationOverlay`（白色全屏 + 进度条/百分比 + 说明 + 失败重试），删除 `MediaLoadingOverlay`；`MiPlayApp` 不再自行提交 Wine 任务（改由视图模型第一阶段驱动）。

#### 3) 修复：冷启动时全屏遮罩未覆盖主页

- 根因：旧条件 `isLoading || backgroundMediaState == .loading` 是"某一刻的状态快照"，而 `backgroundMediaState` 只在选中游戏或任务事件时才刷新；冷启动时两者都可能不成立，于是出现"黑底 + 按钮"，切换游戏后才刷新出遮罩。
- 修复：条件改为 `startupPhase != .ready`，而 `startupPhase` 的初值就是 `.preparingWine`，因此遮罩**从首帧起**覆盖主页。
- 回归测试：`testStartupPreparationOverlayCoversMainWindowFromFirstFrame`（含首帧可见性与两阶段结束后的关闭）。
- 实测：启动后逐帧截图采样（`QAArtifacts/StartupOverlay-20261007/`），启动瞬间整窗为白色遮罩，随后进入主页 ✓。

#### 4) 验证

- `xcodebuild test`：**130 tests / 0 failures**（新增 3 个：Mac Driver 注册表探测/设置往返、启动遮罩首帧覆盖、开关同步持久化）。
- Swift 6 语言模式 `build-for-testing` 干净通过（新增代码均显式处理隔离：`nonisolated` 目标、`[weak self, wineVersionManager]` 显式捕获）。
- 单线实机：绝区零在 `RetinaMode=n` 下启动并渲染 ✓；测试后已退出游戏、恢复被移开的 `vulkan-1.dll`、把 `RetinaMode` 写回与持久化设置一致的 `y` 并确认落盘。

### 11. 进度条卡 5% 修复 + 游戏设置集中到「通用」+ 实机测试（2026-10-08）

#### 1) 修复：Wine 下载/解压进度不更新（一直停在 5%）

用户实测：完全删除数据后重测，下载进度停在 5%，解压阶段进度条也不动。复现与根因（逐层定位）：

1. **进度源本身不产出持续值**：`NetworkDownloadProvider` 用 `NSProgress.fractionCompleted` 的 KVO 取进度。实测（自定义 URLProtocol 与真实网络下载都一样）只会在开始与结束时给出极少数值 —— 原始字节对被读成 `5/100` → `100/100` → 真实字节，所以界面长期停在 5%。
   - 先试 `URLSessionDownloadDelegate.didWriteData`（官方字节级回调）：**带完成回调的下载任务不会回调 delegate**，实测 30MB 真实下载仍然只有 1 个值 ✗。
   - 最终改用 **轮询 `URLSessionTask.countOfBytesReceived/ ExpectedToReceive`**：与完成回调兼容、字节精确。真实网络 30MB 下载实测产出 **19 个不同的中间进度值**（0.07% → 58% → 100%）✓。
2. **进度事件被落盘堵住**：`TaskScheduler.phase()` 每个进度 tick 都 `commit()`（= 全量写一次 AppData），下载/解压每秒大量 tick 时事件排队，界面看到的进度滞后甚至卡住。
   修复：内存状态与事件流每 tick 更新（界面即时），落盘按 **300ms 节流**（阶段说明变化、无进度的阶段切换、进度到 0/1 时立即落盘）；节流期间事件用已有的 `memoryOnly` 标记。
3. **界面消费方式**：`LibraryViewModel` 现在直接消费 `TaskProgress` 事件流更新遮罩（原先只靠 400ms 轮询快照）。

回归测试：`testNetworkDownloadProviderEmitsContinuousProgress`（下载器持续产出中间值）、`testStartupWinePhasePublishesContinuousProgress`（启动准备阶段必须出现多个中间进度与「正在下载/解压」说明）。测试基础设施同步修正：`MockURLProtocol` 改为**异步持续交付**分片（此前在 `startLoading` 里同步发完，字节级进度会滞后到传输结束之后）并带上 `Content-Length`。

**解压阶段此前完全没有增量进度**（提取器只发 `.extracting(progress: 0)` 然后直接完成）——这就是"解压时进度条也不动"的直接原因。修复：

- 未压缩总大小直接复用解压前已有的 `tar -tvJf` 明细列表累加（无额外解压开销）；
- 解压进程改为 `launch` + 400ms 轮询目标目录已展开字节数 → `progress = 已展开 / 总大小`（上限 0.99，结束时 1.0），经回调 yield 到下载器阶段流 → 调度器 `phase("正在解压 Wine", progress:)` → 遮罩进度条。
- 踩坑记录：bsdtar 旧式参数解析会把 `-tvJf` 之后的 `--numeric-owner` 当成要列出的文件名（`tar: --numeric-owner: No such file or directory`，退出码 1），长选项必须放在最前面；该错误被新增测试直接抓到。

#### 2) 游戏相关设置集中到「通用设置」

用户指令：把影响游戏的设置（Metal HUD、超帧率、Retina、按键映射）全部放到通用设置。

- `WineMacDriverSettings` 扩展为 **`GameEnvironmentSettings`**（AppData 持久化，应用级、三款游戏共享）：
  `metalHUD`（注入 `MTL_HUD_*`）、`fpsUnlock`（待解锁工具接入）、`retinaMode`、`leftCommandIsCtrl`
  （后两者写 `HKCU\Software\Wine\Mac Driver`）。默认：HUD/超帧率关、Retina 开、左 Command 不映射。
- 通用设置页新增「游戏运行」区（四个开关 + 「下次启动游戏时生效」说明）；Wine 页移除开关（只留运行时状态与失败重试）；每游戏设置页的选项区随之不再显示任何条目。
- 启动侧：`LaunchOrchestrator` 在装配启动环境时合并 `GameEnvironmentSettings.environmentVariables`（HUD）；Retina/左 Command 仍由 `WineRuntimeProvider` 在准备 prefix 时写注册表。
- 每游戏性能选项 `metal_hud` / `fps_unlock` 与先前的 `metalfx_spatial_upscale` 一样标记 `isSuspended`：不再进入每游戏启动清单（历史 AppData 里的开关不会与应用级设置打架），定义与装配代码保留并注释。

#### 3) 实机测试（单线，一次一款）

- **绝区零**：`RetinaMode=n` + 左 Command 映射 + HUD 开 → 启动成功（463 行日志、0 崩溃断言、进程存活）；**游戏进程环境里实测到 `MTL_HUD_ENABLED=1` / `MTL_HUD_ELEMENTS=fps` / `MTL_HUD_SCALE=0.2`**，确认应用级设置链路生效 ✓。
- **原神（Steam 兼容存根）**：**概率性成功**（连跑 3 次：2 次正常进入游戏并初始化图形，1 次被反作弊硬错误挡住 `NtRaiseHardError` + `initDriver Failed: Error [4,1114,0]`）。与 YAAGL issue #763（国服 7.1.0「Steam Patch 仍被强加载 HoYoKProtect」）一致，属上游 Wine 无法提供 WDFLDR 的问题，非启动参数差异；实测排除了「工作目录」「是否把 HoYoKProtect.sys 拷进 prefix」两个变量（两种情况下都会概率失败）。
- 测试副作用已清理：退出游戏、恢复被移开的 `vulkan-1.dll`、把 `RetinaMode` / `LeftCommandIsCtrl` 写回与持久化设置一致并确认落盘、无残留 wine 进程。
- 观察记录：`wineserver -k` 后**立刻**启动游戏，偶发 `err:sync:msync_init Failed bootstrap_look_up` 导致当次启动失败（重试即成功）。这是测试脚本"杀掉服务器后 2s 内启动"的时序产物；应用自身在清理与下次启动之间有更长时间间隔。

#### 4) 设置文案与 HUD 面板调整（用户指令，2026-10-08 追加）

- **Metal HUD 恢复系统默认面板**：不再覆盖 `MTL_HUD_ELEMENTS` / `MTL_HUD_SCALE`（此前是 `fps` + `0.2` 的最小纯帧率面板），只注入 `MTL_HUD_ENABLED=1`，使用 Metal HUD 默认的 **Lite** 布局（设备名、图层分辨率与 present 模式、内存占用、FPS / GPU 时间 / 帧间隔图表）。开关说明同步改为「显示 Metal 性能面板（帧率、GPU 时间、图层分辨率等）」；搁置中的 `metal_hud` 选项定义也保持一致。
- **「超帧率」文案**：标题改为「解锁帧率上限」，说明改为「解锁「原神」与「崩坏：星穹铁道」的帧率上限」——游戏名直接取 `GameType.displayName`（不再手写，避免冒号/点号不一致），并按用户要求用直角括号包裹。
- **Retina 模式说明随开关切换**：开 → 「以 Retina 模式渲染」；关 → 「以 macOS 逻辑分辨率渲染」。
- **通用设置区顺序**：「游戏运行」置顶，「语言」「更新」下移到其后（顺序：游戏运行 → 语言 → 更新 → 目录）。
- **Wine 设置页「来源」显示仓库地址**：原来写死为「官方 GitHub」，现在显示 `https://github.com/yaagl/anime-game-wine`（可点击用浏览器打开）。地址来源为 `BuiltInWineVersions.officialSource.repositoryWebURL`（新增字段，唯一来源），并用 `testSourceRepositoryWebURLMatchesAPIEndpoint` 锁定它与下载用的 `apiEndpoint` 指向同一仓库（同一 host + 路径包含关系）。
- **主界面侧栏改用官方游戏图标**：`GameSelectionRailView` 新增 `iconURLs: [GameType: URL]`，有缓存图标时用 56×56 圆角（R=16）图标渲染（选中描边加亮、hover/选中缩放），缺失时回退到原 SF Symbol + 黑玻璃面板；状态圆点与设置入口不变。
- **图标补齐由 `LibraryViewModel` 驱动**（原先在 `MiPlayApp` 的启动 Task 里、依赖直接读 AppData）：`refreshGameIcons()` 为三款游戏都补齐缓存（未定位时按国服取图，与 `GameIconProvider` 兜底一致），`refreshGameIconURLs()` 只读本地缓存并更新 `gameIconURLs`。调用时机：启动准备（与 Wine/素材并行、不阻塞）、`locateGame`/`addGame` 之后（定位后立即生效，不必等下次启动）。主界面方图缓存到 `RuntimeAssets/GameIcons/<GameType>.icns`，Dock 圆角图缓存到 `RuntimeAssets/GameIcons/Dock/<GameType>.icns`，两者都由 `GameIconProvider` 一次补齐。
- **验证**：`testCachedGameIconURLsListsOnlyExistingIcons`（临时目录 + 只认已存在文件）；离屏渲染截图 `QAArtifacts/GameIcons-20261008/rail-with-icons.png`（官方图标与回退两条路径并排）。`xcodebuild test` 135 tests / 0 failures。
- **窗口焦点导致玻璃降级：已解决（保留液态玻璃）**（2026-10-08 起，2026-10-10 验证）：打开设置窗口后主窗口失去焦点，`.glassEffect` 会降级为暗淡毛玻璃。逐像素实测（`QAArtifacts/WindowFocusGlass-20261008`）：`.glassEffect(.clear…)`/`NSGlassEffectView(.clear)` 在该状态下与聚焦态平均差 18.46、最大 182；`NSVisualEffectView(.active)` 稳定但会失去液态玻璃。**决定保留液态玻璃**（用户指令："liquid glass 的视觉效果不可替代"）。现方案：`AppDelegate` 在设置窗口成为 main 时调用 `mainWindow.makeMain()` 让主窗口保留 **main**（设置窗口只持有 key）。2026-10-10 用几何精确探针复测：非 key **但保留 main** 时与聚焦态逐像素平均差 **0.00**、最大 **0**；既非 key 也非 main 时为 18.46/182 → 证明外观由 **main** 决定、key 只决定键盘输入，方案成立。此前改用 `NSVisualEffectView` 的替代实现已回退。
- **设置打开瞬间的玻璃闪烁修复**（2026-11-07）：上条旧方案验证的是稳定状态，`didBecomeMain` 后异步 `makeMain()` 仍会产生短暂失活。设置改为 SwiftUI `UtilityWindow`，以原生 `NSPanel` 接收 key、始终不接管 main；移除异步夺回 main 的观察器。工具栏、菜单和 ⌘, 统一通过 `openWindow` 打开设置；保留当前 Space 激活、点击主窗口关闭设置、普通窗口层级和切出应用时仍显示设置。独立窗口实测记录到 `SwiftUI.AppKitPanel` 的 `canBecomeMain=false`、`canBecomeKey=true`，输入文本后主窗口 `main=true/key=false`、设置 `main=false/key=true`。保留原生 `.glassEffect`，不使用视觉替代；`appearsActive` / `materialActiveAppearance` 的试验未提供可靠的玻璃控制证据，未纳入实现。构建及 14 项相关测试通过。此次保证设置切换过程中不丢失 main；整个应用失活时仍遵循系统行为。验证产物：`/tmp/MiPlay-GlassPanel-20261107-tests.xcresult`、`/tmp/MiPlay-GlassFocus-20261107/utility-probe/events.jsonl`。
- **主页标题、悬停与背景自适应前景色**（2026-11-07）：主操作改为「启动游戏」，与「添加游戏」共用标题组件；原生 Menu 外层绘制可见标题以避免系统替换字号。游戏图标、设置和主操作悬停放大 1.04 倍，0.16 秒过渡，状态描边同步，命中布局不变；减少动态效果或禁用操作不缩放。背景与透明 Theme 使用原生 ImageIO 后台解码为最长边 192px 缩略图，缓存最多 8 组并按文件版本失效；每个控件按实际局部布局采 64 点，匹配 aspectFill 居中裁切与 -16pt 偏移。线性 sRGB 对比计算自动选带少量背景色相的深/浅文字，代表面的主次文字目标对比至少 4.5；明暗混杂时用反色字缘保护，保留轻量玻璃 tint，不承诺动态视频或所有像素都满足该比值。视频沿用配套静图配色，切换素材时有取消与结果归属检查。辅助功能使用不透明深底与浅色字；官方图标、状态语义色保持原样，新闻轮播箭头单独保护。43 项相关测试通过；三款游戏 6 张实际 WebP 只读采样通过，首次加载约 92–119ms，缓存读取约 0.2ms。当前截图工具报 SCStreamError -3811，未完成新版屏幕视觉核对。
- **新闻列表与自定义分类按钮**（2026-11-07，按后续反馈修订）：三个等宽分类按钮（34pt 高、6pt 间距）使用原生 `.glassEffect(.clear…)`，普通模式移除实色底，保留自适应文字与字缘保护；选中项以较强轮廓、底部短标记和字重区分，不反转文字颜色。减少透明度/增强对比度时才使用高对比实底。保留 Tab、方向键、Home/End、Return/Space、焦点描边和辅助功能语义。新闻正文与分类按钮统一左右 20pt 边距，滚动视口向右扩展 20pt，并以对应的内容 inset 把原生滚动条放入外侧边距，日期固定自然宽度。原生布局探针验证 340pt 面板中正文 x=20…320，无论 2 行还是 8 行都左右对称；17pt 滚动条 x=323…340，与正文有 3pt 间隔。构建和 18 项新闻/颜色测试通过；透明模式测试仅验证配色策略，数值对比保证只用于实色辅助功能分支。产物：`/tmp/MiPlay-GlassControls-20261107.xcresult`、`/tmp/MiPlay-NewsGeometry-20261107/results.txt`。屏幕捕获仍报 SCStreamError -3811，尚未核对最终玻璃观感。
- **悬停中心与安装菜单命中区域修复**（2026-11-07）：设置及主操作改为固定布局槽内扩大玻璃尺寸，同时让内容围绕中心缩放；取消在已合成原生玻璃/控件上施加的整体缩放，避免文字和轮廓使用不同变换坐标。原始尺寸继续作为背景取色范围，悬停不重选文字颜色。添加游戏不再使用透明 Menu 标签与外层标题 overlay，改用 `.menuStyle(.button)` 与启动按钮共用的 ButtonStyle，保留原生菜单和继续安装 primaryAction。旧 borderless popup 探针实际仅 24×14，改后添加游戏/继续安装均为完整 220×64。几何探针显示悬停前后齿轮、主按钮文字与固定槽的中心位移均为 0，内容按 1.04 倍增大。产物：`/tmp/MiPlay-ControlGeometry-20261107/geometry-results.json`；此项是原生布局验证，非屏幕点击回归。
- **焦点、新闻与菜单后续修订**（2026-11-07）：设置按钮移除额外 `.focusable()` 包装，使用 Button 自身键盘焦点，打开设置前清除其 `FocusState`，避免鼠标操作留下蓝色焦点轮廓；窗口 main/key 管理保持既有逻辑。移除新闻 Link 的标题 `.help`，保留完整辅助功能标签。分类栏撤销上一版逐按钮玻璃与自定义颜色，改为系统 `NSSegmentedControl`，面板本身提供玻璃，符合 Apple [Meet Liquid Glass](https://developer.apple.com/videos/play/wwdc2025/219/) 避免 glass-on-glass 的建议；最小 NSViewRepresentable 使用 fillEqually 和 proposed width，解决 SwiftUI Picker 外框变宽、原生控件仍只有162pt的问题。实际原生控件宽300pt，选择双向同步、禁用状态和深色外观均已离屏验证。安装入口改用完整 SwiftUI Button，最小 NSMenu 桥接按按钮上边缘定位并保留原生菜单键盘/关闭语义，菜单展开期间保持按钮放大；共享 LauncherControlMetrics 作为尺寸来源，普通宽228.8pt、减少动态效果时220pt，上方间距6pt。续装保留直接主操作和右侧展开入口，取消/拆除时清理菜单，关闭后校验最新配置再执行动作。构建及21项新闻、取色、窗口相关测试通过，相关离屏证据：`/tmp/MiPlay-SystemControls-20261107/`、`/tmp/MiPlay-InstallationMenu-20261107/size-results.json`、`/tmp/MiPlay-SettingsFocus-20261107/results.txt`。尚未进行新版屏幕交互回归；屏幕边界下最终菜单避让由AppKit决定。
- **短线分类与设置表单重排**（2026-11-07，按最新反馈）：新闻分类再次调整为三个等宽无底色文字按钮，使用20×3pt短线表示选中；选中颜色直接沿用新闻的局部前景色，未选中为适配明暗背景的中性灰，保留字缘保护、键盘导航与辅助功能。移除添加游戏入口上的上箭头，完整按钮命中与上方原生菜单保留。设置右侧以用户提供的Figma CSS为尺寸参考，新增共享SettingsFormStyle：20pt内容外边距、12pt圆角分组、10pt组内边距、42pt最小行高、细分隔线、13pt正文/11pt说明；保留Form/Section及所有绑定，使用原生开关、按钮和选择菜单。通用、游戏/图形/LSFG、Wine、关于统一左标签右控件，操作网格改为行内动作，Picker尾部统一200pt。长说明可自然增高，原生几何探针测得三行说明39pt、整行65pt，标准行仍42pt，嵌套分组正常。动作标题使用主色，普通值使用次要色，链接保留强调色。构建及31项相关新闻、设置持久化、窗口测试通过，临时视觉QA测试代码已移除。分类组件明暗六种状态离屏预览：`/tmp/MiPlay-NewsLineTabs-20261107/categories.png`；表单几何证据：`/tmp/MiPlay-SettingsForm-20261107/`；测试：`/tmp/MiPlay-SettingsLayout-20261107/final-tests.xcresult`。实际设置视图离屏cacheDisplay未能正确合成，不能作为视觉通过证据；独立预览的屏幕捕获仍报SCStreamError -3811，故完整设置窗口的最终屏幕观感尚未核对。独立预览已自动退出，未关闭用户正在运行的MiPlay。
- **分类字号与按钮焦点外观**（2026-11-07）：新闻分类文字由14pt调到16pt，保持34pt行高及短线标记。移除主操作、游戏图标、新闻/轮播链接、预下载的多余focusable包装；对按钮、链接、菜单选择器和开关逐控件使用公开focusEffectDisabled API，关闭点击后残留的蓝色焦点轮廓，保留原有焦点绑定与键盘操作，不在整窗关闭效果。覆盖主页、安装入口、任务暂停/续传/恢复、启动重试及设置共享动作/选择器/文件夹/Wine链接等入口。原生结构探针确认Button/Picker的焦点绘制节点被移除、PlatformSwitch.focusRingType为none，无需AppKit桥接。构建和13项相关新闻/窗口回归通过，16pt分类明暗六种状态离屏预览通过；未做屏幕点击回归。证据：`/tmp/MiPlay-ButtonFocus-20261107/`、`/tmp/MiPlay-FocusEffect-Audit-20261107/results.txt`。
- **悬浮设置导航与原生窗口控制**（2026-11-07）：参考用户提供的 macOS 26 CSS，将带硬分栏线的 NavigationSplitView 改为 240pt 导航区和 560pt 内容区。导航使用四周 8pt 留白、18pt 圆角的单层原生 Liquid Glass 面板，保留 List 的选择、分组、滚动和键盘行为；右侧标题下方的硬分隔线一并移除。先让弹性内容忽略顶部安全区，再约束内容尺寸，实际原生窗口固定为 800×500，侧栏玻璃为 (8,8,224,484)、导航从 y=50 开始，避免标题栏额外留出底部空白。顶部预留拖动区，SettingsWindowChrome 仅移除 NSPanel 的 utilityWindow 外观标记，并使用透明的原生 unified/iconOnly 标题栏，让真实红绿灯恢复为 14pt、左上起点 19pt、中心间距 23pt，不重绘系统按钮、不改写按钮 frame。保留 UtilityWindow 的 key/main 身份、当前 Space 激活及点击主窗口关闭设置行为。构建及 14 项相关新闻/窗口回归通过，新增回归覆盖重复配置、窗口身份、原生按钮尺寸/位置及系统动作。测试：`/tmp/MiPlay-FloatingSettings-20261107/final-tests.xcresult`；原生几何探针及真实 UtilityWindow 集成验证：`/tmp/MiPlay-SettingsChrome-20261107/utility-window-natural-results.txt`。屏幕捕获工具仍不可用，未将离屏布局检查视为最终屏幕观感验证。
- **设置滚动内容不再覆盖标题**（2026-11-07）：在 SettingsDetailView 的共用 detailContent 边界增加显式裁剪，让通用、游戏、Wine 和关于页面的滚动内容始终限制在固定标题下方。保留原生滚动控件、表单间距、透明标题区域及新侧栏/窗口布局，不通过额外标题背景遮盖越界内容。原生长表单探针复现系统将滚动视图扩展到整窗 y=0…500；修复后裁剪祖先固定为标题下方 y=48…500，起始、中段和末端的有效可见区域均保持该边界，末项可完整滚入视口，窗口尺寸及侧栏布局不变。Debug arm64 构建通过；构建日志：`/tmp/MiPlay-SettingsScrollClip-20261107/build.log`；几何与裁剪验证：`/tmp/MiPlay-SettingsScroll-20261107/after-results.txt`。
- **游戏栏选中短线与拖动排序**（2026-11-07）：新增 `GameSelectionMarker`，3×20pt 短线按自身在背景画布中的位置取色，沿用主界面的明暗选择与反色边缘保护，拖动后采样区域同步移动；裸标记在增强对比度／降低透明度时保留真实背景取色并加轮廓。游戏图标支持拖动抬起与自动让位，独立草稿只在有效区域内松手时提交；设置按钮固定在底部，拖动不切换当前游戏，右键及辅助功能提供上移／下移操作。排序以稳定 GameType 标识写入 AppData，旧快照沿用目录顺序，忽略重复／未知项并自动追加新游戏。写入串行化，保存失败按修订号保护最新编辑，恢复最后成功保存的顺序；该顺序不改变游戏注册表、当前选择或素材预加载顺序。 拖出游戏区域松手或 Esc 可取消；Esc 使用仅拖动期间存在、限定当前 key window 的本地事件监听，避免 macOS 关闭键盘导航时 Button 无法取得焦点，并在结束／离开窗口时移除监听。Debug arm64 构建与 22 项相关回归通过；独立原生鼠标事件验证普通点击、正反拖动、拖出取消、极快拖动及其后点击均通过，本地 Esc 监听也通过取消与随后点击验证。测试产物：`/tmp/MiPlay-GameRail-20261107/completed-tests.xcresult`；交互证据：`/tmp/MiPlay-GameRail-Interaction-20261107/`。原生交互探针没有连接真实 AppData 或启动游戏，尚未核对完整主页的最终屏幕观感。
- **短线同步变色与配色缓存**（2026-11-08）：将选中短线从各游戏行移出，作为保持身份的单一 overlay；用侧栏原点、目标槽位与拖动偏移在同一次状态更新中计算位置及取色区域，不再等待短线移动后的 geometry 回调。填充色单独过渡，反色边缘立即使用目标配色，拖动位置保持跟手并尊重减少动态效果。AdaptiveBackgroundStyle 缓存并预热所有已加载游戏背景，暖缓存切换同步提供 snapshot，不先回落默认白色；切换及应用重新激活时后台核验文件版本。所有 snapshot.palette 调用共享每背景最多 256 个区域的线程安全缓存，按区域／视口／背景偏移区分；图片与 Theme 的缩略图内容及算法版本生成身份，后台从 ~/Library/Caches/MiPlay/BackgroundPalettes 读取并合并保存，最多 8 份背景，body 不进行磁盘 I/O。损坏、过时缓存忽略，失败不影响界面。Debug arm64 构建和 25 项相关回归通过，覆盖同一目标更新的取色、拖动位置补偿、暖缓存切换、并发复用、跨 sampler 恢复、图片与 Theme 失效及容量上限。测试：`/tmp/MiPlay-MarkerColors-20261108/tests.xcresult`。 原生 NSHostingView 动画探针在实际填充色和 offset 的动画作用域插入无布局影响的 AnimatableModifier，确认目标取色先于移动、颜色和位置在同一渲染帧开始插值；证据 `/tmp/MiPlay-MarkerMotion-20261108/`。这验证了真实 SwiftUI 动画时序，未将其当作完整主页屏幕像素或最终视觉验收。
- **组件设置统一三行与 LSFG 历史版本**（2026-11-08）：通用设置中的 DXMT、GPTK、LSFG 改为三个独立 Section，各只保留“版本、下载、导入”三行。三者统一使用 200pt 下拉菜单；DXMT 内置快照并入版本列表，移除单独回退／文件夹／在线下载控件；下载分别为 GitHub Releases、Apple Developer 过滤后的下载页面和 Lossless Scaling Steam 商品页链接。GPTK 保留 DMG／目录导入。LSFG 从已导入 DLL 的 PE RT_VERSION/VS_FIXEDFILEINFO 读取真实文件版本（当前用户文件为 3.2.2.0），不把运行库提交哈希冒充版本；旧着色器目录通过内容哈希验证后作为历史候选，切换重新运行 shader-check 并原子更新 shader.json，验证失败或提交前取消保持旧选择，不替换运行中游戏持有的文件。无版本资源明确标注，同版本不同文件用短内容标识区分。读取／扫描在后台完成，资源刷新有修订号保护；导入与版本切换互斥，取消不显示 CancellationError，提交后仍发布新状态。相关缺资源提示同步指向新分组。 Debug arm64 构建和 28 项组件／LSFG 回归通过（22 项本轮测试与 6 项既有着色器导入／预检回归）。原生 NSHostingView 对已安装、空列表、导入中、DXMT 保留内置回退四种状态验证：均为 3 个独立分组、9 行、3 个 200×24pt 菜单；设置行 42pt、导入按钮 60.5×24pt，无重叠或溢出。测试产物：`/tmp/MiPlay-ComponentSettings-20261108/`；布局证据：`/tmp/MiPlay-Components-20261108/`；DLL 只读版本探针：`/tmp/MiPlay-LSFGVersion-20261108/`。未导入或切换真实用户组件，也未启动游戏。
- **设置详情、截图目录与更新缓存收尾**（2026-11-08）：DXMT／GPTK／LSFG 下载链接与 Wine 来源使用相同的 URL 文本、单行中间截断和强调色样式。完整性入口及其进度／结果移入“游戏详情”，普通闲置状态移除空操作分组，更新恢复与重新授权仍在需要时显示。安装目录下方增加 ScreenShot 路径与访达入口；按书签解析真实位置并持有访问作用域，先保存刷新的目录授权，再打开已有截图目录；缺目录友好提示且不创建，非目录／权限／访达失败报错，取消不报错。更新成功登记、确认 committed journal、移除事务并同步磁盘后，再清理同游戏、同目标版本已归属的预下载整文件／差分分段及其清单状态；旧 hash marker 可由本次 journal 精确匹配，新 marker 兼容补充原始身份以识别同版本不同清单，未来版本及无法确认归属或存在路径异常的缓存保留。清理警告只记日志，不将成功更新反转为失败；未提交事务仍保留续装缓存。 Debug arm64 构建和 29 项相关回归已通过；新增缓存清理集成测试首次因临时目录的 /var 与 /private/var 表示差异失败，修正夹具使用 installer 的 canonicalDestination 后单独复测通过，生产归属检查未放松。覆盖截图授权／目录／取消、校验呈现、预下载续传、分批中断恢复、提交前保留、旧 marker 兼容、同目标旧清单与未用差分清理、未来／未知文件保留。原生布局探针验证 3 组下载链接仍为 9 行且无溢出，游戏详情在 7 种状态下只有一个完整性入口并显示进度／结果，截图入口位于安装目录之后，闲置时没有空操作组。测试：`/tmp/MiPlay-DetailsCleanup-20261108/`（`tests.xcresult` 与 `cleanup-verified.xcresult`）；布局：`/tmp/MiPlay-GameDetailLayout-20261108/`。所有文件操作测试均使用临时目录，未删除真实游戏缓存、打开真实访达或启动游戏。
- **共享组件入口集中到通用设置**（2026-11-07）：新增 ComponentsSettingsSection，统一展示 DXMT/GPTK 全局版本选择、导入和组件目录，以及 LSFG 内置运行组件状态和共享 lsfg-vk.dll 导入。各游戏页面保留后端选择、LSFG 开关/倍率/目标帧率/性能模式/光流设置，缺少资源时指向通用页；GPTK/LSFG 启动错误及文档指引同步更新。沿用原有导入器、校验、状态刷新、忙碌禁用及原生文件选择面板，无持久化迁移。DXMT 与 LSFG 运行组件随包提供，GPTK 需用户取得后导入；三者目前均无应用内直接下载或自动追新。 Debug arm64 构建及 10 项组件导入、版本选择和设置持久化回归通过；验证产物：`/tmp/MiPlay-SharedComponents-20261107/tests.xcresult`。本次未下载或导入用户组件，未操作真实游戏。
- **DXMT 在线版本与内置回退、GPTK 官方入口**（2026-11-07）：通用组件页增加 DXMT 在线版本列表、下载并使用、字节进度及取消，已安装版本继续独立选择；默认选中在线稳定版，预发布版明确标记，打开设置不自动联网。GitHub Releases API 最多取 100 项，403/429 或服务端错误时回退同仓库 Atom 与资产页最近 10 项，列表缓存 60 秒；仅接受匹配标签的 builtin tar 包及官方 CDN，按发布者摘要（若提供）和声明大小校验，严格审核归档路径/类型后仅提取固定 x86_64 文件，最终走既有不可变组件存储。新增 ensureBundledDXMTAvailable，仅保留内置快照、不修改当前选择，提供独立回退按钮；读取当前版本与历史列表分离，避免坏的旧版本遮住已成功回退的状态。下载由共享 ViewModel 持有，关闭设置不取消，进度用操作标识过滤；失败/提交前取消保旧，提交成功后迟到取消不让 UI 显示旧选择。GPTK 增加 Apple 官方网页 Link，DMG/目录导入保留。原生布局探针确认在线控件 260pt、GPTK 操作区 199.5pt，均在 300pt 控件区内，多行拆分和动态进度行布局正常；证据：`/tmp/MiPlay-ComponentRows-20261107/results.txt`。 最终 Debug arm64 构建及 29 项相关回归全部通过；真实网络测试在临时 Store 下载官方 v0.80（18,681,669 字节），发布者 SHA-256 匹配，完成安装、内置保留和显式回退，临时目录自动清理，未修改用户现有组件选择或运行真实游戏。测试：`/tmp/MiPlay-DXMTReleases-20261107/verified-tests.xcresult`。
- **设置窗口改为"点击主窗口即关闭"**：设置窗口通过 `SettingsWindowRegistrar`（`viewDidMoveToWindow`）把自身窗口注册给 `AppDelegate`；主窗口成为 key（点击任意位置、菜单切换等）时 `windowDidBecomeKey` 关闭设置窗口，其它窗口获得焦点时保持打开。回归测试 `testSettingsWindowClosesWhenMainWindowTakesFocus`（用记录型 NSWindow 断言只关闭设置窗口；测试窗口需 `isReleasedWhenClosed = false`，否则 `close()` 会与 ARC 冲突导致测试进程崩溃）。
- 回归测试同步更新（HUD 只注入 `MTL_HUD_ENABLED`，不再出现 ELEMENTS/SCALE）。

### 待上游/待用户确认

- 国服原神 7.1.0 的 WDFLDR 问题需上游 Wine 支持（WineHQ bug 49193）；届时把 `usesSteamCompatibilityStub` 置回 `false` 即可统一强制退出菜单条目。
- 启动耗时改善的端到端数字需要在用户实际点击「启动」后查看一次日志（应用内阶段无法用脚本触发；组件级耗时已实测记录在本节）。

## 2026-10-05 启动兼容链路（确保游戏可成功打开）

用户指令：检查代码并推进修改，至少确保真实游戏可以成功打开（反作弊退出可后续处理）。本次工作按用户指令优先原则直接实施，超出既有实现边界的事实记录在本节末尾的“待上游确认”中。

### 根因（真实启动探测结论）

在开发机（M1 Pro / macOS 27.2，托管 runtime `wine-crossover-11.0-1-signed`，共享 prefix）上对两款已安装游戏做了分步真实启动探测：

| 观察 | 结论 |
|---|---|
| Genshin（`YuanShen.exe`）直接经 `wine <exe>` 启动 | 加载 HoYoKProtect 内核驱动失败（`WDFLDR.SYS` 缺失，`ZwLoadDriver c0000142`）后立即退出（`initDriver Failed: Error [4,1114,0]`）。 |
| Genshin 经 Steam 兼容存根启动（`wine C:\windows\system32\steam.exe <exe>`） | 游戏不再尝试内核驱动路径，正常进入游戏画面（已截图，DXMT D3D11，58 FPS）。 |
| Genshin 在未打 DXMT 的 runtime 上用 wined3d 渲染 | Unity 图形初始化失败（`Failed to initialize graphics / InitializeEngineGraphics failed`）；DXMT 渲染层是必需组件。 |
| ZZZ（`ZenlessZoneZero.exe`）在 DXMT 且自带 `ZenlessZoneZero_Data/Plugins/x86_64/vulkan-1.dll` 存在时 | DXMT/Metal 初始化期间崩溃（`newComputePipelineStateWithDescriptor` 未识别 selector）。 |
| ZZZ 在 DXMT 且该 `vulkan-1.dll` 被移走后 | 正常打开（已截图，无崩溃；与 YAAGL 参照实现行为一致）。 |
| 启动文件移除清单（vulkan-1.dll、crashreport、upload_crash）中的 crashreport/upload_crash | 对“打开游戏”非必需（已 A/B 验证）；仅 bundled `vulkan-1.dll` 与 DXMT 冲突。 |

### 实现

- 新增 `MiPlay/Domain/Launch/LaunchCompatibilityEnvironment.swift`：启动前幂等暂存（staging），全部 best-effort，缺资产只上报不阻塞：
  1. 将游戏目录 `HoYoKProtect.sys` 复制到共享 prefix `system32`；
  2. 将 DXMT 渲染层（`d3d10core.dll` / `d3d11.dll` / `dxgi.dll` / `winemetal.dll` / `winemetal.so`）覆盖到托管 runtime（原始构建文件首次以 `.bak` 保留），并在 prefix `system32` 放置原始构建副本与 `nvapi64.dll` / `nvngx.dll`；
  3. 将游戏自带 `vulkan-1.dll` 移为 `.bak`（Genshin：`YuanShen_Data/Plugins/`；ZZZ：`ZenlessZoneZero_Data/Plugins/x86_64/`；HSR 路径按同模式，未验证）；
  4. Genshin 额外暂存 Steam 兼容存根（`steam64/32.exe`、`lsteamclient64/32.dll`）。
- `LaunchOrchestrator.launch` 在 spawn 前调用 staging，并输出 `launch.compatibility` 结构化事件（`stagedFileCount` / `missingAssetCount`）。
- 启动目标按游戏解析：Genshin → `C:\windows\system32\steam.exe <Z:\...\YuanShen.exe>`（无附加参数）；其余游戏 → 直接启动 exe（无附加参数）。所有游戏 exe 参数使用 `Z:` 形式。
- 启动环境新增：Genshin `WINEESYNC=1`，HSR/ZZZ `WINEMSYNC=1`，均附加 `GST_PLUGIN_FEATURE_RANK=atdec:MAX,avdec_h264:MAX`。
- 退出还原：`cleanup`、`monitorProcess`（进程退出后立即、不依赖状态提交）、`failLaunch`、`cancelAfterFailure` 均调用 `restoreStagedGameFiles()`，把暂存的游戏文件移回。DXMT 运行时补丁按设计保持（幂等复打），不做逐次还原。

### 运行时资产边界（待上游确认）

- staging 读取 `Application Support/MiPlay/RuntimeAssets/`：
  - `dxmt/`：`d3d10core.dll`、`d3d11.dll`、`dxgi.dll`、`winemetal.dll`、`winemetal.so`（DXMT v0.80，开发机来自用户既有 YAAGL 安装）。
  - `protonextras/`：`steam64.exe`、`steam32.exe`、`lsteamclient64.dll`、`lsteamclient32.dll`。
- 当前实现不下载、不校验这些资产；缺失时仅记录 `missingAssetCount` 并继续启动。托管获取（批准来源、校验、版本管理）属于 Research / Architecture 范围，未由本次实现自行决定。
- 应用（未沙盒的开发构建）对这些路径的读写已验证；签名/沙盒分发形态仍需后续验证。

### 验证

```text
xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -configuration Debug -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build
** BUILD SUCCEEDED **

xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -configuration Debug -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO test
Executed 98 tests, with 0 failures
** TEST SUCCEEDED **
```

新增 `WineSchedulerTests` 用例覆盖：DXMT 暂存与 `.bak` 原始文件保留、prefix 原始副本与 Steam 存根暂存、bundled `vulkan-1.dll` 移出与还原、Genshin Steam 启动形式、缺失资产清单去重上报、ZZZ 直接启动形式与 `WINEMSYNC` 环境。

- 真实启动探测证据（本次会话）：Genshin 窗口 `原神` 1728×1117，Metal HUD 显示 `DXMT D3D11 FL_11_1 654f547`、58.30 FPS；ZZZ 窗口 `绝区零`，DXMT 渲染无崩溃。
- 应用内 UI 触发启动的用户验证仍待执行（用户验证门禁）。

### 已知限制

- HSR 未安装，其 vulkan 相对路径与启动环境沿用同模式推断，未验证。
- 反作弊相关内核驱动加载在 Wine 下仍不可用（预期内）；Genshin 经 Steam 存根路径规避，ZZZ 路径下该失败被游戏容忍。
- `vulkan-1.dll` 暂存依赖游戏目录可写（security-scoped 授权范围内）。

### 2026-10-05 后续：数据目录丢失与重建（用户验证事件）

用户从 Xcode 直接运行应用（签名构建 = App Sandbox 生效）进行验证，观察到的是**沙盒容器世界**（`~/Library/Containers/SteveTan.MiPlay/Data/...`），与开发期非沙盒数据目录（`~/Library/Application Support/MiPlay`）互相独立；容器内没有托管 runtime、游戏和 RuntimeAssets。用户在容器世界触发的 Wine 安装以「任务参数无效: 解压失败: 固定 Wine binary …」结束（`TaskSchedulerScheduling.swift:172` 将 wine 流 `.failed(detail)` 包装为 `invalidRequest`；该失败事实会持久化在容器 taskHistory 中，是用户看到的消息来源）。

同一时段，非沙盒数据目录 `~/Library/Application Support/MiPlay` 被整体删除（不在废纸篓、沙盒应用无权限删除它、日志无删除证据；原因未定位）。本实现随后完成重建：

- 从官方 release 重新下载 `wine-crossover-11.0-1-osx64-signed.tar.xz`（456,021,524 B），按应用相同算法验证：12,637 条目、无越界条目、wrapper=`wine`、306 个符号链接 0 违规；以 `--strip-components 1` 解压到 `WineVersions/wine-crossover-11.0-1-signed/`；`bin/wine --version` 输出 `wine-11.0`。
- 以应用相同方式（`wine wineboot -u`、`WINEPREFIX=WinePrefixes/shared`）重建共享 prefix；`drive_c`、`dosdevices` 就绪（满足 `isSharedPrefixReady(at:)`）。
- 重新安置 RuntimeAssets（dxmt 5 项、protonextras 4 项）。
- 用户点击「安装并准备」时，`setupExistingManagedRuntimeIfPresent()` 会从本地已暂存文件完成 runtime/prefix 记录提交，无需重新下载；游戏目录授权需在应用内重新添加（书签不可重建）。

遗留项（本轮未解决）：
1. 沙盒运行的独立数据世界：容器内缺少 RuntimeAssets 的自供给机制，且游戏目录书签需在容器世界重新授予；当前产品形态下沙盒运行无法直接复用非沙盒环境。
2. 沙盒内 Wine 安装的历史失败未能取得确切失败点（容器受 TCC 保护不可读）；后续需在可复现环境内单独调查（候选：下载/解压/校验在沙盒下的行为）。
3. 非沙盒数据目录被删除的根因未定位；验证期间建议使用非沙盒构建（`CODE_SIGNING_ALLOWED=NO`），避免在 `~/Library/Application Support/MiPlay` 上做手工清理。

### 2026-10-05 决定：取消 App Sandbox（用户决策）

用户确认数据目录为其手动删除（为进行整流程测试），并提出“项目是否需要取消沙盒”。经分析后执行：`ENABLE_APP_SANDBOX` 由 YES 改为 **NO**（MiPlay target 的 Debug + Release 两个配置；项目无 `.entitlements` 文件，entitlements 由构建设置生成）。`ENABLE_HARDENED_RUNTIME = YES` 保持（Developer ID 公证需要）；其余 `ENABLE_*` 资源访问设置为惰性保留。

依据：
- 本产品形态（下载/执行第三方 Wine、启动 Windows 游戏、反作弊场景）不可能进入 Mac App Store；Developer ID 直接分发只要求 Hardened Runtime，不要求沙盒；同类产品（Whisky / CrossOver / YAAGL）均不使用沙盒。
- 沙盒造成容器/应用支持目录两套数据世界，开发、验证与诊断成本高（本次会话已受此影响：容器受 TCC 保护不可读、容器内安装失败无法复现）；非沙盒下 security-scoped bookmark 机制照常工作，无需架构改动。
- 上述遗留项 1、2 随该决策不再阻塞当前验证；保留为历史发现。若未来需要沙盒运行，需先解决 RuntimeAssets 自供给与沙盒内安装流程复现。

影响标注：该变更属于产品/架构层面的姿态调整（超出 Implementation 边界），当前为快速恢复验证而先行落地；正式流程上应由 Architecture 以修订/ADR 形式确认，并同步 Review/QA 中与“沙盒验证”相关的门禁项。验证环境已按非沙盒形态重建（runtime/prefix/RuntimeAssets）。

### 2026-10-05 修复：ZZZ 在 DXMT 下 1–3 分钟崩溃（Mac Driver 显示设置缺失）

用户经应用启动 ZZZ 后，进程以退出码 1 退出，应用按输出中的 `WDFLDR.SYS` 字样给出“HoYoKProtect/WDFLDR 内核驱动不兼容”诊断（该摘要只描述输出内容，掩盖了真实退出原因）。

定位（真实复现 + 对照）：
- 用与 LaunchOrchestrator 完全相同的命令复现：ZZZ + DXMT（winemetal 渲染层）+ bundled `vulkan-1.dll` 移出，进程在 1–3 分钟内崩溃，日志出现 `libc++abi: terminating due to uncaught exception of type NSException`（Metal 管线创建路径）。同配置 4/4 次复现均在 1–3 分钟内退出。
- 与本机参考实现（YAAGL）逐项对照：其 ZZZ 同日以相同 DXMT 配置稳定运行约 1 小时；唯一未对齐的环境事实是 **prefix 注册表 `HKCU\Software\Wine\Mac Driver\RetinaMode = y`**（参考实现每次启动都通过 `winedrv_config.bat` 设置；MiPlay 从未设置）。
- 对照实验：在共享 prefix 写入 `RetinaMode=y` 后重复同一复现命令（同 DXMT、同参数、同环境），游戏稳定运行 5 分 11 秒无崩溃、窗口正常渲染（超过此前全部崩溃窗口）。结论：`RetinaMode=y` 是该崩溃路径的必要环境事实（因果机制未完全解释，证据为对照实验）。

实现：
- `WineRuntimeProvider.prepareSharedPrefix` 在“已就绪”与“wineboot 完成”两条路径上均调用新增的 `applyManagedDisplaySettings`：幂等执行 `wine reg add "HKCU\Software\Wine\Mac Driver" /v RetinaMode /t REG_SZ /d y /f`（best-effort，失败仅记录 `wine.display.settings_failed` 警告）。该设置由 prefix 注册表持久化。

### 2026-10-05 修复：游戏退出后误报 recoveryRequired（`wineserver -k` 退出码 1）

- 事实：`wineserver -k` 在没有任何 server 运行时**确定返回退出码 1**（空 prefix 实测复现）。游戏退出后 wineserver 常已自行终止，此时 `shutdownSharedPrefix` 用 `launchAndWait` 将退出码 1 当作错误抛出 → `releaseSharedPrefixLease` 失败 → 退出状态提交被判为 `recoveryRequired`，并写入未解决的 processExit 恢复记录（还会阻塞后续 WineRuntimeSetup 入队）。
- 修复：`shutdownSharedPrefix` 改为接受退出码 0 或 1（且非信号终止），其余情况仍抛 `recoveryRequired`；错误文案改为 "managed wineserver -k 未确认"。

### 2026-10-05 清理：过时 UI 页面/组件与空目录

按用户指令检查 UI 层全部视图的引用矩阵（含私有视图逐文件扫描与 MiPlayTests 引用检查），移除已无任何引用的旧版设计遗留：

- `MiPlay/UI/MainWindow/BottomActionView.swift` —— 旧版主窗口底部操作区（仅剩自身 `#Preview` 引用；UI 设计文档中不存在该组件）。
- `MiPlay/UI/Components/StatusBadge.swift` —— 旧版游戏状态徽章（同上，未见于设计文档）。
- 空目录：`MiPlay/UI/GameInstallerWindow/`（GameInstaller 属延期概念）、`MiPlay/Resources/Logs/`、`MiPlay/Resources/GameLibrary/`（无代码或工程引用）。

未移除（经文档核对为现行设计）：`GameInfoHeaderView`、`CompatibilitySolutionView`、`PerformanceOptionView`、`LogAndActionView`、`SettingsDetailView`、`BackgroundScene` 子视图等（均在 `ui-component-tree.md` 现行组件树内且被实际使用）；`PrimaryButtonState` 等成员在其他使用方仍被引用，无孤儿成员。

### 2026-10-05 修复：切换游戏后恢复记录未刷新，启动被旧恢复事实拦截

用户经应用启动 ZZZ 时收到「任务需要恢复: 游戏存在未完成恢复事实: …（旧 processExit 记录详情）」：

- 链路：恢复事实是游戏范围的；`LibraryViewModel.selectGame(id:)` 未刷新 `recoveryRecords`，而启动时只为“上次选中的游戏”拉取记录。用户随后点击切换到 ZZZ 时，记录集合仍是旧值（不含 ZZZ 记录），`primaryButtonState` 据此返回可用的「重试启动」；点击后 `TaskScheduler.enqueue(.gameLaunch)` 按未完成恢复事实拒绝（`TaskScheduler.swift:230-237`），并把旧记录详情原样弹出。
- 修复：`selectGame(id:)` 在选中变更后刷新该游戏的恢复记录（展示与门禁一致：存在未完成记录时按钮为「需要恢复」，主窗口横幅提供「重试恢复」，其内部 `commitProcessExitRecovery` 重读校验后标记 resolved）。
- 说明：旧记录是修复前那次 `wineserver -k` 误判遗留下来的，需要在应用内走一次「重试恢复」才会清除（设计如此：恢复事实需用户确认）。
- 附带观察（未处理）：每次启动时，已定位游戏的版本检查后台任务都会失败（`VersionChecker metadata.version_check_started` 后 `task.terminal failed`），与本次问题无关，待后续单独排查。

### 2026-10-05 修复：背景视频经常不显示（播放器池不感知路径 + 缺静态垫底）

按用户指令检查背景素材全链路（HoyoPlay API → 下载 → ffmpeg 转码 → 内容寻址缓存 → 服务状态 → ViewModel 投影 → BackgroundScene/AVPlayer 播放），结论：

- 磁盘与转码链路健康：三款游戏缓存均含可解码的 `video.mp4`（以内置 ffmpeg 全量解码验证 exit=0），当日转码事件全部完成；当日无缓存清理（指纹 diff）、无背景组切换记录。ffmpeg 应用侧使用 bundle 内副本（无隔离属性，运行正常）。
- 播放层存在两个缺陷：
  1. `PlayerPool` 仅按 gameId 缓存播放器：视频路径变化（切换背景组、悬停预览、重新转码）时继续返回旧播放器；`PoolVideoView.updateNSView` 也从不更新 layer 的 player。后果：悬停预览永远显示旧视频；切换背景组后仍播旧视频；旧文件被清理后该层变黑且本会话无法恢复。
  2. 视频分支缺少静态垫底：视频未出帧或播放失败时直接露黑；且视频条目的 `BackgroundMedia.imagePath` 原先错误地指向 mp4 本身而非该组背景图。
- 修复：
  - `PlayerPool` 记录并比较 `videoPath`，路径变化时停止旧播放器并重建；`PoolVideoView.updateNSView` 在 player 实例变化时同步到 `AVPlayerLayer`。
  - `BackgroundMediaService` 新增 `backgroundStillImagePaths`/`getBackgroundStillImagePath(for:)`（`presentLoadedMedia` 时缓存当前组 `background.png` 路径）；`LibraryViewModel.refreshMediaPaths` 为视频条目填入静图路径；`BackgroundScene` 始终绘制静图、视频层叠加其上 → 首帧加载与失败播放不再黑屏。
  - 清理：移除 `MiPlay/Resources/ffmpeg` 的 `com.apple.quarantine`（此前直接执行该副本会挂起；bundle 副本无此属性，应用不受影响）。
- 回归测试：`testPlayerPoolRebuildsWhenVideoPathChanges`（同路径复用 / 路径变化重建 / 旧播放器停止）。
- 遗留观察（未处理）：三款游戏的 `BackgroundScene` 全部同时存活（ZStack + opacity 转场），非选中游戏也在解码视频；`loadMedia` 的缓存命中路径也会先进入 `.loading` 触发全屏遮罩。两者均为后续可选优化。

### 2026-10-05 修复：已安装游戏背景不显示（版本检查长期占用游戏生命周期资源键）

症状：重启应用后已安装的原神/绝区零无背景，未安装的星铁背景正常。

定位（任务调度层）：
- 启动时序：`LibraryViewModel.initialize` 先经 `scheduleAutomaticVersionChecks` 为已定位游戏入队 `versionCheck`，再为三款游戏入队 `backgroundMediaLoad`。
- `TaskScheduler.resourceKeys` 将 `versionCheck` 与 `backgroundMediaLoad` 都归入 `game:<id>:lifecycle`：版本检查先运行并独占该游戏键；本机实测其对原神 `pkg_version` 的 2743 个条目逐个计算 MD5，单次耗时约 4 分 36 秒（日志 08:12:57 开始 → 08:17:33 完成）。期间同游戏媒体加载排队等待 → 无背景；星铁无版本检查、媒体立即完成 → 背景正常。
- 次级缺陷：`LibraryViewModel.consume(event)` 仅在 `gameID == selectedGameId` 时调用 `refreshMediaPaths()`，非选中游戏的加载完成不会进入投影。

修复：
- `resourceKeys`：`versionCheck`/`integrityVerification` 改用独立域 `game:<id>:evidence`（只读证据扫描；其对游戏状态的提交由 GameRegistry actor 与状态机串行化）；`backgroundMediaLoad` 不再占用 per-game lifecycle 键（仅保留跨游戏串行的 `backgroundMedia` 键）。启动顺序在本次未调整：检查与媒体现在可并行，且不再阻塞启动任务。
- `LibraryViewModel.consume(event)`：媒体任务到达终态时无条件刷新整个媒体投影。
- 回归测试：`testReadOnlyEvidenceTasksDoNotBlockMediaOrLaunchResources`。
- 遗留（性能，未处理）：版本检查对全部 `pkg_version` 条目做 MD5 全量校验（原神约 4.5 分钟/次，每次启动触发，产生大量磁盘 I/O）。现已不阻塞媒体与启动；后续可考虑仅在存在对应 IntegrityManifest 映射时执行逐文件校验（当前无发布清单，逐文件校验结果不会改变版本证据冲突结论）。

### 2026-10-05 修复：切换背景组逻辑复查（动态模式忽略纯图组 + 快速切换竞态）

按用户指令复查"切换背景组"链路（圆点 UI → ViewModel → BackgroundMediaService 加载/解析 → 选中提交 → 投影 → 播放），发现并修复两个缺陷：

1. 动态模式下选中"无视频的组"会被静默替换：`loadDynamicMedia` 只认 `BACKGROUND_TYPE_VIDEO` 且 video.url 非空的组，与 `resolveCurrentBackgroundId`（尊重任意选中组）及缓存门槛不一致 —— 选中纯图组时会跳到"第一个视频组"播放，随后仍提交该纯图组的选择，显示与选中分叉。修复：`loadDynamicMedia` 先尊重显式选择 —— 选中组无可播放视频时走该组自己的图片路径（`loadBackgroundFromAPI` 本就优先选中组），仅在没有显式选择时才回退第一个视频组。
2. 快速连续切换的竞态：`selectBackgroundGroup` 在 `await loadMedia` 期间可能被新的切换取代；旧调用随后仍会提交或回滚（回滚会把内存选择写回旧值，与已持久化的新选择分叉）。修复：加载返回后校验选择仍属于本次调用，被取代则静默退出（由新调用负责提交与回滚）；两处回滚分支同样仅在选择仍属于本次调用时执行。
3. 回归测试：`testDynamicModeHonorsImageOnlySelectedGroup`（混合"视频组 + 纯图组"响应；选中纯图组后呈现该组图片、isVideo=false、静图路径一致）。

保留行为（经现有测试核对）：custom 模式下 `selectBackgroundGroup` 的"就绪即提交"契约不变（`testBackgroundGroupSelectionPersistsAndFailedSwitchKeepsPreviousGroup` 依赖该行为）。

### 2026-10-05 核查：背景资源解析 API 与下载/转码链路（用户观察：切换后才下载）

用线上真实数据（`getAllGameBasicInfo`）与真实素材对"解析 → 下载 → 转码 → 缓存"逐段验证：

1. 解析：线上响应与模型/分组逻辑一致 —— 原神 4 组、星铁 2 组、绝区零 1 组；`video.url` 为 webm、`background/theme.url` 为 webp、`type` 含 `BACKGROUND_TYPE_VIDEO` 与 `BACKGROUND_TYPE_UNSPECIFIED`（后者无视频无主题）。缓存目录只保留已加载组，符合"按需获取"设计。
2. 下载：资源直链（launcher-webstatic.mihoyo.com）返回 200，无需鉴权。`NetworkDownloadProvider` 非 2xx 走类型化失败且不落盘，成功才 move 到目标路径，含磁盘空间检查；失败不会污染缓存。
3. 转码：按应用参数用真实素材实测 —— webm(20MB)→h264 mp4 约 11s、webp→png 约 2s、下载约 10s；输出解码校验通过。单组完整成本约 23s，即"切换新组"时的等待来源。
4. 设计确认：悬停圆点的预览会写入同一份组缓存（`video.mp4`/`background.png`/`theme.png`），即"悬停即预热、点击秒切"；未悬停直接点击才会触发完整下载+转码。
5. 修复缺陷：转码原为 ffmpeg 直接写成品路径，且缓存门槛只查文件存在 —— 转码被中断（退出应用 / 120s 超时强杀）会留下半截成品被误判为有效缓存，之后该组永久黑背景且不自愈。现改为"写 `*.part` 临时文件 → 成功后删除旧成品并原子替换 → 任何失败路径清理临时文件"（视频与图片转码一致）；`hasSubCache` 同时拒收 0 字节文件。
6. 回归测试：`testTranscodeFailureLeavesNoPartialOutput`（假 ffmpeg 写半截后退出 1：成品与 `.part` 均不残留）、`testTranscodeSuccessReplacesOutputAtomically`（成功路径替换旧成品、无 `.part` 残留）、`testCacheGateRejectsZeroByteArtifacts`（0 字节缓存不被承认，写入有效内容后恢复）。`MediaTranscoder` 新增可注入 `ffmpegPath`（默认 nil ＝ 沿用 Bundle/系统路径），沿用 NetworkDownloadProvider 的可注入测试惯例。

### 2026-10-05 功能删减：移除背景组切换，固定使用解析到的第一个背景资源（用户指令；暂时性简化）

按用户指令「暂时简化逻辑，不再提供切换功能，改为每款游戏固定只下载解析到的第一个资源」实施：

1. 行为：每款游戏的背景固定为 API 解析列表中的**第一个可用条目**——`resolveCurrentBackgroundId` 不再依赖模式（原动态取首个视频组、静态取首个有图条目）与任何持久化选择；动态模式下首条目有可播放视频则走视频管线，否则展示其静态图（`loadDynamicMedia`、`loadBackgroundFromAPI` 同步简化）。首次加载仍只下载该条目素材；集合指纹变化时仍按 diff 清理缓存（该机制保留）。
2. 代码级删除：`getBackgroundGroups`、`selectBackgroundGroup`、`getSelectedBackgroundGroupID`、`previewBackgroundGroup`、`cancelBackgroundPreview`、`getBackgroundPreviewState`、`getBackgroundPreviewThemePath`、`loadPreviewMedia`、`previewThemePath`，及对应服务状态（`backgroundGroups`/`selectedBackgroundGroupIDs`/`backgroundGroupErrors`/`backgroundPreviewStates`/`backgroundPreviewThemePaths`）、类型（`BackgroundGroup`、`BackgroundPreviewState`）与 `loadSettings` 中的选择恢复逻辑。
3. ViewModel 删除：`backgroundGroups`、`selectedBackgroundGroupID`、`backgroundGroupError`、`backgroundPreviewStatus/Media`、`hoveredBackgroundGroupID`、`loadBackgroundGroups`、`start/endBackgroundPreview`、`projectBackgroundPreview`、`selectBackgroundGroup`、`effectiveBackgroundMedia`（改为直接使用 `backgroundMedia`）；UI（MainWindowScene）删除背景圆点控件、顶部悬停区、键盘焦点与 `BackgroundGroupButton`。
4. 持久化：`AppData.backgroundGroupSelections` 与 `PerGameSettings.selectedBackgroundGroupID` 字段移除；旧 AppData.json 中的多余键在解码时被忽略，重新编码后不再写出。
5. 测试：删除 5 个切换/预览用例；原「动态模式尊重纯图组选择」用例改为 `testBackgroundLoadsFirstParsedResource`（混合响应中纯图组位于首位、视频组缓存齐备也不得被选中；断言呈现首位条目、`isVideo=false`、静图路径一致）。结果：99 tests / 0 failures，应用重建。
6. 文档影响（**未同步，待该简化确定是否长期保留后走 UX/UI/架构阶段**）：`Docs/02-ux/ux-information-model.md`、`ux-state-flow.md`、`Docs/03-ui/ui-component-tree.md`、`ui-screen-inventory.md`、`ui-interaction-implementation.md`、`Docs/04-architecture/architecture-domain-model.md`、`architecture-service-contracts.md`、`architecture-adr.md`（I-1/I-2 与 ADR 019 中关于选中/预览的描述）仍描述已移除的能力。

### 2026-10-05 检查时机对齐 YAAGL：版本检查不再每次启动全量扫盘（用户指令）

现状核实：每次应用启动，`LibraryViewModel.scheduleAutomaticVersionChecks` 为每款已定位游戏排一次 `.versionCheck` 后台任务；`VersionChecker.readLocalEvidence` 无条件执行 `validatePkgVersionEntries`，对 `pkg_version` 全部条目逐文件做大小 + MD5 校验（原神 2743 条，实测 ≈4.5 分钟 I/O）；而该结果只有在配置了 `IntegrityManifest` 时才参与结论（conflicts 与 mapping 均被清单门控，生产未随包发布清单）——即当时是全量扫盘且不影响任何判定。启动路径中的 `PreLaunchValidator → FileIntegrityVerifier.verify` 同为清单门控，无清单时立即返回 unsupported，成本可忽略。

改动：`readLocalEvidence` 让逐文件校验只在 `integrityManifests[gameType] != nil` 时执行（`fileVerification: full / declaredOnly` 记入 `metadata.local_evidence` 日志字段）。与 YAAGL 时机对齐：常规版本检查只比较声明版本（毫秒级），全量文件校验属于更新/修复流程。对齐后本机原神路径的检查结论不变（本地 7.1.0 == 官方 7.1.0，渠道一致）。

回归测试：`testVersionCheckSkipsFullPkgValidationWithoutManifest`（无清单：条目指向缺失文件也不产生校验错误，证明未扫盘）、`testVersionCheckKeepsFullPkgValidationWhenManifestExists`（有清单：同一夹具必然产生校验错误并进入证据冲突，证明深度路径保留）。

遗留：更新/修复流程与"手动校验游戏文件"入口尚未实现；随包发布 `IntegrityManifest` 后应把"自动轻量 + 更新/手动深度"固化（当前清单存在时自动检查会恢复深度校验）。

### 2026-10-05 功能删减：移除游戏详情窗口（用户指令；精简第一步）

按用户指令删除 `GameDetailWindow`（兼容方案 / 性能选项 / 游戏信息 三标签页）：

1. 删除文件：`UI/GameDetailWindow/GameDetailWindowScene.swift`、`CompatibilitySolutionView.swift`、`PerformanceOptionView.swift`、`LogAndActionView.swift`、`UI/ViewModels/GameDetailViewModel.swift`，目录一并移除。
2. 场景：`MiPlayApp` 移除 `WindowGroup(id: "game-detail")`；仅服务该窗口的 17 个存储属性一并删除，构造图保留为 `init` 内局部值（仍供 `TaskScheduler` 与两个 ViewModel 初始化）。
3. 入口：主窗口移除「查看详情」按钮（`MainTaskFeedbackView.openDetails`）与 `.viewFix` 分支；`.viewFix` 为既有死分支（`primaryButtonState` 从不产生该状态，LaunchFailed 已映射为「重试启动」），故连同 `PrimaryAction.viewFix` 与 `performPrimaryAction` 分支一并删除。启动失败诊断文本保留在主窗口反馈区。
4. 保留：`SolutionEngine`（TaskScheduler 的 solutionApply/solutionRevert 仍用）与 `PerformanceOptionManager`（LaunchOrchestrator 启动参数仍用），相关测试不变。
5. 结果：101 tests / 0 failures，应用重建。
6. 现状说明：删除后「从 MiPlay 移除」无 UI 入口（详情窗口内按钮此前即为死按钮；选择栏 `onRemoveGame` 参数仍未被调用，`LibraryViewModel.removeGame` 仅测试可达）——该能力是否重新安置待定。
7. 文档影响（并入既有清单）：`Docs/03-ui/ui-component-tree.md`、`ui-visual-prompts.md`、`ui-view-responsibility.md`、`Docs/04-architecture/architecture-overview.md`（目录树/GameDetailViewModel）、`architecture-communication.md`、`Docs/08-qa/qa-rtm.md`（LaunchFailed → game-detail 行）仍描述该窗口。

### 2026-10-05 状态恢复全自动化 + 强制退出界面进程命名调查（用户反馈）

**自动恢复**（"状态的恢复应该是全自动完成的，而不是需要手动点击恢复"）：
1. `LibraryViewModel.refreshRecoveryRecords` 在加载未完成恢复事实后自动调用 `autoRecoverPendingRecords()`：仅处理 `processExit` / `restartReconciliation` 两类（bookmarkRefresh/metadata/wineRuntimeSetup 等其他类型仍由各自子系统负责）；每条记录每会话自动尝试一次（`autoRecoveryAttemptedRecordIDs`），成功后刷新游戏状态；失败只记 warning 并保留记录，主窗口「重试恢复」按钮降级为失败兜底。
2. 安全边界：`LaunchOrchestrator.retryProcessExitRecovery` 新增守卫——启动进行中（`currentLaunchProcessID != nil`）拒绝恢复，避免误释放当前启动持有的共享 prefix lease（手动按钮此前同样存在该风险）；VM 侧在 `launchProgress != nil` 时跳过，待启动任务终态后的下一次刷新再提交。
3. 回归测试：`testPendingProcessExitRecoveryCommitsAutomaticallyThroughViewModel`（`running` 状态游戏 + 未提交退出事实 → 只调用 `refreshGames()` 即自动提交为 `installed`、记录清空）；`TestSupport.SchedulerFixture` 增加 `launchOrchestrator`。结果：102 tests / 0 failures。

**强制退出界面命名调查**（"启动器与运行的游戏都显示为 miplay"）：
4. 实测结论：游戏的窗口进程在系统中注册名为 **"wine"**，其 executable path 固定为 runtime 的 `lib/wine/x86_64-unix/wine`。已证伪的包装方式（系统按 realpath 解析、wine loader 最终仍以规范路径运行）：bundle 内符号链接、hardlink + `WINEDLLPATH`、`WINELOADER` 指向 bundle、同目录改名副本、由 bundled 父进程启动。即：无法通过改名/包装让游戏进程自带名称。
5. 推断：用户观察到的 "miplay" 大概率来自**责任进程归属**（由 MiPlay 启动的进程被系统归入 MiPlay 名下）；本机探测环境无法完全复现，待用户截图确认。
6. 候选方案：正式 = 为每款游戏生成具名 `.app` bundle 并经 LaunchServices 启动（Whisky/CrossOver 做法，游戏以自己的名字与图标出现），代价是改造启动路径与进程监控（现依赖直接子进程捕获输出）；快速缓解 = 把启动器显示名改为「MiPlay 启动器」。

### 2026-10-05 实施（用户选定方案 B）：具名 app bundle + LaunchServices 启动

用户确认强制退出界面两行同名（完全相同的名字），选定方案 B。实现：

1. **GameLauncher 入口**（`Tools/GameLauncher/GameLauncher.c`，编译为 `MiPlay/Resources/GameLauncher`，通用二进制 50KB）：fork 后 exec 托管 runtime 的 wine；子进程继承重定向（`MIPLAY_LAUNCH_LOG`）与工作目录（`MIPLAY_LAUNCH_CWD`）；父进程 `waitpid` 后把退出事实写入 `MIPLAY_LAUNCH_STATUS`（`exit:<code>` / `signal:<sig>`）并以同码退出；启动时 `setpgid(0,0)` 自成进程组，供按组终止。独立验证：正常退出→`exit:7`、信号→`signal:9`、输出重定向 ✓。
2. **bundle 生成**（`LaunchCompatibilityEnvironment.prepareAppBundle`）：在 `<support>/MiPlay/LaunchApps/<EnglishName>.app` 幂等生成 `Contents/{Info.plist,MacOS/<EnglishName>,Resources/launch.log,launch.status}`；Info.plist 的 `CFBundleName/CFBundleDisplayName` = 游戏中文名（原神 / 崩坏：星穹铁道 / 绝区零），`CFBundleIdentifier` = `dev.miplay.game.<EnglishName>`。
3. **LaunchServices 启动**（新增 `Infrastructure/Process/ApplicationLauncher`）：`NSWorkspace.openApplication`（arguments + environment）→ 返回 pid；观测 = `kill(pid,0)` 轮询 + 读取状态/日志文件；终止 = `kill(-pid)` 进程组信号（实测：helper 为组长、游戏进程同组、按组终止后无残留）。
4. **编排器接线**（`LaunchOrchestrator`）：仅当托管 runtime 位于标准 `WineVersions/<fixedTag>` 且 bundle/入口可用时走 LS 路径（`activeApplication` 以会话 UUID 记账，复用既有 scopes/lease/recovery 语义）；LS 启动失败（无 pid）**自动回退**直接子进程路径，保证"游戏能开"优先；启动确认后不再对"立刻退出"重复判定，退出事实统一走 `monitorProcess`（`ApplicationLauncher.exitResult` 把缺失状态文件视为异常退出，避免误报正常退出）。
5. **实测**（本机真实 runtime + notepad + 真实 helper）：系统注册名为 **「原神」（bundleID dev.miplay.game.GenshinImpact）**；游戏进程与 helper 同进程组；`kill -TERM -<pid>` 后 helper 与 notepad 全部退出。
6. 结果：103 tests / 0 failures（新增 bundle 生成用例；启动用例走回退路径保持原契约），应用重建。
7. 已知限制：bundle 暂无自定义图标（Dock 显示通用应用图标，待做 Windows 图标提取）；若游戏退出时 helper 未及写入状态文件（如整组被强杀），退出事实按"异常退出"提交（安全侧）。

### 2026-10-05 实机验证：原神 / 绝区零 ≥2 分钟稳定运行 + 画面（含新 LS 启动路径）

按用户要求，用与编排器一致的参数（staging 后的 runtime/prefix、相同环境变量与启动调用）经**新的 bundle + LaunchServices 路径**实机启动两款游戏并截图：

1. 原神（Steam 桩 `C:\windows\system32\steam.exe` + `Z:\...\YuanShen.exe`、WINEESYNC=1、无需移文件）：40s / 140s 两次检查 helper 存活、进程数 1→7、**0 崩溃**；140s 截图为开放世界实机画面（角色/队伍/小地图/UID 正常渲染）。
2. 绝区零（直接 exe、WINEMSYNC=1、移开自带 `vulkan-1.dll` 并在结束后恢复）：40s / 140s helper 存活、9 个进程、**0 崩溃**；140s 截图为实机画面（角色/NPC/任务 HUD/60 FPS）。
3. 关键教训（已内建保证）：LS 启动必须携带**完整环境**——验证脚本起初只给最小环境，绝区零在 DXMT 下于 40s 内崩溃（`newComputePipelineStateWithDescriptor` 收到非 Metal 对象）；补全环境后同一路径 140s 稳定。编排器本身传入 `ProcessInfo.processInfo.environment` 全量环境 ✓；直接启动 + 完整环境的对照实验同样稳定。
4. 顺手清理：删除弃用的 `WineVersionScope` 及其 scope 版 `getInstalledVersions`（无生产调用），移除 `TaskScheduler` 中对弃用 `.wineVersionDownload` 的新增引用（该 case 保留仅用于旧任务解码）；修复 `ApplicationLauncher` 的 `init` 主线程隔离告警。构建告警清零。

### 2026-10-05 复测与渲染层策略调整：绝区零改用 wined3d（DXMT 概率性崩溃）

用户清掉旧 CrossOver 快捷方式后按要求复测，多次运行暴露出的真实分布：

1. **DXMT 对绝区零不可靠**：同参数连跑 3 次——2 次在 35s 崩于同一处（`-[__NSCFNumber/__NSTaggedDate newComputePipelineStateWithDescriptor:options:reflection:error:]`，DXMT 的 Metal 计算管线创建），1 次稳定 110s。
2. **wined3d 稳定**：把 runtime 渲染前端恢复为原版（`.bak`）后连跑 3 次，全部存活 110s、0 崩溃、画面正常（含复杂街景截图）。
3. **原神 DXMT 稳定**：连跑 3 次全部存活 110s、0 崩溃、日志 33–52KB（保持 DXMT 不变）。

**最终处置（用户硬性要求：所有游戏必须使用 DXMT，帧率比替代方案高约 20%，不可更改）**：

4. 撤回"绝区零改用 wined3d"的方案（代码与测试全部回退为全 DXMT；`WINEDEBUG=-d3d`、按游戏渲染策略均删除）。
5. **根因定位 = DXMT 构建回归**：原先手放的 DXMT 是 YAAGL 目录中的 9 月 15 日提交构建（`654f547`），比官方最新正式版 v0.80 更新；用官方 **v0.80**（GitHub Releases `dxmt-v0.80-builtin.tar.gz`）替换 `RuntimeAssets/dxmt` 后实测：**绝区零 3/3 稳定 110s（0 崩溃）+ 终验 140s 画面正常**，**原神 2/2 稳定 110s（0 崩溃）+ 画面正常**——崩溃是较新构建的回归，v0.80 修复，DXMT 渲染器保持不变。
6. 保留的有效改进：`GameLauncher` 输出日志 64MB 封顶（防任何调试通道洪泛）；崩溃诊断结论（`newComputePipelineStateWithDescriptor` 收到字符串对象 = DXMT 内部对象错乱，与游戏侧无关）。
7. 测试环境教训：连续测试时 `open`（不带 `-n`）可能只激活旧实例；上一轮遗留的游戏进程不会命中 `pkill -f WineVersions`，会污染下一轮观测（曾误报"helper 消失/空日志"）。产品路径用 `createsNewApplicationInstance=true`，不受影响。
8. 资产说明：`RuntimeAssets/dxmt` 现为官方 v0.80（x86_64-windows 三件套 + winemetal.dll/.so）；更早的 9 月构建仍保留在 YAAGL 目录（`~/Library/Application Support/Yaagl/dxmt`）可作对照。

### 2026-10-05 修复：背景素材无法显示（转码临时文件名破坏 ffmpeg 格式选择）

用户反馈"重新编译测试发现背景素材没有正常显示"。日志诊断：每次加载都以 `background.transcode.failed / processExitedAbnormally` 结束（MediaCache 因此全空，只剩指纹文件）。根因是此前的"转码原子提交"改动把临时输出写成 `<output>.part`（如 `video.mp4.part`）——**ffmpeg 依赖输出扩展名选择封装器/编码器**，该名字直接报 `Unable to choose an output format for 'v.mp4.part'; use a standard extension for the filename or specify the format manually`，导致所有视频/图片转码失败（当时验证用的是桩脚本，未能暴露该问题）。已用真实素材 + 应用内置 ffmpeg 复现（退出码 234）并确认修正写法可用。

修复与加固：

1. 临时输出改为 `<stem>.part.<ext>`（`video.part.mp4` / `background.part.png`），扩展名保持在末尾；由 `MediaTranscoder.temporaryOutputPath(for:)` 统一生成，原子替换与失败清理逻辑不变。
2. 测试加固：桩 ffmpeg 现在与真实 ffmpeg 一致——对无标准扩展名（`*.mp4`/`*.png`）的输出直接以 234 退出，该类回归今后会被用例抓住；两个转码用例补充临时文件（`video.part.mp4` / `background.part.png`）清理断言。结果：103 tests / 0 failures。
3. 端到端验证：重启应用后三款游戏转码全部 `completed`；MediaCache 三组目录各含 `video.mp4`（5–7MB）+ `background.png`（4.7–7.3MB）+ `theme.png`；应用窗口背景正常显示，且窗口背景区域两帧比对不同——确认**视频背景在播放**。

### 2026-10-05 优化：三款游戏的背景下载与转码改为并行（用户询问"依次还是并行"）

现状：`TaskSchedulerPersistence.resourceKeys` 给 `backgroundMediaLoad` 添加了跨游戏共享资源键 `backgroundMedia`，注释理由是"BackgroundMediaService 持有共享内存状态，串行以防并发修改"。实测冷缓存加载三款游戏总时长约 40 秒，且后两款游戏的加载被明显推迟。

改动：媒体加载改为 **per-game 资源键 `game:<id>:media`**，删除共享键。安全性依据：服务与缓存管理器都是 MainActor/actor 隔离，组目录、`mediaStates`、主题路径等状态均按游戏隔离；唯一共享的 API 元数据缓存是幂等写入（同值覆盖）。同一游戏的重复加载仍按 per-game 键去重，不同游戏互不阻塞。

实测（清空 MediaCache 后冷加载）：

| 版本 | 三款游戏加载起始 | 全部完成窗口 |
|---|---|---|
| 改前 | 18:36:07 仅原神 → 18:36:34 其余两款 | 约 40 秒 |
| 改后 | **18:42:45 三款同时开始** | **约 15 秒** |

回归测试：`testReadOnlyEvidenceTasksDoNotBlockMediaOrLaunchResources` 更新为断言 per-game 键（同一游戏去重、不同游戏互不阻塞）。结果：103 tests / 0 failures。冷加载后缓存完整（36MB，三组目录齐备），应用界面背景正常。

### 2026-10-05 调整：视频转码 preset `medium` → `slow`（用户要求提高参数）及耗时实测

`MediaTranscoder.transcodeWebMToMP4` 的 x264 preset 由 `medium` 提升为 `slow`（与既有文档注释"slow 使用更高压缩效率"一致；CRF 18 不变，同画质下输出更小）。

实测（真实素材 + 应用内置 ffmpeg）：

| 场景 | medium | slow | 变化 |
|---|---|---|---|
| 单个 14MB webm 转码（墙钟） | 4.32s | 5.79s | +34%（user 时间 28.7s → 39.3s） |
| 转码输出体积 | 5.98MB | 5.85MB | -2.3% |
| 应用冷缓存三游戏并行加载（含下载） | ~15s | ~20s | +5s（仅首次；之后为缓存命中，0 开销） |

结果：103 tests / 0 failures；缓存三组目录完备、背景正常。如需再高可用 `slower`/`veryslow`（每档预计再增加约 30–50% 转码时间）。

### 2026-10-06 实施（用户选定方案 B）：MetalFX 空间缩放（自定义系数）+ 移除高级设置

用户指令：采用调研方案 B（一个开关 + 自定义系数），并把设置里的「高级」区直接去掉。

1. **选项定义**（`PerformanceOptionManager.defaultOptions`，`metalfx_spatial_upscale`，三款游戏均适用、默认关闭）：`DXMT_METALFX_SPATIAL_SWAPCHAIN=1` 固定开关 + `valueEnvironmentVariables["DXMT_CONFIG"] = "d3d11.metalSpatialUpscaleFactor={value};"` 模板，系数默认 2。
2. **缺陷修复（方案 B 的阻塞点）**：`LaunchOrchestrator` 此前只应用 `option.environmentVariables`，**从未应用 `valueEnvironmentVariables`**——系数根本不会下发。现改为统一经 `PerformanceOption.launchEnvironment(for:)` 合并（固定变量 + 模板展开），并保留"后位选项覆盖同名变量"的语义。
3. **显示值 = 下发值**：环境模板改用 `displayValue`（归一化后）展开。此前界面读归一化值、启动读原始值，两者可能不一致；现在同一出口。区间 1.0–2.0（DXMT 定义），越界夹取、逗号小数可接受、两位小数归一化、缺失回落默认 2。
4. **界面**（`SettingsGameView`）：删除「高级」区（含"显示高级设置"确认弹窗与 metadata 证据视图：检查结果/时间/来源、`config.ini` 原始字段、`pkg_version` 条目、冲突明细）——该区纯读取展示，删除不影响版本检查与完整校验的既有投影（`integrityResultView`、`localVersion` 仍在）。参数输入只在含 `{value}` 模板的选项开启后出现：单行"系数"输入框 + 说明"系数 = 屏幕分辨率 ÷ 游戏内渲染分辨率（如游戏内 720p 输出到 1440p 用 2.0）"。
5. **新增领域/视图模型接口**：`PerformanceOptionManager.setValue(gameId:optionId:value:)`（带持久化与失败回滚）、`OptionError.invalidValue`、`PerformanceOption.parsedValue/normalizedValue/formattedValue/displayValue/requiresValue`；`SettingsViewModel.setPerformanceOptionValue/performanceOption/reportInvalidPerformanceParameter/reportParameterClamped`（复用设置窗口既有的错误弹窗）。
6. **输入语义**：不可解析（空/`abc`）→ 拒绝并提示，保留已保存值；越界（如 5）→ 夹取为 2 并提示实际生效值。两者都不会把非法系数写进启动环境。
7. **验证**：`xcodebuild test` = **111 tests / 0 failures**。新增用例：`testMetalFXOptionExpandsValueIntoLaunchEnvironment`（模板展开/越界与缺失值的下发结果）、`testLaunchEnvironmentMergesOptionsWithLaterOptionsWinning`、`testPerformanceOptionNormalizesFactorIntoSupportedRange`、`testMetalFXOptionValuePersistsPerGameAndAppliesToNextLaunch`（每游戏独立 + 重启后保留）、`testPerformanceOptionRejectsUnparsableValueAndKeepsPrevious`、`testSettingsViewModelPersistsMetalFXFactorAndReportsInvalidInput`。
8. **上游源码复核**（`References/dxmt`）：`Config::getUserConfig()` 按"配置文件 → `DXMT_CONFIG`（分号分隔）"顺序解析，环境变量同名项**优先生效**；`str::split` 忽略空段，故结尾分号可有可无。走 `DXMT_CONFIG` 而非 `DXMT_CONFIG_FILE` 可避免在共享 prefix 里铺配置文件。
9. **待实机验证**（需用户在游戏内配合）：游戏内设为 720p 左右 + 开关 + 系数 2.0，用 Metal HUD 对比开/关帧率，并肉眼检查 UI 文本锐度（空间放大无时域信息，细字会略软）。注意该接口不改变游戏渲染分辨率，盲开（游戏已按原生渲染仍设 2.0）只会放大到 2× 原生、无收益。
10. **文档影响**：调研笔记 `Docs/01-research/research-dxmt-metalfx-2026-10-05.md` 的集成方案已由本节落地；`Docs/08-qa/qa-rtm.md` 的 F-S-03 仍为 Pending（实机帧率结论未取得）。

#### 2026-10-06 复现并修复：三个开关点击后回弹（用户实测反馈）

用户反馈"在原神设置里点三个开关都没反应"。现场证据：`AppData.json` 在点击时刻被写入且原神三项均为 `true`，日志同一时刻没有任何游戏启动——即**写入成功、开关视觉回弹**，用户看到的是"点了没反应"。

根因（两层，都必须修）：

1. **异步持久化与 Toggle 读取时序冲突（主因）**：`Toggle` 的 setter 里用 `Task { await setPerformanceOption(...) }`，开关状态要等持久化完成才写进 `performanceOptions`。SwiftUI 在 setter 返回后会立刻重新读取绑定值，此时读到的仍是旧值 → 开关弹回原位。`@Observable` 随后的失效通知能否把它翻回来并不保证。
2. **绑定读的是构造期快照**：`PerformanceOptionRow` 的 `get` 用捕获的 `option.isEnabled`（行构造时的值），而非 ViewModel 当前值，进一步固化了回弹。

修复：`SettingsViewModel.applyPerformanceOptionChange(gameID:optionID:enabled:)` **同步**更新内存状态并返回是否被接受，持久化转入后台 `Task`；失败时回滚内存状态并报错（不再留下"界面显示已保存但磁盘没有"的状态）。行的绑定 `get` 改为读取 `settingsViewModel.performanceOption(gameID:optionID:)`。`setPerformanceOption` 保留为 await 版本供其他调用方使用。

回归测试：`testPerformanceOptionToggleAppliesSynchronouslyAndInvalidatesObservers` 精确复现 Toggle 时序——setter 返回后**立刻**读取必须是新值（否则回弹）、必须触发 `withObservationTracking` 失效（否则界面不重绘）、随后后台持久化必须落到磁盘。

验证：**112 tests / 0 failures**（独立 derivedData 路径）。注：`testPendingProcessExitRecoveryCommitsAutomaticallyThroughViewModel` 在整套运行时偶发失败（约 5 次全套中 2 次），单独运行必过，属既有测试隔离问题（与本次改动路径无关），未处理。

**仍未验证（需用户配合）**：三个开关的实际游戏内效果。注意它们都是**下次启动游戏时生效**，点击后应用内除 MetalFX 的「系数」输入框外没有任何即时反馈——这是设计如此，不是故障。

## 2026-08-28 I-1 / I-2 / I-3 / I-4 / I-5

### I-1 背景缓存指纹

- `BackgroundMediaService` 现在计算并持久化“API 背景集合指纹”到媒体缓存目录
  `.background-fingerprint.json`，内容包含 source identity、组顺序、每组图片/视频/
  theme 资源身份与版本，不包含 `selectedBackgroundGroupID` 或 hover 预览态。
- 只有已持久化指纹与当前 API 集合不一致时才执行 diff 清理：删除不再属于当前集合的组，
  或资源身份已变化的组缓存；未变化组保留。指纹缺失/读取失败时不执行破坏性清理。
- `lastCachedBackgroundIds` 用于启动时恢复上次显示的本地素材。远程背景选择和缓存失效仍由 API 集合决定。
- 背景检查在后台运行，主界面不等待下载或转码。新图片可用后立即切换，随后可切到已转码的视频；当前素材需要清理时，先保留可显示的本地副本，以便下载失败后继续使用。
- 背景热切换在新图片解码完成或新视频首帧可显示后开始。旧画面保留在下层，约 0.22 秒淡入新画面后才移除旧层；减少动态效果开启时直接切换静图。

### I-2/I-3 背景 hover 预览与圆点

- `BackgroundMediaService` 增加独立 `BackgroundPreviewState`：`idle`、
  `loading(groupID)`、`ready(...)`、`failed(...)`；预览加载走独立路径，不写 AppData，
  不改变 `selectedBackgroundGroupID`，也不触发缓存清理。
- 下载链路支持 Task 取消并传播到 URLSession；同一候选组重复 hover 复用已缓存或进行中加载。
- `LibraryViewModel` 暴露 hover 预览投影 `backgroundPreviewStatus`、
  `backgroundPreviewMedia` 和 `effectiveBackgroundMedia`，提交选择前会结束预览。
- 主界面圆点默认 `opacity 0` 且不参与点击，顶部 `40pt` 悬停区或键盘焦点显示；
  `top: 12pt`、命中框 `24 × 24pt`、间距 `10pt`，hover 圆点 `1.2x` 放大并高亮，
  选中/预览/加载/失败语义由结构化状态驱动；离开恢复当前选中组。

### I-4 统一 Wine runtime 与共享 prefix

- 产品固定使用 `wine-crossover-11.0-1-signed`；三款游戏共用同一个托管 Wine binary
  和 `WinePrefixes/shared` prefix。新的运行时解析不读取或写入 per-game Wine override。
- `AppData` 升级到 schema 4，新增 `managedWineRuntime` 与 `sharedWinePrefix`；旧的
  `selectedWineVersion`、`installedWineVersions`、`selectedWineSource` 和
  `wineVersionOverride` 字段仅作为迁移输入，迁移完成后清空，不覆盖统一 runtime。
- `WineVersionManager`、`WineRuntimeProvider`、`PreLaunchValidator` 与
  `LaunchOrchestrator` 均通过固定 runtime/shared prefix 的 readiness 和 lease 运行；
  Wine setup 只需下载、安装和初始化一次。共享 prefix 的并发占用由现有任务资源和
  prefix lease 共同保护。
- Settings 仅展示固定 runtime 的安装状态、进度、恢复状态和“此 Mac”信息；不再提供
  按游戏选择 Wine、版本删除或作用范围切换路径。

### I-5 此 Mac

- `SystemEnvironmentDetector` 从 IORegistry 读取系统提供的 machine name（如
  `MacBook Pro`），芯片使用 `machdep.cpu.brand_string`（如 `Apple M1 Pro`），
  内存格式化为可读文本（如 `16 GB`）；未知字段返回空字符串由 UI 显示“未知”。
- 通用设置页按“关于本机”层级展示机型、芯片、内存、macOS 版本四行，
  Wine 目标磁盘为独立只读行。

### 验证

```text
xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -destination 'platform=macOS' test
Executed 93 tests, with 0 failures
```

新增测试覆盖：背景组切换不删缓存、API 集合指纹变化才清理、指纹缺失不清理、
hover 预览不改持久化且不删缓存、旧 schema → schema 4 迁移、统一 runtime/shared prefix
解析、旧 per-game 设置不覆盖统一 runtime、删除保护和系统信息字段。

## Phase 6 Closure Status

| Issue | Current implementation and evidence | Boundary |
|---|---|---|
| P1-REV-003 | `GameRegistry` writes an independent `RecoveryGuard.<id>.json` when the AppData commit cannot be made, detects it after restart, blocks a new launch, and retries idempotently. A guard-only retry now appends a resolved recovery record to AppData, verifies the state and record after reread, and clears the guard last. | If both AppData and the independent guard location are genuinely unavailable, the process cannot create a durable fact; the app retains an in-memory recovery result and reports `recoveryRequired`. It never claims convergence. |
| P1-REV-004 | `GameLocation` is the only Domain resolution result. Stale refresh, scope start/stop pairing, writeback success, writeback failure, and no-`lastKnownPath` fallback are covered across Registry, integrity, version, preflight, and launch paths with injected resolver fixtures. Consumers do not publish a result until refreshed authorization is committed. | Resolver fixtures verify the contract without manufacturing platform bookmark bytes. A real stale bookmark requires a user-selected security-scoped URL. |
| P1-UV-003 | `pkg_version` is parsed as JSON Lines and all approved `remoteName`, `fileSize`, and `md5` fields are retained in `LocalEvidence`; `[General]` reads only the approved `config.ini` fields. Manifest, channel, local-version, remote-version, and unmapped-pkg evidence conflicts return `versionEvidenceConflict` without publishing a current/update result. | `pkg_version` and `config.ini` remain evidence, not an integrity or official-version substitute. No approved pkg-to-manifest mapping is present, so an unmapped pkg source is deliberately non-successful. |
| P1-02 | Production Domain callers use `GameLocation` and keep its security-scoped lease active. Path-only infrastructure seams are `internal` and are limited to tests/migration; no bare path is an authorization credential. | A real user-selected bookmark and signed Sandbox runtime still require user validation. |
| P1-04 | Wine readiness requires the fixed managed runtime record, approved source, executable binary, readable runtime, and the one shared prefix with `drive_c`; all supported games resolve to that same pair. | Prefix creation and real Wine execution require the external Wine artifact and a user-selected game. |
| P1-07 | `ManagedStaging` permits only canonical children of `WineVersions/.staging`; archive traversal, symlink escape, and cleanup escape are rejected. Cancellation and failure cleanup are idempotent across concurrent owners and preserve `recoveryRequired` for real failures. | Filesystem fixtures cover boundaries; a signed Sandbox build is still required for distribution validation. |
| P2-02 | Debug and Release arm64 cancellation matrix passes. URLSession cancellation, extraction cancellation, managed staging cleanup, and `cleanupVerified` are now deterministic; an actual cleanup failure remains `recoveryRequired`. | Tests use mock URLSession and temporary managed staging, not a real Release-signed network run. |
| P2-03 | Settings preserves `.notSelected`, `.notDownloaded`, `.prefixNotReady`, and `.error` instead of flattening readiness to `.notInstalled`; task events retain failed/cancelled/recovery states. | Real runtime and prefix states remain unavailable until a managed Wine artifact and game are supplied. |
| P2-05 | This document reports the current 93-test Debug result and separates unsigned build evidence from distribution signing evidence. | Review, QA, and Release agents must retain their own frozen status and external validation gates. |
| P1-REV-005 | Release asset HTTP failures retain typed 403/404/429/5xx semantics from URLSession through Wine download phases and Scheduler terminal errors. API metadata errors remain API-specific; asset failures cannot publish an installed result. | Mock HTTP fixtures cover asset 403, 404, 429, 503, API/asset separation, secure status logging, and Scheduler failed persistence. Real GitHub responses remain external validation. |
| P2-06 | The project still sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` for the application configurations. This implementation pass does not change the frozen architecture concurrency semantics. | Architecture review is required before changing the default isolation setting; no implementation-only reinterpretation is claimed. |

The current implementation closes the code-level P1 findings above. This is not a release approval: the user-validation and external-resource gates remain separate.

## Full Source File Split

This maintenance pass changes file organization only. Public symbols, actor isolation,
dependency injection, task state transitions, error/log semantics, persistence behavior,
and UI behavior remain unchanged. Cross-file implementation helpers are module-internal
where Swift requires a same-file `private` member to be shared by an extension; no new
external API was introduced.

| Original file | Before | Resulting responsibility files |
|---|---:|---|
| `Infrastructure/Wine/WineVersionDownloader.swift` | 1388 | `WineVersionDownloader.swift` (contract/catalog), `WineVersionDownloaderDownload.swift` (transfer/progress), `WineVersionDownloaderExtraction.swift` (cancel/extract), `WineVersionDownloaderFlow.swift` (lifecycle), `WineVersionDownloaderValidation.swift` (allowlist/staging cleanup); max 480 lines. |
| `Domain/Runtime/WineVersionManager.swift` | 1133 | `WineVersionManager.swift` (state/init), `WineVersionManagerCatalog.swift` (catalog/source), `WineVersionManagerReadiness.swift` (runtime/prefix gate), `WineVersionManagerInstalled.swift` (installed records), `WineVersionManagerDownload.swift` (download/recovery), `WineVersionModels.swift` (public models); max 328 lines. |
| `Domain/Game/GameRegistry.swift` | 1051 | `GameRegistry.swift` (actor/init), `GameRegistryLocation.swift` (authorized locations), `GameRegistryState.swift` (business facts), `GameRegistryModels.swift` (domain values); max 404 lines. |
| `Domain/Media/BackgroundMediaService.swift` | 817 | `BackgroundMediaService.swift` (state/init), `BackgroundMediaServiceModes.swift` (mode/loading), `BackgroundMediaServiceCache.swift` (cache), `BackgroundMediaModels.swift` (HoyoPlay contracts); max 449 lines. |
| `Domain/TaskScheduler/TaskScheduler.swift` | 803 | `TaskScheduler.swift` (actor/init), `TaskSchedulerScheduling.swift` (queue/execution), `TaskSchedulerPersistence.swift` (resources/commit/recovery), with existing `TaskSchedulerModels.swift`; max 377 lines for the actor file. |
| `Infrastructure/Process/ProcessManager.swift` | 653 | `ProcessManager.swift` (launch/contracts), `ProcessManagerWaiting.swift` (wait/termination requests), `ProcessManagerCompletion.swift` (completion/output); max 296 lines. |
| `Domain/Update/VersionChecker.swift` | 617 | `VersionChecker.swift` (authorized evidence comparison), `VersionCheckerModels.swift` (evidence/result contracts); max 455 lines. |
| `Infrastructure/Log/LogWriter.swift` | 566 | `LogWriter.swift` (actor storage/flush/export), `LogWriterModels.swift` (event/receipt/error contracts); max 479 lines. |
| `UI/ViewModels/LibraryViewModel.swift` | 543 | `LibraryViewModel.swift` (state/actions), `LibraryViewModelModels.swift` (action/progress contracts), `LibraryViewModelPresentation.swift` (derived overlay state); max 498 lines. |
| `UI/ViewModels/SettingsViewModel.swift` | 520 | `SettingsViewModel.swift` (settings/task projection), `SettingsViewModelModels.swift` (Wine/about contracts); max 478 lines. |
| `Infrastructure/Persistence/PersistenceStore.swift` | 504 | `PersistenceStore.swift` (JSON/atomic recovery), `PersistenceStoreModels.swift` (load/recovery/error contracts); max 459 lines. |
| `MiPlayTests/MiPlayCoreTests.swift` | 2651 | `ProcessAndLoggingTests.swift`, `PersistenceMetadataTests.swift`, `WineNetworkTests.swift`, `GameDomainTests.swift`, `SchedulerRecoveryTests.swift`, `BookmarkLaunchTests.swift`, `WineSchedulerTests.swift`, `UIReadinessTests.swift`, and `TestSupport.swift`; max 431 lines. `MiPlayCoreTests.swift` remains the 4-line XCTest discovery anchor. |

All files under `MiPlay/**/*.swift` and `MiPlayTests/**/*.swift` were recounted with
`wc -l`; the maximum is 498 and no file exceeds 500 lines. The MiPlay target uses
`PBXFileSystemSynchronizedRootGroup`, so production split files are automatic members.
The explicit MiPlayTests target now has PBXFileReference, PBXBuildFile, group-child, and
Sources-phase entries for all nine added test files. `xcodebuild -list` reports both
`MiPlay` and `MiPlayTests` targets.

## Implemented P0/P1 Paths

| Area | Implemented behavior |
|---|---|
| ProcessManager | Actor-owned process table, one completion path, concurrent stdout/stderr collection, timeout termination, SIGKILL fallback, cancellation, and termination confirmation. |
| Wine launch | `Process.executableURL` is the selected Wine binary; the game executable is an argument. `WINEPREFIX` and DLL override environment values are injected. `wineboot -u` is verified by checking `drive_c`. |
| Scoped authorization | User-selected directories are represented by security-scoped bookmarks. Stale bookmarks are refreshed. Launch keeps the scope alive until process exit or confirmed cleanup. Legacy path-only records remain `migrationRequired` and are never used as authorization. |
| Launch state | `Launching` is committed before side effects, `Running` and launch time are committed only after `waitUntilRunning`, and persistence or cleanup failures return explicit failure/recovery results. |
| Integrity | Versioned JSON manifests are loaded from `IntegrityManifests` or injected test fixtures. The manifest game and version must match the known game fact, and every manifest entry is hashed. Missing or unverifiable manifest returns `IntegrityUnsupported`; file existence alone never passes. |
| Version check | Local version is read from the authorized install directory and compared with the configured official HoyoPlay `getGameBranches` response (or injected test evidence). Missing remote configuration is an explicit error. No update is performed. |
| Task scheduling | Launch, integrity, version, solution apply, and solution revert call their Domain services. Resource conflicts remain `pending`; only invalid requests are rejected. Task phase, outcome, errors, recovery, start/end times and progress are persisted and emitted through streams. |
| Wine task lifecycle | Wine downloads use one `TaskReceipt` and the `wineRuntime` resource key. A download, install, and persistence commit are separate facts. URLSession, extraction, cancellation, staging cleanup, interrupted-task recovery, and retry/recovery-required states are propagated through Scheduler events. Settings consumes the same event and progress streams. |
| Task recovery | Pending/running records from a previous process are converted to interrupted failures and the repaired result is written back. If that write fails, a `recoveryRequired` event is emitted. No side-effect task is replayed automatically. |
| Exit and bookmark recovery | Process termination is recorded separately from the final game state. Registry/persistence failures retain a retryable recovery fact and never leave an unexplained `Running` projection. Every domain location consumer resolves the bookmark through `GameLocation`; stale bookmark refreshes are written back immediately, while write failure or revoked authorization returns an explicit migration/recovery state. |
| UI contract | Game and Settings entries are standard `Button` controls with stable `64pt` hit frames, fixed `56pt` glass, `12pt` rail spacing, glyph-only hover/selection transforms, a fixed `220 x 64pt` primary action, task/recovery accessibility semantics, and Settings-window centering clamped to `visibleFrame`. |
| AppData | Schema checking, legacy migration, `.bak` creation, corruption diagnostics, backup restore, atomic replacement and post-write decode verification are implemented. Corrupt input is copied to a unique diagnostic file and is never replaced with defaults. |
| ViewModels | Library and detail view models consume ordered scheduler events. Progress is optional and reflects real phases; no fixed percentage is used. |
| Structured diagnostics | `LogWriter` is the single structured event boundary. App initialization, bookmark/scope/writeback, Wine catalog/API/HTTP/download/cancel/verify/extract/cleanup/readiness, scheduler receipt/resource/recovery, process lifecycle, metadata evidence, persistence and background-media transitions carry operation/task/game context. Events are sanitized before OSLog, memory, file flush and export. Flush retains uncommitted batches on failure; export flushes first and returns only redacted JSONL. |
| XCTest | `MiPlayTests` covers process output/exit/timeout/cancellation, duplicate waiter rejection, AppData corruption/backup/migration, manifest verification/version matching, version comparison, metadata evidence conflicts, Wine receipt/resource conflict, API 403/429, asset 403/404/429/5xx, non-HTTP and missing download responses, asset allowlist and unapproved redirect rejection, cancellation and staging cleanup, interrupted-task recovery, process-exit recovery after persistence failure, Wine persistence-failure retry, legacy per-game Wine settings being ignored by unified runtime resolution, and background-group selection rollback. |

## Intentional Runtime Refusals

These are explicit capability failures, not success stubs:

1. The repository has no production `IntegrityManifests/*.json`; real game launch and integrity verification therefore return `IntegrityUnsupported`.
2. The repository has no signed system-modification helper/XPC service and no trusted replacement DLL resources. Published compatibility solutions remain visible for diagnostics, but `SolutionEngine` refuses before side effects and never returns `Applied`.
3. Production version checks use the official mainland HoyoPlay branches endpoint for the supported game IDs. This supplies version-notification evidence only; it is not a game-file integrity manifest and does not perform updates. Region-specific launcher IDs and full game update manifests remain outside the current implementation.
4. A MiPlay-managed Wine distribution and user-authorized game installations are present on the development machine, but the real launch probe is not a product success claim: Genshin exits with `WDFLDR.SYS`/`HoYoProtect` failures under Wine, while Zenless Zone Zero remains in D3D12 initialization during the probe. The app reports process-confirmed failure or timeout rather than manufacturing a successful game state.
5. No system Wine, Whisky, CrossOver installation, or user-supplied runtime path is detected, imported, selected, or used. Only a MiPlay-managed Wine artifact that passes the source and installation gates can be used; no unapproved GitHub mirror is an implicit fallback.

## Task 4 Logging Evidence

- Wine download and install events now retain the approved `wineTag` through download, response, verification, extraction, cancellation and installation commit.
- Cancellation publishes `cancelled` only after cleanup is confirmed. A cleanup failure publishes `recoveryRequired` with `cancellationUnconfirmed` and `cleanupVerified=false`; the manager applies the same rule to staging and final-install cleanup.
- Disk preflight, missing HTTP response, rejected redirect, integrity cleanup, archive cleanup and extraction cleanup failures each have a structured terminal event. Sensitive paths and URLs remain outside event fields and are redacted by the LogWriter boundary.
- Legacy logging calls are retained only as compatibility shims: their localized message/details are discarded before the event reaches OSLog, memory, file flush or export. Critical download, extraction, background API and media-transcode paths use stable structured message codes instead of interpolated paths or URLs.
- Log rotation strictly retains `miplay.log` plus three backups. Flush failures keep the uncommitted actor batch for retry; the failure fixture verifies that a directory write failure cannot silently discard the batch.
- [`log-export-sample.jsonl`](./log-export-sample.jsonl) is a safe export example. It contains no token, bookmark data, user path, command, stdout/stderr or query-bearing URL.

## Known Platform Limits

- The application uses App Sandbox with a user-selected read/write game-directory bookmark. A game directory must be selected by the user and represented by a valid bookmark. Stale refresh and persistence write-back are covered by injected resolver fixtures; consumers are gated on the committed location.
- Path-based infrastructure entry points used by tests and legacy migration are module-internal. Production Domain callers resolve `GameLocation` and keep its scope active before passing a derived path to infrastructure; a bare path is not a user authorization credential.
- System paths such as `/etc/hosts` and `/etc/hostname` are outside the game bookmark. They are not modified from the app process.
- Applying system-level compatibility changes requires a signed, reviewed helper with a narrow protocol and user approval. Adding one is an Architecture/Infrastructure change, not an implementation fallback.
- Manifest and trusted patch assets must come from the release resource pipeline. They must not be fabricated from the current executable or downloaded without an integrity contract.

## Verification

Executed on the local arm64 Mac with Xcode 27 beta and macOS deployment target 26:

```text
xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -sdk macosx -configuration Debug -destination 'platform=macOS,arch=arm64' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
** BUILD SUCCEEDED **

xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -sdk macosx -configuration Release -destination 'platform=macOS,arch=arm64' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
** BUILD SUCCEEDED **

xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -configuration Debug -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO test
Executed 93 tests, with 0 failures
** TEST SUCCEEDED **

xcodebuild -project MiPlay.xcodeproj -scheme MiPlay -configuration Release -destination 'platform=macOS,arch=arm64' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO test
Executed 93 tests, with 0 failures
** TEST SUCCEEDED **

The focused Phase 6 tests include restart recovery after AppData failure, guard-only retry, stale bookmark refresh/writeback failure, revoked-access and reauthorization state transitions, scope pairing, manifest/config/pkg evidence conflicts, Wine API and asset HTTP error separation (403/404/429/5xx), Wine cancellation/cleanup, managed staging traversal and symlink rejection, non-HTTP and missing download responses, unapproved redirect rejection, prefix readiness, Settings readiness projection, structured log sanitization/legacy-text isolation/flush retry/export/rotation and the Wine-binary launch fixture. No Swift 6 correctness warnings were emitted; the Release build still reports the platform `CC_MD5` deprecation described below.
```

The Swift implementation has no Swift 6 correctness warnings. The remaining compiler warnings are intentional compatibility/deprecation notices: legacy Wine scope/task names, the platform SDK deprecation for CommonCrypto `CC_MD5` (required only to interpret `pkg_version` evidence), and Xcode's optional AppIntents metadata notice. The development machine has a MiPlay-managed Wine runtime/shared prefix and user-owned Genshin Impact and Zenless Zone Zero executables, but a real launch is not claimed as successful: the Genshin probe exits with `WDFLDR.SYS`/`HoYoProtect` failures, while the Zenless Zone Zero probe remains in D3D12 initialization until terminated. MiPlay preserves those outcomes as process failure/timeout facts rather than downgrading them to a false success.

The Release verification above is an unsigned arm64 build/test run. A separate Debug app bundle passed `codesign --verify --deep --strict`; its entitlements contain App Sandbox, user-selected read/write access, outgoing network access, and the debug task-allow entitlement. No distribution signature or notarization is claimed. The project contains no incoming-network or Bluetooth entitlement; the network capability used by the product remains limited to outgoing URLSession requests. `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` remains an Architecture follow-up, not a hidden implementation change.

## Traceability

- `ProcessManager.swift`: Architecture Service Contract / ADR 003.
- `GameFileSystemRepository.swift`, `GameLocation.swift`: bookmark communication / ADR 004.
- `LaunchOrchestrator.swift`: launch confirmation / ADR 007.
- `TaskScheduler.swift`: task queue / ADR 008.
- `PersistenceStore.swift`, `AppData.swift`: recovery and atomic persistence / ADR 009.
- `SolutionEngine.swift`: backup/apply/rollback boundary / ADR 010.
- `FileIntegrityVerifier.swift`: manifest-based integrity result contract.
- `VersionChecker.swift`: VersionCheck task contract.
- `MiPlayTests/ProcessAndLoggingTests.swift`, `PersistenceMetadataTests.swift`, `WineNetworkTests.swift`, `GameDomainTests.swift`, `SchedulerRecoveryTests.swift`, `BookmarkLaunchTests.swift`, `WineSchedulerTests.swift`, `UIReadinessTests.swift`, and `TestSupport.swift`: split XCTest coverage and shared fixtures; `MiPlayCoreTests.swift` remains the XCTest discovery anchor.

## UI 优化（2026-10-08）

本轮修改四个既有 UI 文件，并新增 `UI/MainWindow/MainTaskFeedbackView.swift`。任务反馈从主场景抽出，增加局部内容材质、百分比与恢复详情；主按钮增加按既有 action 映射的符号；游戏栏增加独立选中标记、辅助技术选择 trait 和减少动态效果支持；图标 URL 失效时清除旧图标，恢复 fallback。设置侧栏分组，详情增加标题与页面 identity。

不增加领域事件、持久化字段或业务状态。保留工作区先前未提交修改；本轮没有提交 Git。完整范围、决策和截图见 [UI 修订](../03-ui/ui-revision-2026-10-08.md)，验证记录见 `QAArtifacts/UI-Optimization-20261008/`。

## 原生 UI 审查与实施（2026-10-09）

移除图标自定义 spring/缩放/brightness 和多余 hover 状态；标准 Button 增加系统 focusable 与 Space/Return key-down 路由。目录定位使用 NSOpenPanel 原生 Sheet；准备遮罩隔离底层输入并修复白底在 Dark Mode 的语义前景。

背景与官方图标通过 task(id:) 后台读取 Data；背景/主题统一图片视图，播放器创建/播放移出 body，非选中/非 active/Reduce Motion 时暂停。删除无引用 GameInformationView 空存根和未使用的 onRemoveGame UI 参数；领域删除能力未改。设置删除副标题及重复 frame，精简说明，完善 Toggle label/hint。未修改领域、ViewModel、Infrastructure 或持久化格式。

最终 Debug arm64 137 tests / 0 failures；详细文件、风险及证据见 [原生 UI 审查](../03-ui/ui-native-review-2026-10-09.md)。

## 2026-10-09 背景几何局部回退

恢复 BackgroundView 的固定 1280 × 688pt frame，移除新增 clipped。背景/视频/theme 的 -16pt 偏移是用户基于 720 总高度、隐藏 titlebar 和 688 内容区居中关系测得的补偿，保持不变。不得将该值作为无依据的装饰偏移清理。此回退仅涉及背景布局，详见 [原生 UI 审查修订](../03-ui/ui-native-review-2026-10-09.md)。

## 2026-11-20 崩铁首帧恢复网络

崩铁启动的临时断网窗口采用首个 Metal drawable 实际呈现信号来决定恢复时机。用户录像观察到绝区零的非黑首帧比 Metal HUD 出现迟约 0.7–0.8 秒，因此曾将最初的 1 秒延迟调整为 2 秒，为黑屏到 Logo 的过渡留出余量；该观察尚未在崩铁上验证。随后考虑网络服务恢复后本身需要重连，当前默认试用 0 秒延迟。DXMT 与 GPTK 共用 Wine 的 `WineMetalLayer`；通过 `addPresentedHandler:` 和有效的 `presentedTime` 记录首帧，不依赖 Metal HUD，不以获取 drawable 代替呈现成功。信号只由当前游戏的实际 PE 进程产生，并通过每次启动独立的临时路径传递。

独立的网络辅助进程验证首帧标记后按策略请求恢复：默认立即请求恢复，有正延迟时开始一次性倒计时，后续帧不重置计时。没有有效信号时仍在确认断网后最多 30 秒请求恢复；取消或启动失败时立即请求恢复。恢复只重新启用本次禁用的网络服务。这里检测的是首次显示帧，不能判断帧内是否已经出现 Logo；与游戏 Logo 的实际时间关系需实机复测。

原生隔离测试覆盖未呈现/丢弃帧、重复回调、信号写入失败重试，以及首帧延迟恢复、异常标记忽略、取消和超时恢复。测试后端不操作真实网络服务。

首次接入验证：Xcode 全套 516 项中 501 项通过、15 项跳过、0 失败；网络辅助隔离测试 12 项、GameLauncher 测试 6 项及首帧测试 5 项（含真实原生 Metal 窗口）均通过。构建产物内的 Wine 窗口组件和启动器与源码资源一致，App 与原生组件通过严格签名验证。本轮未启动真实游戏或断开系统网络。

延迟调整为 2 秒后：网络辅助 12 项隔离测试、Swift 网络窗口 4 项测试再次通过，Xcode 构建及 App 严格签名验证通过；授权提示的中英日韩法文本已同步更新。

### 可复用断网启动组件

断网启动由 `GameLaunchNetworkWindow` 统一负责，不绑定游戏名称、启动器路线或替换 DLL。`LaunchCompatibilityEnvironment.GameLaunchProfile.networkWindow` 选择策略：`nil` 表示无需断网，`.standard` 为最多 30 秒、收到首帧信号后立即请求恢复（0 秒延迟），也可配置 `Policy(maximumDurationSeconds: 45, firstFrameDelaySeconds: 1.5)`。目前仅崩铁使用 `.standard`；新游戏只需在启动配置中选择策略，会话无需新增游戏类型判断。

组件封装系统授权、每次启动独立的控制目录、首帧环境变量和幂等停止请求。原生辅助接受 `--duration` 与 `--first-frame-delay`，总时限与首帧延迟各自有上限，取较早的恢复时点；授权提示随游戏名称和策略生成。取消、启动失败、游戏退出均请求恢复，App 异常退出后仍由独立辅助进程兜底。控制目录的清理时间跟随最大断网时长，避免自定义长时限时提前移除信号路径。

授权等待期间取消时立即写入停止标记。迟到获准的辅助进程在新事务及禁用服务前检查停止请求，避免取消后短暂断网，同时仍恢复先前崩溃遗留的网络事务。原生命令行解析也会拒绝缺值参数，避免空指针崩溃。

抽取后验证：Xcode 全套 520 项中 505 项通过、15 项跳过、0 失败，包含 8 项通用窗口测试、游戏配置和崩铁会话恢复；原生辅助 18 项隔离测试通过，覆盖自定义延迟、总时限优先、参数边界及取消时未尝试禁用网络。未执行真实断网或启动实际游戏。

考虑到重新启用网络服务后还需要重连，默认首帧延迟现调整为 0 秒试用：收到有效呈现信号后立即请求恢复，不再额外等待；没有首帧信号仍最多断网 30 秒。Swift 策略与原生辅助均允许零延迟，负值及非有限值继续拒绝；原先的正延迟仍可按游戏策略配置。

零延迟验证：19 项原生隔离测试、10 项相关 Swift 测试全部通过；App 构建和严格签名验证通过，打包的辅助组件确认接受零延迟。未实际断网或启动游戏。

### 修复代理 TUN 环境下的离线确认

14:32 与 14:33 的崩铁启动记录中，Wine 准备完成后网络辅助等待约 8 秒并报告 `prepare failed`，随后 `restored completed`；没有新的游戏进程创建记录，游戏启动日志仍是此前正常退出的会话。退出码 1 来自网络辅助授权命令，原先被错误归因为游戏异常退出，和首帧后的零延迟恢复没有直接关系。

只读诊断发现，旧的公共 IP Reachability 判据经代理 TUN 虚拟路由仍显示可达，而 Network.framework 的全局路径监测识别的是实际 Wi-Fi 出口。离线确认现改用工作进程内的 `nw_path_monitor`，只有路径明确为 `unsatisfied` 且本次原启用的 SC 网络服务均已禁用才放行；未知、有可用路径或需要建立连接的状态不视为离线。继续保留 8 秒确认期限及失败回滚，并记录失败阶段、路径状态和服务禁用状态，避免仅有含混的退出码。

网络准备失败以独立的 `PreparationError` 传递，用户提示与 `launch.network_window` 失败事件明确指出网络准备阶段；日志仅保留退出码等结构化证据，不传播授权命令的原始输出。取消、文件恢复和首帧零延迟策略保持原有行为。

验证：24 项原生隔离测试通过；Xcode 全套 521 项中 506 项通过、15 项跳过、0 失败，包含网络辅助退出码 1 的归因、无实际游戏进程创建、日志字段以及启动文件恢复。App 与辅助组件严格签名验证通过，打包的辅助组件确认链接新的路径监测 API。仅执行只读网络诊断与隔离测试，未实际断网或启动游戏；当前代理环境下的真实启动需要重新构建后复测。

### 崩铁 DualSense 视角持续上转的兼容配置

运行中的崩铁在手柄平放、摇杆松开时持续向上转视角，用户断开手柄后停止，重连后恢复正常。异常期间通过非独占 IOHID 采集 10 秒原始输入：621 个 0x31 报告，右摇杆 Y 为 129–130，陀螺仪偏移很小。游戏使用 InControl 1.8.8 的 DirectInput，异常前为 USB 触觉桥接的 15 按钮设备，重连后是原始蓝牙的 14 按钮设备。通过已连接的 Wine server socket 执行仅查询的临时探针，确认恢复后的 HID/DirectInput 右摇杆居中，四个 XInput 槽位均未连接。没有向游戏或手柄发送输出，也没有关闭或重启游戏及 Wine 服务。

初始异常的 Windows 侧输入值未保留，无法把具体故障直接归因于某个轴的转换；重连还绕过了桥接，因此恢复不能证明桥接本身已正常。采用已观察正常的兼容路径：`GameLaunchProfile.supportsNativeDualSenseHaptics` 对崩铁为 false，对原神和绝区零为 true。部署层在禁用时不会安装 USB 触觉桥接或占用全局蓝牙写入锁，继续使用常规 Wine 音频输出修复；崩铁保持原生 Sony 蓝牙输入，但暂不启用 MiPlay 的原生触觉桥接。修改仅影响后续启动，不替换运行中游戏的模块。

另记录一个独立的热插拔隐患：`bt_pad_stop` 不释放设备 flock，锁直到最终 `bt_pad_destroy` 才释放；PnP 销毁异步，快速重连可能撞到旧锁后永久回退原始蓝牙路径。本轮未修改该锁机制，避免在尚未确认首次输入问题时掩盖模式切换。

验证：构建、严格签名检查与 3 项针对性测试通过。以固定 Wine 原始模块的临时副本实测部署，确认崩铁策略关闭时不申请桥接、不替换 WineBus、仍部署普通音频修复；启用时 DXMT/GPTK 的匹配模块部署及恢复继续通过。游戏 PID 5039 与原有 Wine server 进程全程保持运行；没有更新运行中的实际模块，兼容配置从下一次启动生效。

### 崩铁教学三角形按键的 DirectInput 兼容修复

用户重建后，崩铁以 14 按钮原始蓝牙路径识别手柄并可切换输入模式，但教学界面要求三角形时无法继续；浏览器网页的手柄测试正常。网页只证明 macOS 输入正常，不能证明 Wine 的 DirectInput 按键映射和报告持续更新。

本次启动日志出现 `dinput_device_get_property Unknown property <guid-0x0010>`，对应 `DIPROP_GETPORTDISPLAYNAME`。微软规定有效请求应返回 `S_FALSE`，此 Wine 版本却把它当作不支持的属性。[Microsoft GetProperty 文档](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/ee417908(v=vs.85)) 明确列出该返回约定；[Proton #9900](https://github.com/ValveSoftware/Proton/issues/9900) 也记录了崩铁 InControl 的独立 DirectInput 映射差异与此属性有关。补丁保留属性头、大小及范围验证，修正返回契约。

另一个输入报告链路问题来自 WineBus：成功的 Feature/Output 请求会关闭设备级蓝牙基础报告转换，之后原始 `0x31` 可能不再转为 DirectInput 使用的基础 `0x01`。修复放在 DirectInput 的读取缓冲中，仅匹配 Sony DualSense/Edge、完整 78 字节蓝牙 `0x31`、基础报告 ID 为 1 的设备，重排基础摇杆、扳机和按键后用原报告长度解码；已为 `0x01`、USB 64 字节、其它设备和短包不转换。原始 HID 其它客户端继续收到原始报告，不更改全局报告、输出或传感器数据。该链路与症状吻合，实际教学按键仍须实机复测。

输入模块通过独立 `wineInputModuleURL` 部署，崩铁的 `requiresDInputCompatibility` 开启，与 `supportsNativeDualSenseHaptics` 分离。原神现有设备查找模块优先复用同一文件，避免重复部署。仅在原版 DLL 指纹匹配时应用，继续沿用部署日志和退出恢复机制；当前运行中的游戏不替换模块。

验证：9 项 ASan/UBSan 输入报告与属性隔离测试通过；新 PE 的架构、5 个导出/序号和导入范围检查通过，仅 `dinput8.dll` 资源更新，其它触觉模块哈希不变。Xcode 全套 521 项中 509 项通过、12 项跳过、0 失败；App 严格签名和打包 DLL 哈希检查通过。

额外使用临时 Wine 探针连接现有服务器，对旧／新 DLL 的共享属性入口做实际 ABI 对照：合法属性查询从 `DIERR_UNSUPPORTED` 变为 `S_FALSE`，错误结构大小为 `DIERR_INVALIDPARAM`，非设备范围继续 `DIERR_UNSUPPORTED`。探针仅创建系统鼠标元数据对象，没有 Acquire、读取输入或发送事件；当时手柄已断开，不能将此验证当成 Sony 三角形的实机确认。私有诊断副本仅更改 DOS stub 的 Wine builtin 标记以允许临时 native 加载，PE 头和所有节、导入／导出均未改变，实际构建资源保持原字节。游戏 PID 9201、原有服务器和正在运行环境的原版输入 DLL 均保留；修复需重新构建并在下次游戏启动时生效。

用户准备好后，在同一旧版会话中完成两轮 10 秒非独占只读按键采样。第一轮原始 `0x31` Triangle 变化 87 次，DirectInput 同样 87 次（按下样本分别 163/164，读取先后造成一个样本差）；第二轮两者均 58 次变化、114 个按下样本。所有读取错误计数为 0，XInput 四槽均未连接，基础 `0x01` 缓存仍全零。用户确认教学仍卡住，因此当前会话的三角形已到达独立 DirectInput 消费者，不能将本次教学故障归因于按钮未传入 Wine 或当前 DI 全局断流；基础缓存陈旧也不能替代队列读取结论。现有证据进一步将排查边界收窄到游戏的 InControl 映射／消费环节，而具体游戏内分支尚未实测。当前进程仍映射 SHA `9833bd…6869c` 的原版 `dinput8.dll`，未加载新修复，需重启后验证教学。

### DualSense 桥接与音频补丁的加载时序（2026-12-09）

现场日志显示偶发的 `nativeDualSenseBridgeUnavailable`：蓝牙触觉桥接由 `native-dualsense.lock` 的 `flock` 独占，原实现只尝试一次，`flock` 失败（上一会话仍在 prefix 关闭/恢复，或快速重开）就立即回退到常规音频，同时也不部署 Genshin 的 `dinput8.dll` 设备查找模块。为了让补丁在任何时序下都加载，做了三处调整：

1. 在 `GraphicsRuntimeDeployment.stage` 之前预留桥接，`NativeDualSenseSession.acquireWithRetry` 每 200 毫秒重试、最多 25 次（约 5 秒）再回退，避免一次瞬时争用就静默失去触觉。
2. `nativeDualSenseApplied` 拆出 `nativeDualSenseArtifactsReady`：四个 haptics 模块是否齐全与锁是否取得分别记录。`reasonCode` 区分 `nativeDualSenseBridgeApplied`、`nativeDualSenseBridgeBusy`、`nativeDualSenseArtifactsUnavailable`、`nativeDualSenseDisabledByGameProfile`，并新增 `launch.dualsense_bridge`（重试后仍 busy）。
3. 游戏进程退出确认后立即 `releaseNativeDualSenseSession()`，不再等 prefix 清理完成；紧接着的重开可以在清理继续的同时重新取得桥接。常规音频补丁始终加载，与桥接结果无关。

改动仅影响启动准备与退出释放，不改变已编译的触觉/音频模块，也不需要替换运行中游戏的模块。需要重开 MiPlay 后生效。
