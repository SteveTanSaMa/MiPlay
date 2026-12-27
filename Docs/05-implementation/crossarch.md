# ARM Wine + CrossArch（实验性）

在 MiPlay 的「设置 → Wine 环境 → Wine 版本」中选择 ARM Wine。未安装时先下载。设置针对所有游戏，在下次启动时生效。默认版本仍是 WineForge，切回后使用原有的 x86 环境。各版本共用游戏安装目录，实验性 Wine 在 `MiPlay/WineExperiments` 下按游戏保存独立环境。

| 版本 | 最低系统 | 翻译器和图形组件 |
| --- | --- | --- |
| MetalSharp Wine 16.0 ARM64 | Apple 芯片，macOS 27.0 | 使用签名包自带的 CrossArch 或 FEX、GPTK 4.0 beta 4 或 Mullion（DXMT） |
| Wine 11.22 Alpha 1 ARM64 | Apple 芯片，macOS 26.4 | MiPlay 在游戏专属环境部署翻译器与图形组件。Wine 包最低系统要求不能保证 Apple 框架均能加载 |

两种图形后端默认请求 CrossArch。在「设置 → 原神 → 游戏兼容性 → ARM Wine 翻译器」可以手选 FEX。这个选择只影响该游戏的 ARM Wine 会话，推荐配置会保留翻译器选择。选回 CrossArch 即可恢复默认。MetalSharp 自身在 CrossArch 初始化失败后可能改用 FEX，不会由此改写设置。

## 窗口、手柄和 DLL

- 两个 ARM 版本都可尝试部署窗口适配器。部署成功后可按设置启用沉浸式窗口，支持首帧通知和内存诊断。适配器版本与 Wine 驱动不匹配时保留原驱动。
- MetalSharp 在支持的游戏上可使用原生 DualSense 触觉。需要取得手柄桥接会话并完整校验五个匹配的驱动文件。Wine 11.22 ARM64 不使用此驱动组。
- 在游戏兼容性设置中可导入兼容 DLL 并控制启动时是否替换。MiPlay 校验官方文件后才应用已选 DLL。原神还会按客户端地区临时移开插件目录中的 Vulkan 加载器。退出后还原，异常中断后在下次校验前恢复。
- 原神的 MetalSharp 浏览器适配按独立的一组 Wine 文件管理。它保留 `ZFGameBrowser.exe` 收到的原始参数，与导入的游戏兼容 DLL 分开记录。

## 如何读启动记录

以下事件对应当前源码。请按同一启动编号查看，涉及映射时还要核对游戏进程号。`_requested` 表示请求，`_staged` 表示文件准备完成，`_loaded` 表示采样确认了对应映射。

| 事件或字段 | 可得出的结论 |
| --- | --- |
| `launch.crossarch_requested` 或 `launch.fex_requested` | MetalSharp 收到此次翻译器选择 |
| `launch.crossarch_staged` 或 `launch.fex_staged` | Wine 11.22 的翻译器文件部署完成。该分支通过 `Wow64\amd64` 默认值所指的 `xtajit64.dll` 选择翻译器，同时维护私有运行时和 prefix 两份文件 |
| `launch.crossarch_loaded` | 同一游戏进程同时映射本次私有 Wine 的 `ntdll.so`、CrossArch 桥接库和框架，没有看到 FEX 桥接库 |
| `launch.fex_loaded` 或 `launch.crossarch_fallback_fex` | 前者为手选 FEX 后确认映射，后者为请求 CrossArch 后观测到 FEX。残留的 CrossArch 框架不会覆盖 FEX 证据 |
| `launch.gptk_loaded` 或 `launch.dxmt_loaded` | 前者确认 D3DMetal 框架和共享库，后者确认 `winemetal.so`。同时出现两套证据时保留未确认状态 |
| `launch.gptk_fallback_dxmt` | 请求 GPTK，采样看到 DXMT |
| `launch.arm_runtime_confirmed` | 同一进程连续两次同时确认请求的两个组件。目标组合应有 `armTranslator=crossarch` 和 `graphicsBackend=gptk`，并核对 `processIdentifier` |
| `launch.arm_runtime_fallback` 或 `launch.arm_runtime_unconfirmed` | 前者表示同时观测到的组合与选择不同，后者表示分别观察到两项、但未能同时确认 |
| `*_unconfirmed` | 在限时采样中未确认，不能推定加载失败。游戏提前退出或任务取消也可能没有完整采样记录 |
| `launch.compatibility_dll_staged`、`launch.vulkan_loader_staged`、`launch.zf_browser_staged` | 依次确认用户导入的兼容 DLL、Vulkan 加载器移开、浏览器适配文件三项独立操作 |
| `wineWindowDriverApplied`、`nativeDualSenseApplied`、`reasonCode` | 窗口和触觉模块部署结果及原因。手柄桥接占用与文件不匹配分开记录 |

诊断在启动健康检查之后最多采样约 20 秒。连续两次对上同一 PID、启动时间和私有 Wine 映射才确认对应组件。`page_size` 以游戏进程中窗口或内存诊断的输出为准。模块映射不能证明首帧、触觉输出或成功进入场景。详见[CrossOver 源码对照和候选补丁](../01-research/crossover-preview-20261211.md)。


## 历史记录（2026-12-19，Wine 11.22）

本机使用 Wine 11.22 Alpha 1 ARM64、FEX、DXMT ARM64X（654f547），开启已导入的兼容 DLL 替换。进程实际映射 aarch64-unix 下的 Wine、libarm64ecfex.so 和 winemetal.so。Unity 记录登录界面已显示，系统窗口列表每 250 毫秒采样一次，同一原神窗口连续可见 30.13 秒。全屏 Wine 窗口的图层可能为 27，不能只检查图层 0。验证截至登录界面。

该次排查曾在 GPTK 下分别观测到 FEX 执行访问冲突和 CrossArch 锁错误 105。以上 30.13 秒只对应当时的 FEX + DXMT 登录界面，不能计入 MetalSharp + CrossArch + GPTK 或登录后入场的验收。
