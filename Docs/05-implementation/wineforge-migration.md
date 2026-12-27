# 默认 Wine 从 CrossOver 迁移到 WineForge

目标：让 WineForge 成为唯一的默认/固定 Wine 运行时，退役 CrossOver（`wine-crossover-11.0-1-signed`），在保持可回退的前提下分阶段完成，最后删除 CrossOver 相关资产与死代码。
游戏内实测由用户在迁移完成后补齐；本计划只覆盖工程改动与可自动验证的部分。

## 设计决定

- 采用「固定运行时」模型：WineForge 安装到 `WineVersions/<wineforge-tag>/bin/wine`，基础 prefix 为 `WinePrefixes/shared`，每款游戏克隆出 `WineEnvironments/<gameID-sha256>/generations/<uuid>/{runtime,prefix}`。
  - 理由：长期只维护一个运行时，固定模型的一致性最好；每游戏 runtime 是源目录的 APFS 克隆，物理增量接近 0。
  - 复用现有 DMG 解包能力（`WineVersionDownloader.extractVerifiedAssetContents` 已按 `archive.kind` 分派 diskImage / tarXZ）。
- 关闭 WineForge 的冷存储（`supportsColdStorage: false`）。固定运行时源永久保留，无需差分归档；也因此不再依赖 CrossOver 作为差分 baseline。
- 移除 CrossOver 后差分基础设施（`WineCDCPatch`、`WineRuntimeArchive`、catalog `cdc`/`differential`）成为死代码，最后清理。
- 内存诊断是唯一功能成本：它由 `Tools/WineWindow/memory-diagnostics.patch` 注入 `winemac.drv`，需 rebase 到 WineForge 驱动并重建 `winemac.so`，随后把 `providesMemoryDiagnostics` 置 true。
- LSFG 处于早期、默认关闭，直接放弃（WineForge profile 的 `lsfgBackends` 保持为空）。

## 阶段

### P1 目录与身份（默认切换）
- `wine-distributions.json`：`defaultTag` 改为 `wineforge-11.22-0.6.0.9`；移除 `wine-crossover-11.0-1-signed` 条目、`cdc` 块、WineForge 的 `differential`；`defaultTagsByFamily` 只保留 wineforge；WineForge `supportsColdStorage: false`；保留 `wine-11-22-alpha1`（`WineRuntimeVariant.wine1122ARM64` 静态依赖它，且仅用于历史恢复）。
- `WineDistributionCatalog.decode`：允许默认 tag 为 `pinnedAsset`。
- `WineVersionManagerCatalog.fetchAvailableVersions`：`pinnedAsset` 默认直接由 descriptor 构造唯一版本项，跳过 GitHub API。
- `WineVersionManagerDownload.validateCatalogEntry`：`pinnedAsset` 走 `WineVersionDownloader.validateApprovedAsset(descriptor.approvedAsset)`，不再要求 `.xz`。
- `WineVersionManagerInstalled.markVersionInstalled` / `WineVersionManagerReadiness.hasCommittedManagedPair`：架构与 asset 名从 descriptor 读取，不再硬编码 `arm64` / CrossOver 资产名。
- `BuiltInWineVersions`：fixed tag / asset / 展示名随 WineForge；`officialSource` 由 `.stable.source` 派生。
- `WineRuntimeVariant`：`.stable` 现在指向 WineForge，`isExperimental = self != .stable` 仍成立（WineForge 变为非 experimental）。
- 迁移现有 AppData：`wineRuntimeVariant: "stable"` 在解码时不再匹配 selectionID，自动回退到新的 `.stable`（WineForge）；`managedWineRuntime`/`sharedWinePrefix` 记录在下次 setup 时重建。

### P2 安装路径（固定 DMG）
- 固定 `downloadAndInstall` 支持 DMG：验证、解包、发布到 `WineVersions/<tag>`，`bin/wine` 可执行。
- 首次 setup（`setupExistingManagedRuntimeIfPresent` / `prepareAndCommitSharedPrefix`）用 WineForge binary 引导 `WinePrefixes/shared`。
- 失败恢复（recovery record、staging 清理）覆盖 DMG 分支。

