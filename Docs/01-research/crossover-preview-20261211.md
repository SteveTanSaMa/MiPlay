# 原神与 CrossOver Preview 20261211 源码对照

## 结论和证据范围

给出的[源码归档](https://github.com/MathiasKowoll/MacGameFix/releases/download/v2.1.0/wine-source-crossover-preview-20261211.tar.xz)对应 CrossOver Preview 20261211，构建号 `27.0.0.41428`，基础版本 Wine 11.23。公开资料能解释 ARM Wine 如何选择翻译器、图形后端和页大小，也能复现两个 Wine 函数级问题。没有找到能还原那名玩家配置的原神专用规则。缺少其实际架构、翻译器、图形后端、页大小和入场记录，无法断言是哪项改动让原神成功进入游戏。

本轮只做源码对照和离线测试。没有读取正在游戏中的进程或日志，没有展开或修改本机运行时、prefix、游戏文件或 App。下文的启动事件和补丁行为均指本次源码，现用程序保持原样。

## 版本和发布范围

| 输入 | 复核结果 |
| --- | --- |
| [MacGameFix v2.1.0](https://github.com/MathiasKowoll/MacGameFix/releases/tag/v2.1.0) | 源码包 49,341,452 字节，SHA-256 为 `19d0b30d10adb560dc51ef66a08d79e9dc932ea11a7e7e4824fbb3e744404b8b`。共 12,504 个普通文件 |
| [上游 Wine 11.23](https://github.com/wine-mirror/wine/tree/6a4bd25bb98dd0a840bef4a5ee8e8f4e07f3a987) | 按相对路径和文件内容对照 12,488 个普通文件。修改 163 个，新增 16 个，删除 0 个。仅计同名内容变化，`ntdll` 有 23 个、`winemac.drv` 有 15 个、`server` 有 11 个、`win32u` 有 9 个 |
| [构建清单](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/engine/modules/27.0.0.41428/built-for.json) | 41 个已打补丁的构建产物全部符合摘要。该表不能当成 CrossOver 原版文件的白名单 |
| [模块发布清单](https://github.com/MathiasKowoll/MacGameFix/releases/download/v2.1.0/modules.json) | 这个构建号有 31 项与构建清单的摘要一致，ARM64 占 13 项，x86_64 占 18 项。发布范围还受[打包脚本](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/app/bundle-engine.py)和[支持配置](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/engine/support.json)约束 |
| [MetalSharp 16.0](https://github.com/metalsharp/MetalSharp-Wine/releases/tag/v16.0) | `src/wine` 指向 `00e93fb8c0536e968f4edb462bc8892fcf0d4d9e`，基础版本 Wine 12.0-rc1。只读官方 ARM64 ZIP 末尾的中央目录，核对 16,310 条路径和链接元数据，未下载整包。该步骤不代替首次安装的整包摘要与签名校验 |

在 Wine 源码文件名和内容、`catalog.json` 的 124 项、`modules.json` 的 93 项、`plugins.json` 的 12 项中，按 `YuanShen`、`Genshin`、`ZFGameBrowser`、`ZFProxyWeb`、`MiHoYo`、`HoYoverse` 和「原神」检索均未命中。这只能排除这些名字的显式匹配，仍可能有通用兼容改动、商业组件或用户自定义配置产生作用。

ARM 发布的 13 项包括 `winebus.so`、`winebus.sys`、`winecoreaudio.so`、`mmdevapi.dll`、`setupapi.dll`、`hidclass.sys`、`xaudio2_9.dll` 与六个 XInput 模块。构建目录有 ARM 的 `ntdll.so` 和 `win32u.so`，上述发布清单没有列出这两项。x86_64 还列出 `ntdll.dll`、`ntdll.so`、`win32u.so`、`dwrite.dll`、`directmanipulation.dll`。是否被某个安装器实际选中还要检查对应的[模块请求](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/engine/engine-modules.sh)和[手柄规则](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/fixes/controls-checked.json)。

MiPlay 的 MetalSharp 触觉组有五个文件，其中包含 `dinput8.dll`。MacGameFix 还改了 XInput、SetupAPI 和 XAudio2 等路径。两套驱动依赖不同，不能根据文件名交叉替换。MiPlay 继续对浏览器、触觉、窗口三个组分别校验原件和替换件，校验失败时停止该组发布。

## ARM 启动链

### 1. 翻译器与渲染器独立选择

CrossOver 源码的 `dlls/ntdll/loader.c` 第 4482–4513 行查询 `HKLM\Software\Microsoft\Wow64\amd64` 的默认值，并保留 `xtajit64.dll` 入口。归档里的 `dlls/xtajit64/cpu.c` 是占位实现。`dlls/ntdll/unix/process.c` 的 `CX_ALT_LOADER_SOCKET` 涉及替代启动路径，无法单凭它认定用了哪种 x86_64 翻译器。实际选择还依赖外层启动器、配置和另行分发的库。

[NotProton 1.3.1](https://github.com/NotProtonNot/NotProton/releases/tag/v1.3.1) 的 [compat_run.sh](https://github.com/NotProtonNot/NotProton/blob/v1.3.1/dylib/feats/compat_run.sh#L1612-L1629) 分别处理 `CX_X86_EMULATOR` 和 `CX_GRAPHICS_BACKEND`。MetalSharp 使用另外的变量和目录。

| 决策 | MetalSharp 16 的实际路径 | MiPlay 的处理 |
| --- | --- | --- |
| 翻译器 | [ARM64EC 加载器](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/loader.c#L4661-L4736) 在 `METALSHARP_CROSSARCHITECTURE=1` 时先尝试 CrossArch。初始化失败会继续查注册表，默认可走 FEX | 仍默认 CrossArch，手选 FEX 传 `0`。两个后端共用该选择，不修改用户的偏好 |
| GPTK | [图形后端策略](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/unix/graphics_policy.c#L132-L168) 读取 `GRAPHICS_BACKEND=d3dmetal`。运行时缺失或位数不适用时可能回退 | 使用自带的 `share/metalsharp/runtime/d3dmetal-gptk4-beta4`，预检 DXGI、D3D11、D3D12、框架和共享库。三个 Unix 入口的相对链接均应解析为 `external/libd3dshared.dylib` |
| D3D11 前端 | [内建查找](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/unix/loader.c#L1690-L1733) 先检查 ARM64EC 的 WFDXCompat 前端，再路由到 D3DMetal。遇到普通外部 DLL 时，[原生优先](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/unix/loader.c#L1886-L1932) 可以跳过内建查找 | 仅 MetalSharp 的 GPTK 路径改为 `b,n`，保留原生回退。WineForge 和 Wine 11.22 的 GPTK 仍使用 `n,b` |
| DXMT | `GRAPHICS_BACKEND=dxmt` 指向随包的 Mullion，加载 `lib/mullion/aarch64-unix/winemetal.so` | 校验 Mullion 的 DXGI、D3D11 和 Unix 桥。无须先准备独立的 DXMT 或 GPTK 组件 |

[Unix 侧加载器](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/unix/d3dmetal_loader.c#L134-L146) 会先打开 CrossArch 的桥接库，随后才能完成 PE 加载和初始化。失败后框架映射可能仍在。同一个游戏进程内同时看到 CrossArch 和 FEX 时，诊断优先报告 FEX。单独看到框架、命令行、环境变量或 `_staged` 都不足以证明译码成功。

### 2. 4 KiB 页与进程启动

[NotProton 的 ARM 分支](https://github.com/NotProtonNot/NotProton/blob/v1.3.1/dylib/feats/compat_run.sh#L1749-L1763) 记录了 CrossArch 在 16 KiB 页上的卡住现象。在 macOS 27 及以上且有 Apple 翻译组件时，通过 [ownlaunch.c](https://github.com/NotProtonNot/NotProton/blob/v1.3.1/helpers/ownlaunch.c#L43-L53) 请求 4 KiB 页。该经验没有证明本次原神卡死的原因。

MetalSharp 16 在[签名脚本](https://github.com/metalsharp/MetalSharp-Wine/blob/v16.0/scripts/sign-app.sh)中保留主包与内层 Wine 加载器的授权配置。[初次重执行](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/unix/loader.c#L576-L600)和[子进程创建](https://github.com/metalsharp/MetalSharp-Wine/blob/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e/dlls/ntdll/unix/loader.c#L694-L713)已有按权限请求 4 KiB 页的逻辑。外层遗留 `WINELOADERNOEXEC` 可能跳过重执行，`WINE_4K_PAGES=0` 会禁用该请求。MiPlay 在启动边界清理继承值，保留加载器自己的决策。窗口适配器和内存诊断从目标进程调用 `getpagesize()`，避免用 MiPlay 或 wineserver 自身的页大小代替游戏值。

### 3. 登录后等待与浏览器子窗口

原有的登录后排查记录含 `ZFProxyWeb.dll` 的线程等待和 `ZFGameBrowser.exe` 退出。重新比较两个固定源码版本，`RtlWaitOnAddress`、`NtWaitForAlertByThreadId`、`NtAlertThreadByThreadId` 三个函数的源码逐字节相同。等待栈只说明线程在等通知，无法单独解释发送方为何退出。

* [浏览器参数补丁](../../Tools/WineWindow/metalsharp-zf-browser.patch) 先精确匹配进程文件名，大小写不敏感，再处理通用启动器策略。避免位置参数中包含其他启动器路径时误追加 Chromium 参数，也不向日志输出原始 IPC 参数。命中时 Wine 输出 `MiPlay: ZFGameBrowser phase=launcher_args result=preserved`。此标记只证明走到参数处理，不能证明创建成功或握手完成。
* [MacGameFix 0043](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/engine/patches/wine-11.23/0043-win32u-shm-surface-flush-without-the-user-lock.patch) 记录的是另一个游戏的 WebView2 登录故障。MetalSharp 也含 CW23950 的跨进程共享窗口表面。`apply_window_pos` 经 `update_surface_region`、`window_surface_set_shape` 和 `window_surface_flush` 可在持有 USER 锁时触发 `WM_WINE_FLUSHSHMSURFACE` 的同步发送。消息路径有 `user_check_not_lock` 检查。
* [本地窗口候选补丁](../../Tools/WineExperiments/MetalSharp16/metalsharp-shm-flush.patch) 只在当前线程持有 USER 锁时延后共享表面发送，保留脏区，等消息循环解锁后重试。其他线程持锁不会误触发此分支。要把这一现象归因到原神，仍需对应浏览器进程的断言、堆栈或受控对照结果。

### 4. CrossArch 的 105 和 Wine 的 USER 锁应分开判断

Apple 的 [errno.h](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/errno.h#L244) 将 105 定义为 `EOWNERDEAD`。[XNU 的 ulock_resolve_owner](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/sys_ulock.c#L441-L462) 在无法把锁值解析为线程端口时也能返回该错误。[等待处理](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/sys_ulock.c#L636-L653)和 [libplatform 的锁检查](https://github.com/apple-oss-distributions/libplatform/blob/main/src/os/lock.c#L539-L555) 都区分了这条路径。公开实现有助于解释错误码，不能从一条 CrossArchitecture 报错推导出某个游戏线程已经退出。

本次对照的两份 Wine 在 `dlls/ntdll/unix/sync.c` 和 `msync.c` 都能使用比较等待。XNU [按操作码区分](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/sys_ulock.c#L502-L526)需要解析持锁线程的操作和普通比较等待。没有依据把 CrossArch 的 105、Wine 的 `user_check_not_lock` 以及游戏等待浏览器通知合并成同一个根因。[退出诊断](../../MiPlay/Domain/Launch/GameExitDiagnostic.swift) 分别匹配完整的 CrossArch 错误和 Wine 的同一行锁检查证据，保留退出事实。正常退出或外部终止信号优先。

### 5. 线程池空转和同步

[MacGameFix 0021](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/engine/patches/wine-11.23/0021-ntdll-timer-relative-overflow.patch) 在 Unix 端限制极大的相对超时。MetalSharp 的 `dlls/ntdll/threadpool.c` 也存在空相对队列取 `MAXLONGLONG` 的路径。转换成相对超时后，服务端再减去稍晚的单调时钟可能产生有符号下溢。[本地定时器候选补丁](../../Tools/WineExperiments/MetalSharp16/threadpool-idle-timer.patch) 仅在仍有对象、相对队列为空时传递无限等待标记，保留普通相对计时、绝对计时和空闲线程退出路径。它改动的是 PE 侧 `ntdll.dll`。

[ARM 补丁选择](https://github.com/MathiasKowoll/MacGameFix/blob/v2.1.0/engine/patches/wine-11.23/build.conf) 还列出 0022、0026、0027、0037。MetalSharp 已在 `dlls/ntdll/unix/unix_private.h` 处理未对齐的 IOSB 状态写入。其余涉及双栈套接字和可选 TCP 行为，目前没有原神的对应错误证据，没有调整网络选项。

两份 Wine 的 `dlls/ntdll/unix/msync.c` 默认值不同。CrossOver 此版本要求显式启用，MetalSharp 默认启用并允许 `WINEMSYNC=0` 关闭。MiPlay 的原神默认配置包含 `WINEMSYNC=0` 与 `WINEESYNC=1`，不能据此断言 MetalSharp 已启用 ESYNC。此次保留原有同步偏好，不改动等待函数。

## 验证与后续验收

[离线复查命令](../../Tools/WineExperiments/README.md#crossover-preview-源码复查)可重跑以下检查。

- 在归档源文件的临时副本上分别应用五个 ARM ntdll 补丁、十六个手柄相关补丁及 0043。三组均按序应用成功。此步骤只验证源码适配。
- 在固定 MetalSharp Git 对象提取的源文件上，将 DualSense、浏览器和两个候选补丁一起应用。UBSan 函数级样本中，嵌套 USER 锁期间发送次数从 2 降到 0，解锁后先模拟一次超时再成功刷新，后续没有重复发送。相对队列空闲时复现的下溢在候选版本中消失。
- Swift 独立样本覆盖两种翻译器、两种后端、旧分支的 DLL 顺序、目录越界和错误链接。两种目录布局各运行 18 个模拟进程用例，包括中文显示名、同名进程、映射中断、PID 复用和混合后端。临时文件与合成摘要测试覆盖损坏备份、发布中断、旧记录和重复恢复。C 环境清理样本只调用过滤函数。单独检查了退出状态分类和脱敏日志导出。
- 当前仓库所含七个 ARM 模块与清单一致。现有二进制没有重新生成。窗口、辅助程序和浏览器补丁的新增逻辑须在对应产物重新构建后生效。两个 Wine 核心补丁仅作为源码候选保留，不自动安装。

真实验证应在用户允许后进行。固定 ARM Wine 版本、CrossArch、GPTK、同一客户端、相同兼容 DLL 和图形选项，先取得基线，每轮只改变一个候选因素。用同一启动编号下的 `launch.arm_runtime_confirmed` 核对 `armTranslator=crossarch` 和 `graphicsBackend=gptk`，记录同一 PID 的页大小、首帧、窗口连续可见时长和进入可操作场景的情况。出现 FEX、DXMT 回退或无法同时确认映射时，不能记作目标组合通过。连续可见 30 秒与登录后成功入场分别判定。
