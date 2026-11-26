# Wine 退出时的线程池清理

Wine 11.0 在进程退出时先结束其他 Windows 线程，再调用 DLL 的 `DLL_PROCESS_DETACH`。如果 DLL 在此时调用 `CloseThreadpoolCleanupGroupMembers`，线程池仍可能记录着已经结束的回调，导致退出线程永久等待，游戏窗口关闭后进程仍残留。

这是 Wine 上游 [Bug 59178](https://bugs.winehq.org/show_bug.cgi?id=59178) 报告的原神退出问题。MiPlay 回移 [Wine 提交 e0e8166da602c823b5039933de8a907461d09be2](https://github.com/wine-mirror/wine/commit/e0e8166da602c823b5039933de8a907461d09be2)，只在 `tp_object_wait` 的等待条件中加入 `RtlDllShutdownInProgress()`。正常运行时仍等待回调完成，只有已经进入进程退出流程时才跳过无法完成的等待。不通过窗口数量、日志或游戏内存判断何时终止游戏。

补丁基于 [CrossOver Wine 11.0 源码快照](https://github.com/RRichardsDev/winecx/tree/686ba8b9978048a22087c77ade6a803b9a9515ce)，仅替换 `wine-crossover-11.0-1-signed` 的 `lib/wine/x86_64-windows/ntdll.dll`。`ntdll.so`、游戏文件和反作弊文件保持原样。Wine 的 `dlls/ntdll/unix/loader.c:load_ntdll` 直接从运行时的此目录加载 64 位 PE；prefix 中 `C:\windows\system32\ntdll.dll` 是其 Windows 路径，不需要额外覆盖 prefix。

构建要求 Xcode 命令行工具、Bison、MinGW-w64 和 Python 3。在项目目录运行：

```sh
./Tools/WineExit/build_driver.sh [原版Wine目录] [可选源码归档]
```

脚本校验源码归档、原版 PE 和 Unix ntdll 的 SHA-256，应用上游原始补丁，并核对全部 1463 项导出名称、序号和转发目标以及 516 项 Nt/Zw 系统调用桩。构建结果位于 `RuntimeAssets/wine-exit/wine-crossover-11.0-1-signed`，附带 LGPL-2.1-or-later 许可证。

- 原版 `ntdll.dll`：`066b34e12a3c0d13c42b36fff2dda8cb6d19eda72274b210fc34a9802f41d14e`
- 原版 `ntdll.so`：`a56cc97e1cf9c6f861a8a6b1e1de84bd8265ced94189b7931f89b6c1fb6c95bb`

运行隔离回归测试：

```sh
python3 Tools/WineExit/test_shutdown.py [原版Wine目录] [可选补丁ntdll.dll]
```

测试使用 APFS 克隆的临时 Wine 和全新 prefix，不启动游戏或修改用户环境。`shutdown_probe.c` 创建正在运行的线程池回调，在 `ExitProcess` 触发的 DLL detach 中清理线程池组，要求原版复现等待不退出、补丁版完成清理并退出。同时检查普通清理仍等待回调完成、`wineboot` 初始化、`cmd` 启动及恢复原版后的启动。超时清理只作用于测试自己的 prefix。

WineForge 0.6.0.9（Wine 11.22）已经包含同一处上游修复，使用原版 `ntdll.dll`。可以在全新 prefix 中验证 DLL detach 和进程退出。 [WineForge 线程池退出修复](https://github.com/Alien4042x/WineForge/blob/ce7ab1bce69c9b65a1e43c96cd59b79f11a32d28/dlls/ntdll/threadpool.c#L2007-L2018)

```sh
python3 Tools/WineExit/test_shutdown.py --upstream-fixed \
  "$HOME/Library/Application Support/MiPlay/WineExperiments/wineforge-11.22-0.6.0.9/source/runtime"
```
