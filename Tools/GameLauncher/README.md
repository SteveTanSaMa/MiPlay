# GameLauncher

具名游戏 App 的后台入口。辅助 App 使用 `LSUIElement`，Wine 游戏窗口保留可见的 Dock 图标。

MetalSharp 的翻译器由 MiPlay 显式传入 `METALSHARP_CROSSARCHITECTURE=1` 或 `0`，图形后端由 `GRAPHICS_BACKEND` 单独选择。LaunchServices 的清理逻辑会移除继承的 `WINELOADERNOEXEC`、`WINE_4K_PAGES`、`WINE_LINUXHOST` 和其他启动器的选择变量，避免跳过 Wine 自己的初次重执行。仅等待 wineserver 的子进程无需继承翻译器与图形选择。详见[ARM Wine 诊断说明](../../Docs/05-implementation/crossarch.md)。

当 MiPlay 提供 `MIPLAY_GAME_EXECUTABLE` 和 `MIPLAY_WAIT_WINESERVER` 时，辅助程序使用当前用户、进程启动时间、独立 Wine loader 路径和实际映射的游戏文件 inode 识别游戏本体。已经观察到的游戏退出、且短暂等待后没有同一程序重启，才停止该 prefix 的 Wine server。未观察到游戏时沿用 Wine server 的退出边界，避免因启动较慢而提前清理。`kqueue` 保留独立游戏进程的退出状态。

构建并更新随包文件：

```sh
clang -O2 -Wall -Wextra -Werror -arch arm64 -arch x86_64 \
  Tools/GameLauncher/GameLauncher.c -o MiPlay/Resources/GameLauncher
codesign --force --sign - MiPlay/Resources/GameLauncher
codesign --verify --strict MiPlay/Resources/GameLauncher
```

无需 Wine 或游戏的原生回归测试：

```sh
python3 Tools/GameLauncher/test_supervisor.py
```

测试会在临时目录编译辅助程序及 loader/server 替身，通过真实 `libproc` 文件映射查询验证脱离父进程后的退出清理、非零退出状态，以及文件同名但 inode 不同、loader 不同的拒绝匹配行为。替身 server 会持续等待，直到被辅助程序明确停止；测试不会启动真实 Wine。

VKD3D 的私有 MoltenVK 目录通过 `MIPLAY_VKD3D_LIBRARY_PATH` 传入。仅在执行 ARM64 Wine 前，辅助程序检查目录及两个相对 Vulkan 库链接，并设置该子进程的 `DYLD_LIBRARY_PATH`。回归测试也检查旧渲染变量、无效目录及 wineserver 等待命令的环境。
