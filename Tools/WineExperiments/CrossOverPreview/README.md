# CrossOver Preview 20261211 独立 ARM Wine

从 [MacGameFix v2.1.0 的源码归档](https://github.com/MathiasKowoll/MacGameFix/releases/download/v2.1.0/wine-source-crossover-preview-20261211.tar.xz) 编译 Wine 11.23。构建和组装均不查找 CrossOver.app。Wine 内部的 wine.app 是 macOS 加载器，入口为上游 bin/wine 包装器。保留该入口以便 NTDLL 经 reexec_loader 请求 4 KB 页面，不能用指向内部加载器的软链接代替。此目录不修改 MiPlay 的运行时目录或版本列表。

## 本机构建

使用 Apple Silicon、macOS 27 SDK、Xcode 命令行工具、Python 3.10 以上、Homebrew 的 bison、pkg-config、freetype、sdl2、ffmpeg、libusb、gnutls 和 llvm-mingw-20261020-ucrt-macos-universal。需要项目已有的 RuntimeAssets/gptk，具体文件见 gptk.sha256。仓库根目录下执行以下命令，输出目录须不存在。

```sh
nice -n 18 bash Tools/WineExperiments/CrossOverPreview/build.sh \
  /path/to/wine-source-crossover-preview-20261211.tar.xz \
  /path/to/llvm-mingw-20261020-ucrt-macos-universal \
  build/CXPreview-20261211-ARM64
```

源码 SHA-256 为 `19d0b30d10adb560dc51ef66a08d79e9dc932ea11a7e7e4824fbb3e744404b8b`。脚本对补丁前后的 USER 锁、共享窗口刷新和线程池定时器函数运行独立 C 测试。编译限两路，安装目录位于临时目录。失败时保留临时文件与日志。初次手工构建使用 deployment target 15.0，脚本已按所需系统接口提高到 27.0。不要据此推断支持 macOS 15。

## 运行时边界

- Wine 源码提供 ARM64 加载器、wineserver、NTDLL、ARM64EC 和 i386 组件。补丁为加载器设置独立标识，修正共享窗口和定时器行为，并为新前缀的 Wow64/amd64 设置 libcrossarchitecture.dll。
- CrossArch 和 D3DMetal 来自本地 Apple GPTK 4 beta 4。组装脚本核对哈希、PE 架构、翻译器接口、渲染库链接与加载器签名完整性。build-info.json 记录文件和链接。产物仅供本机开发，未评估再分发。
- 后续接入需使用独立新前缀，向 CX_APPLEGPTK_LIBD3DSHARED_PATH 传入产物中 lib/external/libd3dshared.dylib 的绝对路径。不能沿用其他引擎的覆盖 DLL 或既有模拟器注册表值。独立 Wine 不含 FEX 或 DXMT。窗口适配器与手柄驱动由 MiPlay 在启动时提供。初次构建直接链接 Homebrew 的 FFmpeg 61（libavutil 59）与 libusb 1.0，没有 Vulkan 支持，动态加载的 Homebrew 库也未做跨机器验证。

## 签名与验证

源码 configure.ac 对缺失描述文件和临时签名分别给出启动崩溃警告。默认构建只能做静态检查。跨架构权限需要 Apple 授权，详见 [Apple TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)。

获得覆盖 SteveTan.MiPlay.CXWineLoader 和 com.apple.developer.cross-architecture-support 的 macOS 描述文件及相应签名证书后，可单独执行以下命令。该步骤会使用本机签名身份，仅处理新副本。

```sh
python3 -B Tools/WineExperiments/CrossOverPreview/sign_loader.py \
  build/CXPreview-20261211-ARM64 build/CXPreview-20261211-signed \
  /path/to/embedded.provisionprofile CERTIFICATE_SHA1
```

签名脚本只做描述文件字段和静态签名检查。系统授权、设备适用性、翻译器实际加载、图形首帧与登录后稳定性仍要在获准运行后验证。两个脚本都不会启动 Wine、创建前缀或启动游戏。

## 本机复用完整的 ARM Wine 11.22 加载器

本机实验已验证另一条路径。保留 CrossOver 源码构建的 bin/wine、wineserver、ntdll.so 和所有其他模块，在新目录中使用已安装的原版 11.22 wine.app。无需安装 CrossOver，也不需要给自己的加载器重签名。仅适用于本机已有对应组件的场景，未评估分发许可。

```sh
python3 -B Tools/WineExperiments/CrossOverPreview/local_loader.py \
  build/CXPreview-20261211-ARM64 \
  "$HOME/Library/Application Support/MiPlay/WineExperiments/cxpreview-1123-arm64/source/runtime" \
  build/CXPreview-20261211-ARM64-local
```

已安装的 CX Preview 包内保留了经过验证的 11.22 加载器，可以直接用作构建输入，无需保留旧版实验环境。脚本在 APFS 上克隆构建，校验原版加载器的签名、团队、标识、程序和描述文件哈希，并逐项比对其余组件。新版本的加载器须重新验证。描述文件只覆盖各自的应用标识，不能给 MiPlay 的新加载器直接使用。MetalSharp 16.0 启用了 Hardened Runtime 和额外的 JIT 权限，本次与新核心搭配在 virtual.c 的 set_mem_area_state 触发地址对齐断言，原因未定。

在 macOS 27.4 上用 llvm-mingw x86_64-w64-mingw32-clang 编译 d3d11_probe.c 并链接 -ld3d11。使用独立 WINEPREFIX、上述 GPTK 路径、DYLD_FALLBACK_LIBRARY_PATH=/opt/homebrew/lib:/usr/lib、WINEDLLOVERRIDES=mscoree,mshtml= 运行 bin/wine。探针创建设备后等待 32 秒，没有创建交换链或游戏窗口。每次组装生成的清单默认标为未测试，独立测试记录只适用于对应产物。

## MiPlay 中的本机实验版

主程序「设置 → Wine 环境」中的 CrossOver Wine 11.23 仅使用本机构建。分发目录的资源哈希对应源码，不能当作可安装的二进制。首次安装要在 MiPlay 未运行时，将 local_loader.py 的产物放到独立的 source/runtime。以下操作不覆盖已有环境。

```sh
root="$HOME/Library/Application Support/MiPlay/WineExperiments/cxpreview-1123-arm64/source"
mkdir -p "$root" && test ! -e "$root/runtime" && cp -cR build/CXPreview-20261211-ARM64-local "$root/runtime"
```

选择该版本会使用独立前缀。游戏图形后端须为 GPTK，原有 FEX 偏好只在其他支持该选项的引擎中生效。首次初始化会禁用可选的 Mono 和 Gecko 安装界面，避免隐藏的安装器阻塞 wineboot。窗口和触觉模块由 MiPlay 在游戏进程启动前部署，结束后恢复。

## 窗口、首帧和 DualSense

ARM 窗口适配器重导出本版本原有的 winemac.so，沿用设置中的标准或沉浸式窗口选择。沉浸模式下将指针停在左上角 1.5 秒可显示窗口按钮。首帧通知与内存诊断使用 WineMetalLayer 的呈现回调，仅在对应功能启用时工作。

在仓库根目录使用以下命令重新构建触觉模块。脚本使用上面的源码归档和 LLVM 工具链，写入项目资源并更新替换模块的校验值。首次手工构建使用 deployment target 15.0，脚本与 Wine 构建脚本统一为 27.0。

```sh
bash Tools/WineExperiments/CrossOverPreview/build_dualsense.sh \
  build/CXPreview-20261211-build-record/wine-source-crossover-preview-20261211.tar.xz \
  build/ARMHaptics/llvm build/CXPreview-20261211-ARM64-local
python3 Tools/WineCompatibility/arm_modules.py
```

触觉驱动包含 WineBus、CoreAudio、MMDevice 和 DirectInput 的五个文件。仅支持原生触觉的游戏在获得独占桥接会话后部署。运行时原件与项目替换件分开校验，重编 Wine 后需核对 ARMWindowDeployment 与 ARMModuleDeployment 中的原件哈希。若原件或替换件不匹配，保留原驱动。不要把 MetalSharp 的组件放到本版目录中。

## 绝区零的 MetalFX 透传实验

仅 CrossOver Preview + GPTK + 绝区零 DX12 在独立前缀中补齐 _nvngx.dll 别名和相应 Unix 桥接。与 nvngx.dll 一样使用固定版本的 Apple ARM64 模块。这个选择影响 Wine 装载顺序，无法改变 Streamline 在加载前直接读取游戏目录文件的行为。不要把两个文件名当作两个不同的功能接口。

[OptiScaler 上游](https://github.com/optiscaler/OptiScaler)与[社区实验分支](https://github.com/vm99cs8fnw/OptiScaler-witcher3-skipspoof/releases/tag/v0.9.4-witcher3-metalfx)不是同一构建。实验分支 4c271ae 转发 DLSS-G，308613e 处理 Reflex 帧编号。它含有其他游戏专用逻辑，可能改变游戏行为。没有验证绝区零兼容性、线上服务许可或账号风险。本地构建使用独立生成的资源，不将第三方二进制提交到仓库。

从项目根目录执行以下命令生成本地构建资源或读取已有日志。prepare 要求发布页的 essentials.7z，输出到 RuntimeAssets/ZZZ-MetalFX-308613e，拒绝覆盖。inspect 的第三个参数可省略。

```sh
python3 Tools/WineExperiments/CrossOverPreview/optiscaler.py prepare /path/to/essentials.7z
python3 Tools/WineExperiments/CrossOverPreview/optiscaler.py inspect /path/to/game /path/to/Player.log --opti /path/to/OptiScaler.log
```

配置让 DLSS 调用进入 Apple NGX 并关闭 OptiScaler 自己的插帧和 FSR 输入。游戏原生 DLSS-G 经实验分支转发。没有将 FSR 自动转换为 MetalFX。检查同一次启动中 NGX 创建、求值及呈现的证据。强制报告功能支持、菜单可用、RTX 名称和单次求值成功均不足以证明持续插帧。日志只统计已记录的消息，不能据此计算帧率。最终须分别验证 MetalFX Temporal 和 Frame Interpolator 的实际运行状态。

本地生成资源后重新构建。绝区零 CrossOver Preview + GPTK + DX12 启动时申请安装锁，在校验完成后临时移开哈希匹配的旧 Apple NGX，先写同步日志配置再以 winmm.dll 加载代理，保留 GPTK 的 DXGI 入口。缺少资源、校验失败、现有代理或未知 NGX 会阻止该配置启动。退出、启动中断或下次启动校验前恢复。请保留 .miplay-optiscaler-winmm-308613e 或旧版 .miplay-optiscaler-308613e 目录直至恢复完成。若文件被外部修改，先确认游戏退出并另存冲突文件，再重试恢复。OptiScaler.log 留作诊断。启动记录中的 optiScalerStaged 只说明部署完成。

### 绝区零时域超分诊断

图形设置中的「仅超分（实验性）」或 MiPlay 的进程环境变量 `MIPLAY_ZZZ_SR_ONLY=1` 用于单独测试超分。只在绝区零 CX Preview + GPTK DX12 下请求 Wine 不装载 sl.dlss_g，跳过 OptiScaler，不删除游戏插件。默认保留帧生成。两种模式都会临时移开已知旧版 Apple NGX，退出后按哈希恢复。独立的 .miplay-apple-ngx-1 事务不持有其他 DLL。

核对同一次启动的 launch.log、Player.log 及 Diagnostics/GameMemory/ZenlessZoneZero/<session>/metalfx.jsonl。后者依赖已创建诊断会话、进程识别及系统 metalperftrace。每约 1 秒记录各图层统计和累计 Streamline 错误，前 121 条采样中每 15 条检查一次 PE 映射，目标模块齐全后停止扫描。若插件接受日志环境变量，同目录的 streamline.log 会提供额外错误信息。interpolationWindows 按图层和尺寸统计有插帧活动的窗口，保留各指标样本数。呈现帧率不能直接折半推算基础帧率。映射可能经过 Wine 临时文件，未观察到模块无法证明其不存在。系统缺少字段、多个图层、跨会话或混用其他超分时，不能直接归因。日志按接收时间关联，管道和游戏写日志可能延迟。

```sh
python3 Tools/WineExperiments/CrossOverPreview/optiscaler.py inspect "/path/to/game" "/path/to/Player.log" --wine "/path/to/launch.log" --metal "/path/to/metalfx.jsonl"
```

判断依据为单独选择 DLSS 超分时主显示图层多个连续窗口 temporal 大于零，切换关闭后回落，并核对 Apple NGX 装载路径。工具的 temporalObserved 只说明有图层出现过时域计数，null 表示缺少计数。即便统计为正也不能单独证明某个 NGX API 调用成功。帧生成和超分分别判断。

绝区零 CrossOver Wine + GPTK DX12 默认开启实验性帧生成优先，保留系统缓冲数量并跳过 OptiScaler 代理。仅超分模式不启用此策略。对照测试时固定场景、刷新率和分辨率，核对两次启动的代理和低延迟状态，避免同时改变多个变量。

默认保留 Wine 警告和错误。需要模块加载详情时用 MIPLAY_ZZZ_TRACE_MODULES=1 启动 MiPlay。仅超分对照请固定低延迟为关闭，保持相同场景和输出尺寸。temporalOnlyWindows 要求时域计数为正且插帧计数明确为零。按图层、输出尺寸和平均面积比例分别统计。
nestedProxyReleases 仅统计同一线程连续释放且外层目标指向内层的记录。presentHookWarnings 统计警告行，不能用来估计丢帧数。latencyChanges 记录队列调整，不能据此判定 Flip Metering 成功。仅超分不提供 DLSS-G，也无法修复驱动的 SetFlipConfig 实现。