### P3 迁移与回收
- 迁移顺序（不可颠倒）：先确认 WineForge 固定运行时与共享 prefix 就绪 → 为每款游戏建立 WineForge 环境 → 切换 `wineRuntimeVariant`。
- 删除 CrossOver 资产：`WineVersions/wine-crossover-11.0-1-signed`、`WinePrefixes/shared`（旧的 CrossOver 引导版本）、`WineEnvironments/*`（CrossOver 克隆）。
- 维护逻辑（`WineEnvironmentMaintenance` / `maintainWineStorage`）负责孤儿、旧代、缓存与诊断回收；CrossOver 资产由一次性迁移步骤删除。

### P4 清理
- 删除 `WineCDCPatch`、`WineRuntimeArchive`、`WineExperimentalRuntimeManager`（若确认无恢复用途）及 `Tools/WineExperiments` 中的 CDC 工具。
- 删除 catalog `cdc`/`differential` 校验与测试。
- 更新 README、文档与测试夹具（`TestSupport` 中 CrossOver 专用的 tar.xz fixture）。

### P5 内存诊断（可与 P2 并行）
- `Tools/WineWindow/build_wineforge_driver.sh` 应用 rebase 后的首帧 + 内存补丁，重建 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9/winemac.so`。
- `wine-compatibility.json` 的 WineForge `providesMemoryDiagnostics` 置 true。
- 用现有原生 Metal 夹具验证。

## 验证
- 每阶段：`xcodebuild ... test`；P1 起重点跑 Wine 目录/调度/启动相关测试。
- 不安排游戏内实测；迁移完成后由用户手动验证各游戏。
## 进度

- 2026-12-07 P1 进行中：catalog 已切换为 WineForge 默认（移除 CrossOver、`cdc`、`differential`），`WineDistributionCatalog.decode` 允许 pinned 默认，pinned catalog/下载校验/架构读取已实现；`WineRuntimeVariant.stable` 现在指向 WineForge（`.wine1122X86_64` 与其相同），alpha 保留为不可选的历史恢复项。
- 已适配的测试：固定运行时夹具（架构/资产名）、兼容清单 profile 校验、窗口注册循环、来源仓库地址、pinned catalog 发现、`WineForgeDMG` 布局比较。
- 已修复（第二轮，失败数 ~40 → ~26）：`WineExperimentalRuntimeTests` 的 selectable/baseline/布局/发现、`WineCompatibilityCatalog` profile、窗口注册、来源仓库、pinned catalog 发现、SHA 边界、403/429/5xx 传输、重定向 allowlist。
- 第三轮结果（失败数 26 → 2）：
  - 固定安装成功路径无法用合成归档单测（pinned DMG 需真实 codesign）。按边界拆分覆盖：传输失败/SHA/重定向保留单测；提交与持久化改为直接调用 `markVersionInstalled`；首启与启动准备改为预置固定 pair（新 `installFixedWineRuntimePair` 测试助手）；不可合成的下载/解压进度用例退役，真实 DMG 由可选的 `MIPLAY_TEST_WINEFORGE_DMG` 集成检查覆盖。
  - 已删除实验管理器对可选变体不可达的 5 个死代码用例；`WineExperimentalRuntimeTests` 现有 8 个用例全部通过。
  - 剩余失败：`testPreparationCleanupFailure...` 与迁移前既有的 `testPerGameDLLSelection...`。
- 第四轮（失败数 2 → 1，全量 629 tests / 22 skipped / 1 failure）：
  - 修复 `testPreparationCleanupFailure...`：WineForge 无 LSFG 触发，改为在隔离 fixture 的 `bin/wine` 外再加一层 wrapper，通过 `fail-preparation` 标记让 `wineboot/reg` 在租约后确定性失败，同时保留游戏执行分支。
  - 实现 **P3 迁移**：新增 `WineRuntimeProvider.migrateLegacyWineStorage(fixedTag:resetSharedPrefix:)`，在固定运行时 setup 之前删除：旧 fixed 运行时的 experimental 目录、stable 布局中 tag != fixedTag 的游戏环境、`WineVersions` 里的退役运行时目录、以及由其他运行时引导的 `WinePrefixes/shared` 种子；由 `WineVersionManager.migrateLegacyStorageIfNeeded()` 在 `LibraryViewModel.prepareWineEnvironment` 中 `initialize()` 之后、就绪检查之前调用。新增单测 `testLegacyMigrationRemovesCrossOverArtifactsAndStaleExperimentalLayout`。
  - 唯一剩余失败为迁移前既有的 `testPerGameDLLSelectionKeepsOfficialPreflightAndRestoresAfterRemoval`（DLL 替换路径，与本迁移无关）。
- 第五轮（P5 完成）：
  - 新增 WineForge 专用 `Tools/WineWindow/wineforge-memory-diagnostics.patch`：不依赖首帧补丁或 `miplay_game_name`，直接在 `WineMetalLayer nextDrawable` 后调用自包含的 `miplay_memory_observe_drawable`（由 `MIPLAY_MEMORY_DIRECTORY` 决定是否采样）。
  - `build_wineforge_driver.sh` 在窗口补丁后应用该补丁并复制 `miplay_memory.h`；用缓存的 WineForge 源码与官方 DMG 重新构建 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9/winemac.so`（导出/依赖/签名校验通过，二进制含 `MIPLAY_MEMORY_*`）。
  - `wine-compatibility.json` 的 WineForge `providesMemoryDiagnostics` 置 true，并在兼容清单测试中断言。
