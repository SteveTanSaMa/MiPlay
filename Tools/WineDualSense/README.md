# DualSense 原生触觉

MiPlay 为支持的 Wine 构建提供蓝牙 DualSense 原生触觉。Wine 保留 Sony 的设备 ID，将蓝牙 HID 报告转换为同型号的 USB 格式，并把游戏的灯光及扳机输出转换回蓝牙报告。Windows 游戏可以按容器 ID 找到同一设备的四声道 WASAPI 端点。后两声道送往手柄的触觉执行器。

MiPlay 在游戏启动时检查 Wine 模块。四个模块兼容且蓝牙触觉桥接可用时会自动启用补丁，连接受支持的 DualSense 后即可使用触觉。桥接由一个游戏会话独占，其他游戏会使用常规 Wine 模块。

目前原神和绝区零自动使用该触觉桥接；崩铁保留 Wine 的原始蓝牙输入路径。崩铁本次在 USB 桥接的 15 按钮 DirectInput 模式出现持续向上转视角，重连后切至原始蓝牙的 14 按钮模式恢复正常。异常期间采集的物理右摇杆接近中位，但缺少当时 Windows 侧轴值，暂不能确认具体映射环节；因此通过游戏启动配置避开该模式，不更改共享输入轴或将手柄映射为 Xbox。崩铁在此配置下不使用 MiPlay 的原生触觉桥接。

崩铁还会独立部署 `dinput8.dll` 输入兼容修复，无需开启 USB 触觉桥接或占用蓝牙触觉会话。修复遵循 Windows 的 `DIPROP_GETPORTDISPLAYNAME` 返回契约，并在 DirectInput 自己读取原始蓝牙 `0x31` 报告时，将匹配的 Sony 基础控件转换到报告 `0x01` 后解码。底层原始 HID、Feature/Output 报告、灯效和陀螺仪通道不参与这个局部转换。原有 Genshin 热插拔 `FindDevice` 修复仍在同一模块内。

蓝牙桥接端点会报告四个全音域扬声器和带 Sony VID/PID 的 USB 物理设备路径。绝区零的 AkMotion 会读取端点的扬声器属性，筛选 `0x33` 四声道布局，然后从路径中解析手柄型号，最后通过 WASAPI 打开触觉流。

原神的 `Mmoron.dll` 在注册触觉输出时枚举活动播放端点，从中查找名称包含 `Wireless Controller` 且扬声器布局为 `0x33` 的设备。Wine 会在枚举播放端点时刷新蓝牙 DualSense。游戏注册 MMDevice 设备通知后，Wine 也会报告手柄接入、断开及重连时的端点变化。已打开的触觉流会重新连接同一手柄的桥接。`endpoint_refresh` 记录刷新时加入的端点，`bridge_disconnected` 和 `bridge_reconnected` 记录触觉流的连接变化。

