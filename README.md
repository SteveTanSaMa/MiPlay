# MiPlay

面向 Apple Silicon Mac 的米哈游游戏启动器，使用 Wine 与 DXMT／GPTK 运行 Windows 游戏。原神、崩坏：星穹铁道和绝区零可管理国服、国际服和 B 服客户端。应用部署目标为 macOS 26.0。

## 当前功能

- 在主页的“添加游戏”菜单下载或定位客户端。安装后在“设置 → 对应游戏 → 切换区服”选择目标渠道。转换使用现有安装目录，复用匹配资源并分批安装变化文件。已校验的 EXE、DLL 和 B 服 SDK 在缓存限额内保留，切回同一版本时可复用。
- 新装或转换到 B 服时会验证官方登录 SDK。启动前会检查目录渠道及登录组件。B 服的常规更新和修复由对应的官方启动器处理。
- 托管 Wine 环境、启动与退出状态恢复；设置窗口再次打开时跟随当前桌面。游戏详情集中展示安装目录、截图目录、版本及完整性检查，截图目录入口打开安装位置下的 `ScreenShot` 文件夹。
- Sophon 下载、版本更新、预下载、断点续传和带进度的完整性检查。
- 正式更新按文件分批安装，保留中断进度并释放不再需要的旧源，降低临时磁盘占用。更新成功并登记后，清理该目标版本已归属的预下载缓存；中断更新与未来版本缓存保留。
- 游戏新闻和背景素材；优先选择含视频的背景组，无视频时回退第一组。背景图与 Theme 直接显示原始 WebP，兼容旧 PNG 缓存；图片先显示，视频在后台转码。历史背景缓存默认关闭，可按游戏单独开启。
- 按游戏管理运行选项，以及统一的主界面和设置页。主页按钮统一字号，图标与主操作提供轻微悬停放大；文字和符号按控件背后的局部背景自适应着色，兼顾原生 Liquid Glass 与辅助功能。
- 左侧游戏图标支持拖动排序并自动保存；拖动时图标抬起、其余图标让位，设置入口固定在底部。选中短线的位置与背景配色同步过渡，右键菜单提供上移、下移操作。文字和短线配色按背景与显示区域缓存并后台保存，切换游戏及重开应用可复用，背景或 Theme 改变后重新计算。
- 每游戏独立选择 DXMT 或 GPTK（D3DMetal）。“通用”设置分别提供 DXMT、GPTK、LSFG 三个分组，每组统一为版本、下载、导入三行。三个版本菜单均可切换已安装或已导入的版本；DXMT 内置官方 v0.81（附 LGPL 许可证和对应源码），GPTK 内置 Apple 4.0 beta 4（按 Apple 非商业授权使用，并随包保留原始许可证及致谢），两者均供首次使用和回退，用户导入版本优先。LSFG 从 DLL 读取版本号。下载链接分别打开 GitHub Releases、Apple Developer 下载页面及 Lossless Scaling 的 Steam 页面；下载后手动导入，GPTK 支持 DMG。游戏页保留后端及插帧参数，LSFG 运行组件随应用提供；组件版本不会自动更新。
- 在「设置 → Wine 环境 → Wine 版本」中可选 [ARM Wine + CrossArch（实验性）](Docs/05-implementation/crossarch.md)，需要 Apple 芯片和 macOS 26.4 或更高版本。切换版本保留游戏库，下次启动游戏时生效。
- 每游戏独立 Wine prefix 和图形部署目录，允许不同游戏使用不同后端同时运行；同一游戏保持互斥。首次启动从原环境迁移设置，优先通过 APFS 克隆共享未修改的数据块。
- Wine 的共享模式音频使用默认设备时，运行中的游戏会跟随 macOS 切换扬声器或耳机。原神已实测扬声器与耳机之间的双向切换。[Wine 音频补丁](Tools/WineAudio/README.md)

WineForge 从 `WineVersions/<版本>` 读取基础文件，CrossOver Preview 从 `WineExperiments/<版本>/source/runtime` 读取。两者都按游戏保留独立的 `prefix`、注册表和设置。`current.json` 选择当前代，WineForge 的位置是 `WineEnvironments/<游戏哈希>/generations/<UUID>`，CrossOver 的位置是 `WineExperiments/<版本>/e/<短哈希>/g/<UUID>`。

启动时通过 APFS 写时复制建立游戏专属的可写 `runtime`，不支持克隆时使用独立拷贝。DLL 和驱动只部署到各自的副本。应用启动、退出游戏和切换版本后的维护会检查游戏锁、进程、恢复记录和内容指纹。可从基础版还原的空闲副本会被回收，留下 `.cold-runtime.json` 和原有 `prefix`。下次启动按原路径恢复副本。运行时含未恢复改动、基础文件缺失或无法验证时跳过回收。版本发生变化时，先将原游戏的设置迁移到新一代再切换。不要手动移除标记或修改基础目录。APFS 克隆可能重复计入 `du`，实际释放空间以卷可用空间变化为准。

Wine 检查与更新检查、素材任务提交并行；背景图片就绪即可进入主页，视频在后台下载和转码，成功后自动切换，失败时保留图片。

2026-11-06 用户反馈：原神、绝区零均通过超过一小时的实机长测；在其测试条件下，GPTK 帧率更高，波动也更明显。这不代表所有功能和游戏均已完成验收。分批更新的真实峰值空间和下次正式更新仍需实测，详见 [Sophon 分批更新与中断续装](Docs/05-implementation/sophon-incremental-update.md)。

## 插帧状态：初步完成，仍在调试

MiPlay 曾接入实验性 LSFG Wine＋DXMT 插帧，包含按游戏设置、资源导入、启动前 GPU 预检及运行诊断。迁移到 WineForge 后当前运行时未启用 LSFG（兼容清单 `lsfgBackends` 为空），设置入口保留但不可用；本仓库不包含 `lsfg-vk.dll` 或商业着色器。

LSFG 的倍率表示上限，不保证实际帧率按倍数增长；直接 Metal 计算后端尚未接入正式运行链路。重新启用前需要先在 WineForge 上验证 `WineMetalLayer` 插帧链路。

仓库随附当前验证过的运行组件快照及其哈希；组件清单记录了本地修改状态，独立 LSFG 仓库的对应改动尚未发布，不能仅凭其远端提交重建相同快照。详见 [LSFG 接入与验证记录](Tools/LSFG/README.md)。DXMT 和 LSFG 的底层开发分别保留在独立仓库。

## 构建与测试

使用 Xcode 打开 `MiPlay.xcodeproj`，选择 MiPlay scheme 和自己的 Signing Team。正常构建直接使用 `RuntimeAssets` 中的组件，不要求检出 DXMT 或 LSFG 的兄弟仓库。

```sh
xcodebuild -project MiPlay.xcodeproj -scheme MiPlay \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/Local build

xcodebuild -project MiPlay.xcodeproj -scheme MiPlay \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/Local \
  -parallel-testing-enabled NO test
```

也可用 `./script/build_and_run.sh` 构建并启动应用。普通测试使用隔离数据，真实游戏和 GPU 验收需另行运行。

新增游戏的内部扩展方式见 [支持新游戏](Docs/05-implementation/adding-supported-game.md)。参考项目及第三方组件各自的许可证保留在对应目录。

图形组件目录、导入步骤与测试范围见 [图形后端管理](Tools/Graphics/README.md)。