- 第六轮（P4 完成，全量 623 tests / 21 skipped / 1 failure）：
  - 删除实验安装与冷存储路径：`WineExperimentalRuntimeManager`、`WineRuntimeArchive`、`WineCDCPatch`、`WineRuntimeColdStorage`、`WineCDCPatchTests`；`WineVersionDownloaderExperimental` 移除实验归档/运行时校验函数，保留通用解压。
  - 简化调用方：`WineVersionManagerExperiments`（仅保留固定运行时 `runtimeForLaunch`）、`WineVersionManagerReadiness`、`WineRuntimeProvider.load`（去掉实验分支）、`GameLaunchSession`、`SettingsViewModel`、`WineVersionManagerMaintenance`、`WineEnvironmentMaintenance`（内联进程存活检测）。
  - 目录模型移除 `differential`/`cdc` 字段与校验；`wine-compatibility.json` 删除 CrossOver profile，`WineForge` 成为唯一 profile，兼容清单测试相应收敛。
  - 唯一失败仍是迁移前既有的 `testPerGameDLLSelection...`（与本迁移无关）。
- 迁移实现（P1–P5）与自动测试均已完成。剩余仅为用户手动步骤：首次启动应用会执行旧 CrossOver 资产迁移，随后进入游戏实测。
- 后续（2026-12-08）：在 WineForge 默认之上重新开放全局多版本列表。详见 [wine-version-manager.md](wine-version-manager.md)。
- 第七轮（首帧回归修复与死配方清理）：
  - 发现并修复迁移遗漏：`build_wineforge_driver.sh` 只应用了无边框、焦点、内存补丁，没有首帧补丁；WineForge `winemac.so` 不含 `MIPLAY_FIRST_FRAME_PATH`。星铁仍配置 `networkWindow: .standard`，因此每次启动会等满 30 秒才恢复网络。
  - 新增 `Tools/WineWindow/wineforge-first-frame.patch`：在 `WineMetalLayer nextDrawable` 上注册 `addPresentedHandler`，用签名 `GameWindow.app` 的 bundle 身份筛选游戏进程（不再依赖 CrossOver 的 `miplay_game_name`），只写一次首帧并保留已有文件。`build_wineforge_driver.sh` 在内存补丁之后应用；重建后的 `winemac.so` 从 473648 增至 473904 字节，SHA-256 `15fc77f5…` → `8ebabf82…`，`strings` 同时含 `MIPLAY_FIRST_FRAME_PATH` 与 `MIPLAY_MEMORY_*`，导出/依赖/签名校验通过。
  - 清理死配方：`Tools/WineCompatibility/build.py` 删除 `crossover` family；`Tools/Graphics/test_backends.py`、`Tools/LSFG/test_wine.py` 的默认运行时改为 WineForge；更新 `Tools/WineWindow/README.md` 与根 `README.md` 的 CrossOver/LSFG/实验版表述。
  - CrossOver 运行组件仍保留在 `RuntimeAssets` 作为回退，不再被 manifest 引用；待用户完成游戏内实测后再做 P4 物理删除。
  - 修正既有测试断言：原神 7.2.0 的 Steam 存根路径已按代码注释带上云端参数，`testGenshinLaunchInvocationUsesSteamStubAndFallsBackToDirectCloudArguments` 的旧断言同步更新。
  - 验证：Swift Debug arm64 构建通过；全量 625 tests / 21 skipped / 1 failure，唯一失败为迁移前既有的 `testPerGameDLLSelectionKeepsOfficialPreflightAndRestoresAfterRemoval`（DLL 替换路径，与本迁移无关）。首帧与内存字符串、驱动哈希、app 包内二进制均已核对。
  - 游戏内实测由用户完成，重点：星铁首次联网时点是否从 30s 降到首帧、PetitPlanet 图标/焦点、外接屏全屏、CrossOver 回退资产是否可删除。
