# MiPlay

面向 Apple Silicon Mac 的米哈游游戏启动器，使用 Wine 与 DXMT／GPTK 运行 Windows 游戏。当前配置面向原神、崩坏：星穹铁道、绝区零国服；不支持 Intel Mac。应用部署目标为 macOS 26.0。

## 当前功能

- 主页通过“添加游戏”统一进入国服下载或已有游戏定位；中断安装保留继续安装入口。
- 托管 Wine 环境、启动与退出状态恢复；设置窗口再次打开时跟随当前桌面。游戏详情集中展示安装目录、截图目录、版本及完整性检查，截图目录入口打开安装位置下的 `ScreenShot` 文件夹。
- Sophon 下载、版本更新、预下载、断点续传和带进度的完整性检查。
- 正式更新按文件分批安装，保留中断进度并释放不再需要的旧源，降低临时磁盘占用。更新成功并登记后，清理该目标版本已归属的预下载缓存；中断更新与未来版本缓存保留。
- 游戏新闻和背景素材；优先选择含视频的背景组，无视频时回退第一组。背景图与 Theme 直接显示原始 WebP，兼容旧 PNG 缓存；图片先显示，视频在后台转码。历史背景缓存默认关闭，可按游戏单独开启。
- 按游戏管理运行选项，以及统一的主界面和设置页。主页按钮统一字号，图标与主操作提供轻微悬停放大；文字和符号按控件背后的局部背景自适应着色，兼顾原生 Liquid Glass 与辅助功能。
- 左侧游戏图标支持拖动排序并自动保存；拖动时图标抬起、其余图标让位，设置入口固定在底部。选中短线的位置与背景配色同步过渡，右键菜单提供上移、下移操作。文字和短线配色按背景与显示区域缓存并后台保存，切换游戏及重开应用可复用，背景或 Theme 改变后重新计算。
- 每游戏独立选择 DXMT 或 GPTK（D3DMetal）。“通用”设置分别提供 DXMT、GPTK、LSFG 三个分组，每组统一为版本、下载、导入三行。三个版本菜单均可切换已安装或已导入的版本，DXMT 保留内置版本供回退，LSFG 从 DLL 读取版本号。下载链接分别打开 GitHub Releases、Apple Developer 下载页面及 Lossless Scaling 的 Steam 页面；下载后手动导入，GPTK 支持 DMG。游戏页保留后端及插帧参数，LSFG 运行组件随应用提供；组件版本不会自动更新。
- 每游戏独立 Wine prefix 和图形部署目录，允许不同游戏使用不同后端同时运行；同一游戏保持互斥。首次启动从原环境迁移设置，优先通过 APFS 克隆共享未修改的数据块。
- Wine 的共享模式音频使用默认设备时，运行中的游戏会跟随 macOS 切换扬声器或耳机。原神已实测扬声器与耳机之间的双向切换。[Wine 音频补丁](Tools/WineAudio/README.md)

`~/Library/Application Support/MiPlay/WineEnvironments/<游戏 ID 的 SHA-256>/generations/<UUID>/` 中的 `runtime` 和 `prefix` 是该游戏的独立环境，`current.json` 指向当前代。目录名自动生成，正常启动复用当前代。应用启动对已提交的基础环境执行只读检查，保留 Wine 版本探针和恢复状态校验；首次安装、残缺环境和未完成事务仍走准备或恢复流程。Wine 检查与更新检查、素材任务提交并行；背景图片就绪即可进入主页，视频在后台下载和转码，成功后自动切换，失败时保留图片。

2026-11-06 用户反馈：原神、绝区零均通过超过一小时的实机长测；在其测试条件下，GPTK 帧率更高，波动也更明显。这不代表所有功能和游戏均已完成验收。分批更新的真实峰值空间和下次正式更新仍需实测，详见 [Sophon 分批更新与中断续装](Docs/05-implementation/sophon-incremental-update.md)。

## 插帧状态：初步完成，仍在调试

MiPlay 已接入实验性 LSFG Wine＋DXMT 插帧，包含按游戏设置、资源导入、启动前 GPU 预检及运行诊断。默认关闭，需要用户自行导入所持有的 `lsfg-vk.dll`；本仓库不包含该 DLL 或商业着色器。

目前仍在定位真实游戏的帧率瓶颈，4× 快速转动视角时的画面畸变尚未解决。倍率表示上限，不保证实际帧率按倍数增长。直接 Metal 计算后端尚未接入正式运行链路。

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
