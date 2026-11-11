# Wine 默认音频输出

MiPlay 启动游戏时，为固定的 `wine-crossover-11.0-1-signed` 部署随包的 `winecoreaudio.so`。部署前核对原驱动的 SHA-256，游戏退出后通过现有部署事务还原。游戏运行中切换 macOS 默认输出时，使用默认设备的共享模式音频流由 Core Audio 的 `DefaultOutput` 音频单元跟随系统。

补丁基于 [Wine 11.0 的 CrossOver 源码快照](https://github.com/RRichardsDev/winecx/tree/686ba8b9978048a22087c77ade6a803b9a9515ce)，默认端点的设计参考 Rhodri Richards 的 [Wine MR !11370](https://gitlab.winehq.org/wine/wine/-/merge_requests/11370)。驱动代码遵循 LGPL-2.1-or-later，许可证随二进制提供。

在装有 Xcode 命令行工具、Bison 和 MinGW-w64 的 Mac 上运行 `./Tools/WineAudio/build_driver.sh`。脚本会验证固定源码归档、应用此目录中的补丁，然后生成随包的 x86-64 Unix 驱动。源码归档也可作为脚本的参数传入。目标运行时中的 Windows 驱动和 32 位、64 位 Unix 调用接口继续使用现有 ABI。