- 第八轮（PetitPlanet 直启身份修复）：
  - 现场：三款游戏同时运行时，原神/绝区零进程是 `dev.miplay.game.*.window`，PetitPlanet 却是普通 `wine` 进程；其窗口只有 188×187 且位于屏幕外，Dock 图标为通用 wine 图标；日志 `launch.game_window_identity_missing` 连续出现，预期 bundle `dev.miplay.game.PetitPlanet.window` 从未出现。
  - 根因：PetitPlanet 使用 `.direct` 路由，首进程的 `argv[1]` 是 Unix 路径（`/Users/.../PetitPlanet.exe`），而 `MIPLAY_GUI_GAME_EXECUTABLE` 是 `Z:\...` Windows 形式；`wineforge-dock-loader.patch` 用 `strcasecmp` 精确比较，并且要求首进程不具备的 `WINESERVERSOCKET` / `WINELOADERNOEXEC`，因此 loader 从未 `execv` 进入签名 `GameWindow.app`。原神/绝区零走 Steam 存根，子进程带 `Z:` 路径和这两个变量，所以身份正常。
  - 修复：`wineforge-dock-loader.patch` 新增 Z:/Unix 路径等价匹配（`miplay_guest_path_matches`），并去掉 `WINESERVERSOCKET`/`WINELOADERNOEXEC` 前置条件；身份仍由「loader、runtime loader、bundle 入口三者同 inode + argv[1] 匹配游戏」证明。`build_wineforge_loader.sh` 重建 `RuntimeAssets/wine-window/wineforge-11.22-0.6.0.9/wine`（14128 字节，SHA-256 `e2086a99…`），导出/依赖校验通过。校验方式：独立 C 单元测试覆盖 `Z:` ↔ Unix 转换与错误游戏拒绝；再用真实新 loader + 假 `GameWindow.app` + 假 `ntdll.so` 桩做受控 `exec` 测试，桩读到 `identifier=dev.miplay.game.PetitPlanet.window`、`executable=<bundle>/Contents/MacOS/PetitPlanet.exe`，证明直启首进程会进入签名 bundle。
  - 验证：Swift Debug arm64 构建通过，app 包内 loader/driver 哈希与仓库一致。运行中的 PetitPlanet 仍持旧 loader，需退出后重新由 MiPlay 启动；重启后应出现 `dev.miplay.game.PetitPlanet.window`，Dock 图标和刘海全屏/焦点补丁才会生效。

- 2026-12-10 针对性复查：清理版本目录函数中的不可达 GitHub 查询与限流回退后，单独运行 `testPerGameDLLSelectionKeepsOfficialPreflightAndRestoresAfterRemoval`，结果 1 passed、0 failed、0 skipped。该用例覆盖四款游戏的未导入、导入并替换、移除后恢复流程。历史失败当前无法复现；原失败的断言输出/xcresult 未保留，无法据此还原当时根因。此次未运行全量测试。
