# Wine 版本与验证记录

在 MiPlay 的「设置 → Wine 环境 → Wine 版本」中选择 WineForge 或 [ARM Wine + CrossArch（实验性）](../../Docs/05-implementation/crossarch.md)。选择对所有游戏生效，下次启动时应用。每款游戏分别保存图形后端和版本对应的 Wine prefix。

## CrossOver Preview 源码复查

见[原神与 CrossOver Preview 20261211 源码对照](../../Docs/01-research/crossover-preview-20261211.md)。以下命令从项目根目录执行，使用 Python 3.9 及以上、Git 和带 UBSan 的 Clang。只处理离线输入和临时副本，不启动 Wine、MiPlay 或游戏。

- `RELEASE` 目录放置 [MacGameFix v2.1.0](https://github.com/MathiasKowoll/MacGameFix/releases/tag/v2.1.0) 的 `wine-source-crossover-preview-20261211.tar.xz`、`catalog.json`、`modules.json` 和 `plugins.json`。
- `MGF` 指向该标签的仓库，包含构建产物和补丁。`WINE_1123` 指向 [wine-mirror 的 wine-11.23 源码归档](https://github.com/wine-mirror/wine/archive/refs/tags/wine-11.23.tar.gz)。
- `MS_WINE` 指向含有 [MetalSharp 16 的 Wine 提交](https://github.com/metalsharp/MetalSharp-Wine/tree/00e93fb8c0536e968f4edb462bc8892fcf0d4d9e) 的 Git 仓库，脚本读取固定 Git 对象，不使用工作区的改动。仅审计 CrossOver 归档和清单时，可省略两个可选参数。

```sh
python3 -B Tools/WineExperiments/audit_crossover.py "$RELEASE" "$MGF" \
  --upstream "$WINE_1123" --metalsharp-wine "$MS_WINE"
python3 -B Tools/WineExperiments/MetalSharp16/test_patches.py "$MS_WINE"
python3 -B Tools/WineCompatibility/arm_modules.py
```

第一项验证归档、补丁组和发布摘要。第二项在临时目录共同应用 DualSense、浏览器、共享窗口和定时器补丁，从提交中提取函数比较修改前后的行为。测试用替身代替窗口消息和 Wine 服务器。第三项只读校验仓库中七个 ARM 模块的架构和 SHA-256。`--record` 供驱动构建脚本在产物完成后刷新自己负责的条目。

`MetalSharp16/metalsharp-shm-flush.patch` 和 `MetalSharp16/threadpool-idle-timer.patch` 是独立的 Wine 核心候选补丁。六模块驱动脚本会关闭部分 Wine 依赖，不能用于生成替代的 `win32u.so` 或 `ntdll.dll`。这两项需要单独使用[同版完整构建配置](https://github.com/metalsharp/MetalSharp-Wine/blob/v16.0/scripts/build-wine.sh)，核对依赖、导出、服务端协议与签名后再做受控验证。MiPlay 当前没有自动部署它们。

## Wine 存储测量

| 项目 | 大小 |
| --- | ---: |
| Wine 11.0-1 展开后 | 2,082 MiB |
| WineForge 11.22 x86_64 展开后 | 719 MiB |
| 两个版本中完全相同的文件 | 6.02 MiB |
| WineForge 完整重压缩为 tar.zst | 174.38 MiB |
| 以 11.0-1 为基线的 WineForge 逐文件差分负载 | 163.74 MiB |

逐文件比较 SHA-256，尝试用同路径的旧文件做 `zstd --patch-from`，仅保留比单文件独立压缩小的差分。1,608 个差分文件解出后逐个核对 SHA-256。差分结果尚未计入清单及元数据，仍需完整展开才能执行。

同一版本的独立环境已使用 APFS clonefile。隔离测试中，克隆 128 MiB 文件后卷的可用空间未减少，修改克隆中的 4 KiB 后原文件保持原样。Finder 或 `du` 可以把共享块计入每个路径。后续增加版本时，可将闲置版本保留为官方压缩包，按需校验并展开。回收展开目录前应确认没有运行中的会话或待恢复的图形部署，游戏 prefix 独立保留。等有多个同源构建可对照时，再决定是否引入带版本与校验值的单跳差分。 [Apple APFS 文档](https://developer.apple.com/documentation/foundation/about-apple-file-system) · [Zstandard 参数](https://github.com/meta/zstd/blob/dev/programs/zstd.1.md)

## CDC 差分实验

将两套 Wine 的普通文件用 64 字节窗口的 Buzhash 按内容切块，使用 SHA-256 查找相同块，允许跨路径复用。差分包包含新版独有数据、块索引及文件清单，使用与完整包相同的 Zstandard 压缩等级。下表的跨版本复用按 WineForge 展开后的字节计。 [Borg 的 Buzhash 切块说明](https://borgbackup.readthedocs.io/en/stable/internals/data-structures.html)

| 目标块大小 | 跨版本复用 | 压缩差分包 | 比完整包小 |
| --- | ---: | ---: | ---: |
| 16 KiB | 103.43 MiB | 128.14 MiB | 26.52% |
| 4 KiB | 150.14 MiB | 122.92 MiB | 29.51% |
| 1 KiB | 172.71 MiB | 119.81 MiB | 31.30% |
| 512 B | 181.56 MiB | 119.83 MiB | 31.29% |

四种配置都解压实际产出的差分包并从基线重组 3,978 个文件，逐个核对 SHA-256。1 KiB 方案还在临时目录完整还原，`wine` 和 `wineserver` 通过原开发者签名验证，`wine --version` 返回 WineForge 11.22。4 KiB 配置相比 1 KiB 仅多约 3 MiB，目标文件的块索引从约 76 万项减至 20 万项，可作为实用起点。上表记录早期原型，正式归档见下文。

切回稳定版后，MiPlay 在没有活动会话或待恢复记录、且有通过校验的归档时回收 WineForge 的展开目录。各游戏的 prefix 保留在原路径。切回 WineForge 后会从归档还原运行时，游戏下次启动时复用原来的 prefix。差分或基线校验失败时使用已缓存的官方 DMG，缺少可用缓存时从官方发布页下载。

## 构建 WineForge 4 KiB 差分包

打包工具需要 macOS、Xcode 命令行工具、Python 3.11 或更新版本，以及 `zstd`。从 [WineForge 0.6.0.9 发布页](https://github.com/Alien4042x/WineForge/releases/tag/0.6.0.9) 取得原始 DMG，从 [Wine 11.0-1 发布页](https://github.com/yaagl/anime-game-wine/releases/tag/wine-crossover-11.0-1-signed) 取得官方 `tar.xz` 作为基线。

```sh
python3 Tools/WineExperiments/build_wine_cdc.py \
  --stable-archive '/path/to/wine-crossover-11.0-1-osx64-signed.tar.xz' \
  --wineforge-dmg '/path/to/WineForge.dmg' \
  --output-dir build/WineCDC
```

工具校验两份官方包的大小和 SHA-256，只读挂载 DMG，并核实 WineForge 应用、加载器与 wineserver 的开发者签名。差分基线避开早期 MiPlay 会改写的四个渲染模块。它再对装包前的目标文件逐个重组并核对 SHA-256，生成 `WineForge-11.22-4KiB.cdc.zst` 和记录大小、SHA-256 的 JSON。差分内的路径相对各自运行时根目录。MiPlay 以应用中固定的包大小和 SHA-256 为依据。本次实际发布格式的包为 140,144,979 字节（133.65 MiB），比官方 230,930,013 字节的 DMG 小 39.3%。对照表中的 122.92 MiB 使用了带有本机渲染模块的基线。

上面的命令将生成包放在 Git 忽略的 `build/WineCDC`，可单独分发。发布构建可将 SHA-256 与 MiPlay 发行清单一致的差分放入 `RuntimeAssets/wine-cdc/`，Xcode 会将该文件复制到 App 资源目录。

```sh
mkdir -p RuntimeAssets/wine-cdc
cp build/WineCDC/WineForge-11.22-4KiB.cdc.zst RuntimeAssets/wine-cdc/
```

构建后续版本的差分前，先在发行清单登记目标的官方归档和 SHA-256。以下命令以 WineForge 0.6.0.9 为例。工具根据基线和目标的发行配置读取归档，输出单跳差分和待登记的大小、SHA-256。

```sh
python3 Tools/WineExperiments/build_wine_cdc.py \
  --baseline-tag wineforge-11.22-0.6.0.9 \
  --baseline-archive '/path/to/WineForge-0.6.0.9.dmg' \
  --target-archive '/path/to/new/WineForge.dmg' \
  --target-tag "$WINEFORGE_TARGET_TAG" \
  --output-dir build/WineCDC
```

在发行清单的目标条目中记录验证过的差分文件名、大小、SHA-256 和基线标识。已安装的基线源目录可直接提供基准文件。运行时差分使用期间会锁定基线，已登记为基线的源目录也会保留。基线缺失或校验失败时使用目标的官方归档。已有 YAAGL → WineForge 0.6.0.9 的缓存仍可复用。[发行清单](../../RuntimeAssets/wine-distributions.json)

## ARM64 历史实验

以下为已退出版本选择的 ARM64 实验记录。

在 Apple Silicon、macOS 26.4 或更高版本及已安装 MinGW x86_64 工具链的环境运行：

```sh
python3 Tools/WineExperiments/smoke_runtime.py --compact \
  --wine-archive '/path/to/wine-11.22-alpha-1-arm64.tar.xz' \
  --dxmt-archive '/path/to/dxmt-654f547ffab4e0c395ee368aad52bb4586b04576.zip'
```

脚本验证锁定归档、ARM64 加载器签名和版本，在临时目录初始化全新 prefix 并执行合成 x64 PE。提供 DXMT 归档时，还会调用生产部署与恢复代码，运行 180 帧 D3D11 绘制并核对 `winemetal.so` 的映射。`--compact` 匹配实验环境的路径结构和长度。`--production-depth` 保留此前较深路径的复现方式。

macOS 27.3 上，runtime 路径为 150 字节的布局完成了 x64 PE 执行、180 次 `Present`、ARM64 Metal 桥接映射及退出恢复。runtime 路径为 219 字节的旧布局在 `wineboot` 退出 53，并报告 `kernel32.dll` 加载失败。缩短目录是实验环境的启动条件。脚本输出和 `results.json` 留在本次 `/private/tmp/miplay-arm64-smoke-*` 目录。合成程序以固定速率请求呈现，绝区零性能需单独实测。

## GPTK 4.0b3 架构核对

本机导入的 Apple 评估环境中，`libd3dshared.dylib` 和 `D3DMetal.framework/Versions/A/D3DMetal` 都是单架构 x86_64 Mach-O。对同一份文件分别执行 `dlopen`，arm64 进程收到 `incompatible architecture`，x86_64 进程成功加载。在隔离的稳定版 Wine 11.0 环境中，合成程序加载了与 Apple 组件匹配的 `d3d12.dll`、`d3d12core.dll` 和 `dxgi.dll`，完成了命令提交与 fence 等待。11.22 ARM64 使用这份 GPTK 时，D3D12 测试程序在导入阶段退出。稳定版和 11.22 x86_64 实验版均可搭配这份 GPTK 使用。[Apple Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/) · [YAAGL 的运行时架构定义](https://github.com/yaagl/yet-another-anime-game-launcher/blob/780ef1a12dc52432c6f86f0247c0991a724003c7/src/wine/distro.ts#L103-L119)

## x86_64 Direct3D 12 与 DLSS 兼容

MiPlay 从 [WineForge 0.6.0.9](https://github.com/Alien4042x/WineForge/releases/tag/0.6.0.9) 获取包含 Wine 11.22 的 DMG，校验 SHA-256 和开发者签名后提取 Wine 引擎。游戏使用独立的 prefix，并复用「图形组件」里选中的 GPTK。要启用超分辨率兼容，请打开「通用 → DLSS 兼容（实验性）」。

在 Apple M1 Pro 和 GPTK 4.0b3 上，x64 测试程序成功创建 D3D12 设备、提交命令并等待 fence。打开 DLSS 兼容后，NGX 初始化成功并报告 `SuperSampling.Available=1`。这项测试仅验证超分能力查询，游戏画面菜单和实际帧率需在同一场景中确认。

## ARM64 Direct3D 12 合成验证

这项测试使用 Wine 11.22 ARM64、VKD3D-Proton 和配套 MoltenVK。运行条件为 Apple Silicon、macOS 26.4 或更高版本、MinGW x86_64 C++ 工具链、`zstd` 和约 2 GiB 临时空间。MiPlay 应用使用内置 Zstandard 解压器。实测系统为 macOS 27.3。运行此独立对照脚本前从各发布页取得以下归档，脚本逐一校验 SHA-256。

| 归档 | SHA-256 | 来源 |
| --- | --- | --- |
| `wine-11.22-alpha-1-arm64.tar.xz` | `45480533a1b4bb7cbf6d1dc2ae05dee4546b2e655dd064b661621c3efd506ba1` | [YAAGL Wine 11.22-alpha1](https://github.com/yaagl/anime-game-wine/releases/tag/wine-11-22-alpha1) |
| `vkd3d-proton-v6.0-arm64.tar.zst` | `ba78fe200fd800ba9385b11b9d7c403a515429625d8278b19eaa7457d1326311` | [VKD3D-Proton-MacOS 6.0](https://github.com/metalsharp/VKD3D-Proton-MacOS/releases/tag/v6.0) |
| `moltenvk-v6.0-universal.tar.zst` | `b9b1fe1bcea6f1005e9856473ee755afca2c343d8148cb1bf6e06006bccfc5eb` | [VKD3D-Proton-MacOS 6.0 配套 MoltenVK](https://github.com/metalsharp/VKD3D-Proton-MacOS/releases/tag/v6.0) |

```sh
python3 -B Tools/WineExperiments/smoke_d3d12.py \
  --wine-archive '/path/to/wine-11.22-alpha-1-arm64.tar.xz' \
  --vkd3d-archive '/path/to/vkd3d-proton-v6.0-arm64.tar.zst' \
  --moltenvk-archive '/path/to/moltenvk-v6.0-universal.tar.zst'
```

合成测试在私有临时目录初始化新 prefix，再将 VKD3D 包中 `aarch64-windows` 的 `d3d12.dll`、`d3d12core.dll` 与同包 `x86_64-windows` 的 `dxgi.dll`、`d3d11.dll`、`d3d10core.dll` 部署到该 prefix。保留配套 `vkd3d.conf`、`dxvk.conf`、Vulkan ICD 清单、`libMoltenVK.dylib` 及相邻的着色器转换库。脚本只启动合成 AMD64 PE。

- 使用 Wine 自带 Vulkan loader 和 MoltenVK ICD 时，DXVK 没有在创建 instance 时开启 `VK_KHR_portability_enumeration`，因此 loader 拒绝枚举设备，`D3D12CreateDevice` 返回 `0x80004005`。独立对照使用 `dxvk-macos-v3.1.1-macos.4-arm64x.tar.zst` 的 DXGI 也出现相同结果，归档 SHA-256 为 `627ab2302f9425b28de6235b89c6ccbed562d7b1e3ee32720e5fb0045b625e09`。 [DXVK-MacOS 3.1.1-macos.4](https://github.com/metalsharp/DXVK-MacOS/releases/tag/v3.1.1-macos.4)
- 使用发布包提供的直接加载方式，将临时目录中的 `libvulkan.dylib` 和 `libvulkan.1.dylib` 指向配套 MoltenVK，设定当前测试进程的 `DYLD_LIBRARY_PATH`。合成 PE 创建 D3D12 设备和命令队列，复制 256 字节的 GPU 缓冲区，等待 fence 后验证读回内容。通过条件包含 dyld 实际载入 MoltenVK ARM64 切片的 UUID。在 M1 Pro 上，独立的交换链测试还完成了 120 次清屏和呈现，查询到的最高 D3D 功能级别为 12_1。实际游戏的帧时间和长期内存占用需单独采集。

应用启动链路也做过隔离验证。生产组件仓库和部署逻辑写入临时 prefix 后，签名的 GameLauncher 通过 LaunchServices 启动了合成 x64 程序。程序确认 D3D12 功能级别 12_1，120 次呈现成功，GPU fence 到达 120。两个 Metal 采样窗口分别记录 47 帧和 44 帧，启用 MetalFX 的帧数均为零。首次运行创建了着色器缓存。退出时 wineserver 自行结束，部署记录移除，原文件字节全部还原。

脚本在验证私有 wineserver 已退出后清理 Wine、prefix 和提取的组件。小型日志与 `results.json` 留在输出中给出的 `/private/tmp/miplay-arm64-d3d12-*` 目录。

## FEX 与 DXMT 内存策略

- 固定 Wine 包中的 `libarm64ecfex.dll` 包含 `FEX_DISABLEL2CACHE`、`FEX_DYNAMICL1CACHE` 和 `FEX_DISKCACHEMEMORYSIZE`。所查 FEX 上游默认关闭 L2、动态调整 L1，并为可选持久化代码缓存设置零额外内存。上游 L1 每线程最多占 16 MiB，进一步收紧查找缓存可能引入卡顿。实际 DLL 确认了选项名称，内置生效值和实机收益仍待测定。MiPlay 沿用运行时默认值。 [FEX 配置定义](https://github.com/FEX-Emu/FEX/blob/490bb02f6e6b7b50f17049e5bb254bd5a6a2b779/FEXCore/Source/Interface/Config/Config.json.in) · [FEX 查找缓存](https://github.com/FEX-Emu/FEX/blob/490bb02f6e6b7b50f17049e5bb254bd5a6a2b779/FEXCore/Source/Interface/Core/LookupCache.h)
- 配套 DXMT 的 `DXMT_SHADER_CACHE` 控制持久化着色器数据库。`QueryVideoMemoryInfo` 使用 Metal 的建议工作集和当前分配值。暂存、复制和参数缓冲块在指令缓冲完成后按序列回收，固定版本没有配置时的回收阈值。MiPlay 保留着色器缓存和既有 GPU 回收策略。 [着色器缓存](https://github.com/3Shain/dxmt/blob/654f547ffab4e0c395ee368aad52bb4586b04576/src/dxmt/dxmt_shader_cache.cpp#L21) · [显存信息](https://github.com/3Shain/dxmt/blob/654f547ffab4e0c395ee368aad52bb4586b04576/src/dxgi/dxgi_adapter.cpp#L236) · [指令完成与回收](https://github.com/3Shain/dxmt/blob/654f547ffab4e0c395ee368aad52bb4586b04576/src/dxmt/dxmt_command_queue.cpp#L196)
- 绝区零同一次对照中，20 分钟末尾实验版和稳定版的 Metal 分配分别约 3317 MiB 和 3569 MiB，物理内存占用分别约 13.14 GiB 和 9.76 GiB。两类指标独立报告。物理内存差额仍需按分配类别采样才能归因。

## 实验版原生堆内存

ARM64 实验期间，「节省内存」默认开启。旧开关在下次游戏启动时传入 `MallocSpaceEfficient=1` 或 `0`，启动日志的 `launch.memory_policy` 记录本次选择。该参数控制 macOS 原生堆分配器对空闲页的保留和归还。高频分配可能增加耗时。实现细节见 [Apple libmalloc](https://github.com/apple-oss-distributions/libmalloc/blob/c49dafa25f1efe8607701ae6014a663ad2ee437f/src/malloc.c#L1736-L1759)。

在项目目录可运行一个隔离的原生分配负载。该负载反复分配并释放约 145 MiB，同时校验保留的数据。输出包含进程物理占用字节数及分配循环耗时。

```sh
probe_dir=$(mktemp -d)
clang -arch arm64 -O2 -Wall -Wextra -Werror Tools/WineExperiments/allocator_probe.c -o "$probe_dir/allocator_probe"
env -u MallocSpaceEfficient "$probe_dir/allocator_probe"
env MallocSpaceEfficient=1 "$probe_dir/allocator_probe"
```

在 M1 Pro、macOS 27.3 上交错运行各四次，工作集峰值均约 147 MiB。最后一次释放后 100 ms 的物理占用中位数从 70.35 MiB 降至 1.78 MiB，八轮分配与释放的总耗时中位数从 0.072 秒升至 0.237 秒。另用同一独立 prefix 和 ARM64 DXMT 交错运行四次合成 D3D11 程序，每次完成 240 次呈现。两轮各自内存中位数的平均值从 80.0 MiB 降到 76.5 MiB，四轮耗时均在 8.2–8.4 秒。实际游戏仍需以相同 Wine、画质和场景重新采集。

[CrossOver Preview 20261211 独立 ARM Wine 构建与签名说明](CrossOverPreview/README.md)（仅开发验证）。