补丁源于 [MacGameFix 固定版本的 Wine 模块](https://github.com/MathiasKowoll/MacGameFix/tree/2b7f350f858677c83e18b74f925c53dfaa323434/engine)，保留其 HID、MMDevice 和 CoreAudio 路径，移除了与本功能无关的设置和触发器注入。两端在当前游戏的私有目录中通信。MiPlay 按原文件哈希匹配桥接模块，通过 Wine 部署事务管理，代码仍使用现有默认音频设备切换补丁。

CoreAudio 的触觉采样、重采样和重连传输代码保存在 `dualsense_bt.h`。YAAGL 和 WineForge 的构建都将这份头文件复制到各自的 `dlls/winecoreaudio.drv`，端点注册和 HID 接口仍由对应版本的补丁接入。

用 Xcode 命令行工具、Bison、SDL 2 头文件和 MinGW-w64 运行 `./Tools/WineDualSense/build_drivers.sh`。可传入已下载的固定源码归档。Wine 模块及其补丁使用 LGPL-2.1-or-later，二进制目录内附 COPYING.LIB。

仅重建 DirectInput 模块可运行 `./Tools/WineDualSense/build_dinput.sh [wine-source.tar.gz]`，不会重建或覆盖其余驱动。脚本核对固定源码及原版 DLL 指纹，执行 `test_dinput.py` 的 ASan/UBSan 隔离测试，并通过 `verify_dinput_abi.py` 验证 PE 架构、导出及导入范围。已有源码归档也可用 `python3 Tools/WineDualSense/test_dinput.py --source-archive <archive>` 单独测试。

WineForge 0.6.0.9 的模块可用 `./Tools/WineDualSense/build_wineforge_drivers.sh [wineforge-runtime-directory] [wineforge-source.tar.gz]` 构建。它核对原版文件和源码归档，保留该版的 CoreAudio 调用接口与 DirectInput 设备缓存，并将默认输出切换和触觉桥接编入同一个 `winecoreaudio.so`。合成端点重新出现时会按稳定版格式写入手柄名称。WineBus 会为符合条件的单接口 IOHID DualSense 返回与触觉端点一致的容器 ID。原神热插拔后的 `FindDevice` 通过该版本自己的设备缓存返回实例 GUID。崩铁继续使用仅修复 DirectInput 的配置。

`native_probe.c` 可用 `x86_64-w64-mingw32-gcc -O2 native_probe.c -o native_probe.exe -lhid -lsetupapi -lole32 -luuid` 编译。在临时 Wine 环境中运行可核对标准 DualSense 的原生 HID 身份和音频容器 ID，传入 `--play` 则向匹配的四声道端点发送两次脉冲。连接蓝牙时，Wine 启动进程须传入 `MIPLAY_DUALSENSE_DIR`，指向当前用户拥有的私有目录。

`hotplug_probe.c` 可用 `x86_64-w64-mingw32-gcc -O2 hotplug_probe.c -o hotplug_probe.exe -lole32 -luuid` 编译。用空的私有桥接目录启动探针。收到 `probe_ready` 后绑定数据报 socket `pad-01234567-0ce6-0ce6.sock`，在 `stream_started` 后收到非零 `MGFH` 数据时关闭并删除 socket，等到 `endpoint_notpresent` 再绑定同一路径。探针会检查端点 ID、默认音频设备和原触觉流，重连后可再次收到非零数据。

原神在游戏运行中收到 HID 接入通知时，还会用 DirectInput 8 的 `FindDevice` 根据设备接口路径查找手柄实例。此版本 Wine 的原实现直接返回成功，没有填写实例 GUID；这与游戏启动时直接枚举手柄不同。为原神额外匹配 `dinput8.dll` 时，补丁只在桥接启用时处理 Sony DualSense/Edge 的 HID 路径，用 DirectInput 自己的在场设备枚举和相同的实例标识规则解析准确路径。不在场或被禁用的手柄不会匹配。查找结果记录为 `dinput_find_device` 的 `matched` / `not_found`，不记录路径、蓝牙地址或实例 ID。

`dinput_hotplug_probe.c` 的头部列出 MinGW-w64 构建命令。在设置了 `MIPLAY_DUALSENSE_DIR` 的临时环境中运行，可用已连接的实体手柄对比接口路径查找与独立枚举的实例 GUID，再用返回的 GUID 创建设备，并核对不存在的同型号路径会被拒绝。加 `--wait-arrival` 可在 30 秒内连接手柄，用真实的 HID 到达通知进行相同检查；探针不获取设备控制权，也不发送任何输出报告。

开启原生触觉后，游戏的 `launch.log` 会出现 `MiPlay: DualSense` 诊断。`enumerate`、`retrieve` 和 `container_query` 记录查找端点的过程。`physical_speakers` 和 `physical_path` 分别记录游戏读取四声道扬声器布局及物理设备路径的结果。`audio_client_activate`、`initialize_result` 和 `start` 分别记录客户端激活、音频流初始化和启动结果。`buffer_submitted` 记录游戏提交的缓冲区及静音标志，`nonzero_rear_channels` 记录后两声道出现非零样本，`nonzero_forwarded` 记录非零数据已交给蓝牙写入进程。正常关闭音频流时，`stream_closed` 汇总有效转发次数及失败次数。诊断无需设置 `WINEDEBUG`，也不写入样本或设备地址。
