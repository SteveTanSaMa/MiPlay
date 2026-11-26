# Wine 默认音频输出

MiPlay 为固定的 YAAGL Wine 11.0-1 和 WineForge 0.6.0.9 部署匹配的 `winecoreaudio.so`。部署前核对原驱动的 SHA-256，游戏退出后通过现有部署事务还原。使用默认设备的共享模式播放流由 Core Audio 的 `DefaultOutput` 音频单元跟随系统。游戏明确选择物理设备时，仍使用绑定该设备的 `HALOutput`。

补丁基于 [Wine 11.0 的 CrossOver 源码快照](https://github.com/RRichardsDev/winecx/tree/686ba8b9978048a22087c77ade6a803b9a9515ce)，默认端点的设计参考 Rhodri Richards 的 [Wine MR !11370](https://gitlab.winehq.org/wine/wine/-/merge_requests/11370)。驱动代码遵循 LGPL-2.1-or-later，许可证随二进制提供。

在装有 Xcode 命令行工具、Bison 和 MinGW-w64 的 Mac 上运行 `./Tools/WineAudio/build_driver.sh`。脚本会验证固定源码归档、应用此目录中的补丁，然后生成随包的 x86-64 Unix 驱动。源码归档也可作为脚本的参数传入。目标运行时中的 Windows 驱动和 32 位、64 位 Unix 调用接口继续使用现有 ABI。

用 `./Tools/WineAudio/build_wineforge_driver.sh` 构建 WineForge 版本。脚本默认读取 MiPlay 安装的原版 WineForge 0.6.0.9，也接受运行时目录和源码归档作为参数。它核对原版驱动和源码归档的 SHA-256，对照新旧驱动的导出符号和依赖，并检查新驱动的签名。WineForge 的共享默认播放流使用系统选择的缓冲区大小。启用 DualSense 原生触觉时，同一默认输出补丁也编入 DualSense 音频驱动。 [WineForge 0.6.0.9 源码](https://github.com/Alien4042x/WineForge/tree/ce7ab1bce69c9b65a1e43c96cd59b79f11a32d28)
