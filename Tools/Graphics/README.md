# 每游戏图形后端与组件管理

游戏设置中的“图形后端”支持 DXMT 与 GPTK（D3DMetal），下次启动生效。旧设置默认 DXMT；组件版本由所有游戏共用，后端选择按游戏单独保存。选择后立即启动，会等待该游戏的设置保存完成。

“通用”设置内分别提供 DXMT、GPTK、LSFG 三个分组，各只有“版本、下载、导入”三行。版本下拉菜单切换本地已安装／已导入版本；每游戏页面只保留图形后端及插帧参数。下载行均为外部链接，不在设置页获取版本列表或直接下载安装。组件版本不会自动更新。

## DirectX 12（实验性）

绝区零的每游戏“图形转译”设置提供“使用 DirectX 12（实验性）”，默认关闭。开启时原子保存 DX12 选择与 GPTK 后端，并锁定后端选择；关闭后仍保留 GPTK，可重新选择 DXMT。启动时读取同一份设置快照，旧的 DXMT＋DX12 配置也会按 GPTK 处理。GPTK 未导入时沿用组件缺失提示，不会静默退回 DXMT。

依据 [YAAGL main 的 780ef1a（2026-11-19）](https://github.com/yaagl/yet-another-anime-game-launcher/blob/780ef1a12dc52432c6f86f0247c0991a724003c7/src/clients/mhy/nap/program-launch-game.ts#L48-L58)，开启时将 `-use-d3d12` 作为游戏参数传给绝区零，位于 Steam 存根的游戏路径之后。关闭时只省略此参数，不写游戏配置，也不强制 D3D11。该版本仅绝区零声明 `supportsD3d12`；原神与崩铁不显示开关，忽略这项启动参数。设置结构仍按游戏保存，后续有明确支持的新游戏可在启动 profile 中加入参数。

DXMT 面向 D3D10/11，因此 DX12 必须使用 GPTK；GPTK 会沿用现有的每游戏隔离部署与退出恢复，D3D12 DLL 和 Unix bridge 由已导入的组件提供。LSFG 继续仅在 DXMT 下生效。本机 GPTK 4.0b4 的 D3DMetal 版本号和 Apple 框架签名已核对；这不代表 DX12 设备创建或游戏渲染已经实测。YAAGL 将 DX12 能力标记在专用 Wine 11.17＋GPTK 4.0b2 发行版上，MiPlay 当前基础 Wine 11.0＋导入组件的实际 DX12 游戏兼容性仍需实机确认，不能仅凭版本号推断。

## 组件目录与更新

```text
~/Library/Application Support/MiPlay/Graphics/
├── dxmt/
│   ├── current.json
│   └── <内容 SHA-256>/
│       ├── component.json
│       └── D3D DLL、winemetal 与可选 NV 组件
└── gptk/
    ├── current.json
    └── <内容 SHA-256>/
        ├── component.json
        ├── external/D3DMetal.framework、libd3dshared.dylib
        ├── wine/x86_64-windows/*.dll
        ├── wine/x86_64-unix/*.so
        └── Apple 提供的版本与说明文档
```

首次从随包 `RuntimeAssets/dxmt` 初始化 DXMT；GPTK 在用户尚未选择任何 GPTK 版本时，从随包 `RuntimeAssets/gptk` 导入内置种子。用户导入新版本后，更新 MiPlay 不会覆盖其选择。导入校验架构、完整文件和链接清单及哈希，完成后才原子切换当前版本；失败保留原选择。旧版保留，可在版本菜单中切换。请重新导入完整组件来更新，不要直接覆盖哈希目录中的文件。

- **DXMT：** 选择解压后的完整目录。支持 Yaagl 的平坦目录及 `x86_64-windows`／`x86_64-unix` 布局，NVAPI／NGX 如有提供必须配套。
- **GPTK：** 从 [Apple Developer 下载页面](https://developer.apple.com/download/all/?q=Game%20Porting%20Toolkit) 下载，导入整套 GPTK `.dmg`、内层 Evaluation environment `.dmg`，或解压后的 `redist/lib`。镜像只读挂载，导入后只卸载 MiPlay 自己的挂载点；用户原有挂载保持不动。导入后只从 MiPlay 私有快照的 D3DMetal 框架和 `libd3dshared.dylib` 移除下载隔离标记，源文件与 Apple 签名保持不动。本仓库内置 GPTK 4.0 beta 4 的 x86_64 运行组件；Apple 授权仅允许非商业分发，原始 `License.rtf` 与 `Acknowledgements.rtf` 随组件保留。

导入和切换版本只写组件目录，不改正在使用的 Wine 或游戏。暂不自动追踪上游最新版，由用户决定何时更新和回退。

## 下载、版本切换与内置回退

- **DXMT：** 下载链接打开 [GitHub Releases](https://github.com/3Shain/dxmt/releases)，下载并解压后，通过“导入”选择完整组件目录。导入后只从 MiPlay 私有快照的 `winemetal.so` 移除下载隔离标记，源文件保持原样，确保 macOS 能加载这个原生桥接库。版本菜单列出已安装版本，内置快照标注“内置”，选择即可回退；即使先导入其它版本，内置快照也会补齐，不覆盖当前选择。
- **GPTK：** 下载链接直接打开 [Apple Developer 下载页面](https://developer.apple.com/download/all/?q=Game%20Porting%20Toolkit)。登录 Apple 账号并下载后，导入完整或内层 DMG，也可选择组件目录。MiPlay 不接收 Apple 账号凭据；没有用户选择时自动使用随包 `RuntimeAssets/gptk`（4.0 beta 4），用户导入版本始终优先，版本菜单可切回先前导入的版本。
- **LSFG：** 下载链接打开 [Lossless Scaling 的 Steam 页面](https://store.steampowered.com/app/993090/Lossless_Scaling/)。导入 `lsfg-vk.dll` 后，从 DLL 的 PE 版本资源读取版本号并显示于版本菜单；文件未提供版本时明确显示缺失，同版本的不同文件用短内容标识区分。历史文件保留在 `LSFG/Shaders/<sha256>/`，切换时重新验证后才原子更新当前选择，失败保持旧版本，运行中的游戏继续使用原文件。

三个分组均使用相同的三行布局。没有额外的在线版本行、下载进度行、文件夹按钮或独立回退按钮；切换版本由下拉菜单完成。设置页不会自动请求上游网站。

## 启动与恢复

Wine CrossOver 11.0-1 作为基础安装保留。每款游戏首次启动时，创建自己的 Wine runtime 和 prefix，继承旧共享 prefix 中的注册表及游戏设置；后续修改分别保存。原基础 Wine、旧共享 prefix 和游戏本体目录不删除。普通文件优先使用 APFS `clonefile`，不支持克隆时安全复制，不使用硬链接共享可写文件。

```text
~/Library/Application Support/MiPlay/
├── WineVersions/<固定版本>/            # 基础 Wine
├── WinePrefixes/shared/                # 旧环境／迁移种子
├── Graphics/<后端>/<内容哈希>/           # 共享组件资源
└── WineEnvironments/<游戏 ID 的 SHA-256>/
    ├── .environment.lock
    ├── current.json
    └── generations/<UUID>/
        ├── environment.json
        ├── runtime/                    # 本游戏的 Wine 与图形部署
        └── prefix/                     # 本游戏的注册表、用户数据和恢复事务
```

首次创建与 Wine 基础版本变更采用临时目录加原子切换；版本变更继承本游戏的现有 prefix，旧代保留。完整源指纹保存在 `environment.json` 中，目录名使用 UUID，避免过长 Wine runtime 路径导致窗口初始化失败。新代先执行 Wine 初始化并确认准备进程结束，再部署图形组件。APFS 克隆的目录逻辑大小仍接近完整 Wine＋prefix，实际增量取决于之后写入的文件与缓存，不能用普通目录大小当作独占占用。

启动准备依次进行，启动确认后各游戏独立运行和监控，可同时使用 DXMT 与 GPTK。跨进程文件锁禁止重复启动同一游戏；退出、取消和恢复只处理该游戏的 prefix／Wine。图形部署保存原文件和恢复记录，wineserver 确认结束后恢复。启动器意外退出时不会终止旧游戏来替换组件；新版恢复记录按游戏隔离，旧共享环境的未完成恢复仍保守阻止所有启动，直到确认旧 Wine 已退出。

启动时校验所选组件，缺失或损坏会报错。GPTK 使用所选组件目录内的 Apple bridge 与 framework。

关闭 NV 扩展时显式禁用 NV DLL；GPTK 开启时按 Apple 说明将 `nvngx-on-metalfx` 部署为 `nvngx`，并设置 `D3DM_ENABLE_METALFX=1`。崩铁兼容配置要求配套 NV 组件，GPTK 下使用 Apple 自带组件；这条真实游戏路径尚需验收。

LSFG 暂仅验证过 DXMT。选 GPTK 时不注入 LSFG，界面禁用插帧区域并保留偏好，切回 DXMT 恢复。Metal HUD 等通用设置仍可使用。

## 游戏进程内存观测与自动回收

新版游戏会话通过 Wine 的共用 Metal layer 每 10 秒记录一次进程 `TASK_VM_INFO`、所选 Metal device 分配量、系统压力和实际呈现间隔。DXMT、GPTK 与 DX12 均使用同一入口，不要求打开 HUD。重建后新启动默认由 MiPlay 传入 `MIPLAY_MEMORY_AUTOMATIC=1`，原生缺少该授权或值为 `0` 时只观测；原生模块未应用或诊断目录不可用时不阻塞启动。已运行的旧会话不改变策略，没有新增 GUI 设置项。

自动 worker 先预热 60 秒，要求同一 Metal layer 最近 30 秒至少 30 个有效实呈间隔，且最近 2 秒 worker ring 中仍有间隔。之后仅在系统压力 warning/critical，或 footprint 相对预热后首个有效基线增长至少 1 GiB、连续三个 10 秒样本达到条件时尝试固定 64 MiB goal。自动与手动共用单飞及至少 300 秒冷却；结果完成后，无收益/证据不足退避 10/20/40/60 分钟，观察到改善重置为 5 分钟；帧表现回退或分配器调用超过 8 ms 则暂停本会话后续自动尝试。手动结果同样更新有效 after footprint 基线、退避及自动暂停；手动仍可显式请求，只受共享冷却等手动检查，不受自动退避本身限制。goal 不是实际释放量或耗时上限，暂停也不能保证首次尝试零卡顿。此前隔离验证中的返回 0、未见内存下降及长帧观测仍是有效历史边界，默认策略改变不等于已证明真实游戏收益。

日志按游戏及本次启动 UUID 写入 `Diagnostics/GameMemory`，每会话两个 512 KiB 轮转文件，每游戏保留四个非运行历史会话及运行中的会话。`list` / `report` 只读并区分启动意图、原生实际自动授权、退避/暂停状态以及 automatic/manual 触发来源；旧日志缺少自动字段时不推断已启用。显式诊断命令可请求一次进程内分配器回收并比较前后窗口；实际释放量、耗时和帧表现均需观测，不能把返回字节数当作收益，也不能将该进程占用与 HUD App 或 Metal 数值直接相加减。命令、口径与验证边界见 [内存诊断说明](../GameMemory/README.md)。

## Graphics backend smoke tests

These opt-in tools use a synthetic D3D11 program, an APFS-cloned Wine runtime and
a new Wine prefix under a marked `/tmp` directory. They never launch a game or
write into the source Wine, CrossOver, or MiPlay Application Support. Apple
components are supplied locally; nothing is downloaded or bundled by the tools.

Run on an otherwise idle GPU with an Apple evaluation environment mounted:

```sh
python3 Tools/Graphics/test_backends.py \
  --gptk '/Volumes/Evaluation environment for Windows games 4.0 beta 4/redist/lib' \
  --output /tmp/MiPlay-Graphics-Wine-check

python3 Tools/Graphics/test_production_deployment.py \
  --root /tmp/MiPlay-Graphics-Wine-check
```

The first command prepares one clone and checks the loading recipe. The second
reuses that exact clone and compiles `backend_fixture.swift` with the production
`GraphicsBackend`, `GraphicsComponentStore`, `GraphicsRuntimeDeployment`, and
`GraphicsLaunchEnvironment` sources. It then runs DXMT, GPTK, GPTK with vendor
extensions enabled, and DXMT again. Each session uses the production component
store and deployment code, consumes its environment dictionary, and calls its
recovery method after the private wineserver has stopped.

The production test records source and helper hashes, imported component IDs,
actual module mappings, and the equality of the runtime/prefix graphics files
before deployment and after recovery. Every case must finish 180 frames and
load the expected native bridge; GPTK must also map its selected Apple framework.
The vendor-extension case checks the installed NVAPI/NGX bytes and that D3D11
still runs. It does **not** exercise DLSS or MetalFX rendering.

The tests require Xcode command-line tools, `x86_64-w64-mingw32-g++`, Rosetta,
and the same compatible Wine runtime used by MiPlay. Results are retained in
the requested root. To repeat production acceptance without cloning Wine again,
provide a fresh name such as `--evidence-name production-deployment-second`.
No existing evidence is overwritten. The watchdog stops only its own process
group and the wineserver selected by the private prefix.

## Validation on 2026-11-06

Apple GPTK 4.0 beta 3 and the managed `wine-crossover-11.0-1-signed` runtime
passed all four production deployment cases at 640×360. Each recovery restored
the prior files, links, and absent-file states exactly, and removed its journal.
The source Wine's graphics files remained unchanged. GPTK used its component
directory's `libd3dshared.dylib` and `D3DMetal.framework` without any `DYLD_*`
path settings; DXMT loaded `winemetal.so` again after switching back.

This is a D3D11 loading and recovery check. It does not establish real-game
compatibility, D3D12 support, performance differences, image quality, MetalFX,
or the LSFG＋GPTK combination.

独立环境改造后的项目回归：371 项测试中 363 项通过、8 项按条件跳过、0 失败。覆盖每游戏租约、设置迁移、升级与中断恢复、并行会话和定向取消，以及主页按游戏显示进度。此前另行启用真实 GPTK 4.0b3 DMG 导入测试，完成两层只读挂载、导入及卸载，无挂载残留。

独立环境的双向并发验收：

```sh
python3 Tools/Graphics/test_isolated_environments.py \
  --root /tmp/MiPlay-Graphics-Wine-check \
  --evidence-name isolated-environments-verified
```

此工具编译生产环境目录发布与图形部署代码，在上述已标记的测试根目录创建两个独立 Wine＋prefix。验证注册表互不影响、普通文件 inode 不同，以及 DXMT／GPTK 进程实际加载各自模块。两次试验分别停止并恢复一方；另一方继续绘制并完成全部 600 帧，文件与恢复记录保持不变。两方向均通过，源 Wine 与源 prefix 的全文件哈希保持不变。临时进程均停止，生产源码哈希记录于结果文件。

测试发现把完整源哈希与 UUID 都放进版本目录名会使 Wine runtime 路径过长，导致 GUI 初始化失败；同一 prefix 使用短 runtime 的对照成功。版本目录改为 UUID 后，上述并发试验通过。另修复负向测试启动不存在的 `missing.app` 引发 macOS 提示的问题：启动前检查 bundle 和可执行文件，并由 MiPlay 处理启动错误。

并发验收使用小型 D3D11 程序，LSFG 关闭；真实游戏同时运行的稳定性、内存和性能仍需实机验证。
