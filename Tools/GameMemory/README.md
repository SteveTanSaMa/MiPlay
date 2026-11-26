# 每游戏内存观测、自动回收与显式诊断

重建 MiPlay 后，通过新版应用重新启动游戏才会创建本轮日志并采用默认自动回收策略。已经运行的旧游戏进程不会补上监测或改变策略。新启动由 MiPlay 显式传入 `MIPLAY_MEMORY_AUTOMATIC=1`；原生入口缺少该变量或值为 `0` 时仍只观测。本轮没有新增 GUI 设置项。CLI 的 `list` / `report` 始终只读，不会启动自动 worker 或投递请求。

在仓库的 `MiPlay App` 目录运行：

```sh
python3 Tools/GameMemory/diagnose.py list
python3 Tools/GameMemory/diagnose.py report
python3 Tools/GameMemory/diagnose.py report --session '<完整会话 UUID>'
```

`report` 未指定会话时读取创建时间最新的可读会话。多游戏运行时建议从 `list` 复制完整 UUID。也可向 `--session` 传完整会话目录路径；UUID 只接受完整带连字符形式，不接受前缀或歧义结果。`list` 与 `report` 只读诊断目录，不遍历游戏文件，也不会创建请求。

## 日志目录与保留范围

```text
~/Library/Application Support/MiPlay/Diagnostics/GameMemory/
└── <GameType.rawValue>/
    └── <本次 operation UUID>/       # 0700，当前用户所有
        ├── launch.json             # MiPlay 写入的本轮启动信息
        ├── status.json             # 原生进程、实际进程开始时间、会话与自动授权
        ├── session.lock            # 原生监测持有的 flock，内容为 PID
        ├── events.jsonl            # 当前日志，最多 512 KiB
        ├── events.1.jsonl          # 轮转日志，最多 512 KiB
        ├── relief.request          # 仅显式命令创建；尚未接收的请求
        └── relief.processing       # 手动请求移交处理中，完成后移除
```

游戏目录名是 `GenshinImpact`、`HonkaiStarRail` 或 `ZenlessZoneZero`。每款游戏保留全部运行会话与最多四个未运行的历史会话。上述文件是当前用户所有的私有普通文件（0600），会话目录是 0700。日志容量上限是每会话 `512 KiB × 2`，其中也包含轮转后留存的回收结果；较早证据可能已轮转消失。`launch.json` / `status.json` / 锁等固定小型元信息不计入这两个日志文件上限。

`launch.json` 的 schema 1 包含 `sessionID`、`gameID`、`graphicsBackend`、`useDirectX12` 与带时区的 `createdAt`；新增可选布尔值 `automaticMemoryRelief` 记录本轮启动意图，新启动默认为 `true`，老文件缺省仍可读取。原生日志 schema 1 每行包含 `version`、`type`、`session`、`pid`、`process_start_unix_ns`、`unix_ns` 与会话内的 `uptime_ns`。事件包括 `start`、`sample`、`auto_policy`、`relief_started`、`relief_result`、`request_rejected`；`sample` 中的 `memory`、`metal`、`pressure`、`frames` 分别记录各自测量，无法获取的指标为 `null`。`status.json` 和 `start` 的 `automatic_relief` 是原生实际接收的自动授权；每个 `sample` 及结果后的 `auto_policy` 事件给出动态状态。

工具最多读取这两个固定名称的日志各 512 KiB，不读取其它 `.jsonl` 或游戏文件。单条记录另限 16 KiB、最多 8192 条，异常超限会显示警告。正在追加的末尾半行、不同会话记录及格式错误会被跳过并标明。程序不会把缺失或 `null` 转成零。

## 默认自动策略

自动逻辑运行在游戏进程内的原生串行 worker，不在实际呈现回调中做文件操作、内存采样或回收。它不是每 10 秒无条件回收：

1. 原生监测启动后先预热 60 秒，要求所选同一 Metal layer 最近 30 秒至少有 30 个有效实呈间隔，且最近 2 秒 worker ring 中仍有间隔记录。没有足够数据、layer 已失效、已有回收正在处理、处于冷却/退避或本会话已自动暂停时不触发。
2. 满足前述条件后，系统压力为 `warning` / `critical`，或者进程 footprint 相对预热后的首个有效 footprint 基线增长至少 1 GiB、并连续三个 10 秒采样都达到该条件时，才尝试一次。每次自动或手动结果完成后，用有效的 `after` footprint 重置基线。压力与持续增长是两种触发来源，不将 Metal 分配量与进程 footprint 相加作为阈值。
3. 自动请求的 `goal` 固定为 64 MiB。自动与手动共用单飞状态和至少 300 秒冷却。64 MiB 只限制目标参数，不限制 API 的实际释放量或耗时，可能释放更多、更少或为零。
4. 初始 `backoff_seconds=0`。`no_benefit` / `inconclusive` 后，后续自动尝试依次退避 10、20、40、60 分钟，之后维持最多 60 分钟退避；观察到改善则恢复 5 分钟间隔并重置失败计数。退避从结果完成时起计算，并保留共享 300 秒冷却底线。手动结果也影响这一自动策略状态。
5. 观察到 `frame_regression`，或一次分配器调用耗时超过 8 ms（`suspension_reason=allocator_duration`），会暂停本会话后续自动尝试。手动诊断出现同样结果也会暂停自动。暂停及自动退避本身不阻止用户再显式执行手动诊断，但手动仍受单飞、共享 300 秒冷却和证据检查约束。新会话重新开始策略状态。

报告分别展示 `launch.json` 的启动意图、原生实际授权和最近日志中的动态状态，包括预热、等待指标、自动处理中、冷却、退避及本会话自动暂停。`auto_policy` 含 `enabled`、`suspended`、`suspension_reason`、`reason`、`baseline_phys_footprint_bytes`、`growth_samples`、`backoff_seconds`、`next_retry_uptime_ns`。下一次允许尝试的时间基于该会话 `uptime_ns`，CLI 显示相对最后一次观测的剩余时间，不冒充实时倒计时。老日志没有这些字段时显示历史只观测或状态未知，不能用新版默认值推断它已自动运行；进程结束后显示的也是历史状态。

`relief_started` / `relief_result` 的 `source` 为 `automatic` 或 `manual`，`trigger` 为 `memory_pressure`、`sustained_growth` 或 `explicit_request`。自动尝试无需创建 `relief.request` 文件；该文件只用于 CLI 的显式手动诊断。轮转可能只保留开始或结果之一，缺少记录不代表没有发生尝试。

## 显式尝试一次回收

先让本轮游戏运行至少 30 秒，再在便于对比的相同场景内执行：

```sh
python3 Tools/GameMemory/diagnose.py relief --session '<完整会话 UUID>'
# 可选：明确指定小于默认值的字节目标，最大为 67108864（64 MiB）。
python3 Tools/GameMemory/diagnose.py relief --session '<完整会话 UUID>' --goal-bytes 33554432
```

这条命令本身就是显式手动授权，不再交互确认。64 MiB 只限制命令传入的 `goal` 参数；分配器 API 按 best effort 尝试达到目标，它不是实际释放量或耗时的上限，实际释放可能更多、更少或为零。命令不强制清理游戏对象或 GPU 资源，只创建一个手动请求，由同一原生串行 worker 执行 `malloc_zone_pressure_relief`；CLI 不循环请求、不自动重试、不创建后台计划任务。请求后至少等 30 秒，再执行相同会话的 `report` 查看前后结果。原生还会执行与自动共用的至少 300 秒冷却、nonce 去重、30 秒前窗口与足够帧样本检查，可能拒绝请求。即使自动策略已暂停，显式命令也不是即时执行保证。

仅在 `status.json` 的会话匹配、PID 存活、`session.lock` 被持有且锁中 PID 匹配、`ps` 的实际进程开始时间与状态中的内核进程开始时间相符时允许提交。`ps` 精度为一秒，工具容许约一秒差异；这提供 PID 复用的保守检查，不能声称是绝对进程身份保证。缺少指标本身不代表进程仍在运行，无法验证时拒绝写入，没有 `--force` 绕过。

固定 ASCII 请求协议是：

```text
v1:<session UUID>:<nonce UUID>:<goalBytes>\n
```

CLI 用 `O_CREAT | O_EXCL | O_NOFOLLOW` 和 0600 创建 `relief.request`，不覆盖已有请求；各目录组件禁止跟随符号链接，读取的普通文件必须只有一个硬链接。`relief.request` 或 `relief.processing` 任一存在时拒绝再次提交。原生在安全验证后将请求移交至处理中文件，30 秒结果写入后移除处理中文件。无效请求可能保留供检查；不要删除正在处理的文件或手工连续投递。发现权限错误时先检查来源与会话，不使用 `chmod -R` 修复整个 Application Support。

## 解读报告

- 时间范围只覆盖保留日志，各内存指标还会显示自身可用观测的时间范围与缺测数量；前后只有一个有效值时不计算变化。
- `phys_footprint_bytes` 是该原生游戏进程的物理占用口径，`resident_bytes`、`compressed_bytes` 与 Metal 的 `allocated_bytes` / `recommended_working_set_bytes` 独立展示。它们不等同于 HUD 的 App 值，不能把 App 与 Metal 相加，也不能据此推断整台 Mac 的已用内存。
- `pressure` 是系统压力观测，`unknown` 与缺测单独显示；它不是把进程字节数换算成的压力等级。
- 帧数据是首个实际获得 drawable 的 Metal layer 的实呈间隔与采样率（`scope=first_observed_metal_layer`），不是游戏 FPS、HUD FPS 或 GPU 执行耗时。固定选择该 layer，不跨 layer/代际混合；layer 重建后可能没有后续样本，结果会拒绝或证据不足。每窗口显示数量、均值、近似 p95、最大值、超过 33/50/100 ms 的数量及无效/丢失/非单调样本。不能将多个窗口的 p95 平均成整场 p95。
- 回收结果独立展示请求前后各 30 秒的 layer 统计、窗口端点进程占用、Metal 与压力。`relief_returned_bytes` 是分配器报告值，不是实际物理占用下降；即时占用也不代替 30 秒窗口结果。
- `no_benefit` 表示未观察到收益，`frame_regression` 表示出现帧表现回退，`inconclusive` 表示证据不足。`observed_improvement` 只表示观察到变化，场景、资源加载与系统压缩同样能改变占用，不能单次测量就断言因果、长期收益或零卡顿。退避/暂停是否生效应看原生动态状态，不根据启动偏好或某条旧结果推断。

在真实游戏中比较时保留同场景、相近持续时间的无回收观测、自动和显式回收结果，并看帧表现是否退步。缺少前后窗口、Metal 指标不可用、转场或 layer 重建时，应记录“证据不足”，不能把没有数据当成成功。此前隔离 Metal 验证已有返回 0 字节、footprint 未下降和长帧观测；这些历史结果没有因本轮默认策略改变而变成收益证明。默认自动是用户当前选择的策略，其退避和暂停限制后续尝试，不能保证首次调用或此前已发生的窗口没有卡顿。

## 工具验证边界

```sh
python3 -m unittest discover -s Tools/GameMemory -p 'test_*.py' -v
```

Python 单元测试只在临时目录构造私有文件、锁和日志。它们验证短协议、目标上限、请求不覆盖、权限/owner/符号链接/FIFO 防护、轮转与缺测分析、活动会话身份检查与不活动会话拒绝，以及新旧自动状态字段、启动意图/实际授权分离、退避/暂停和自动/手动来源展示，不启动真实游戏、不访问真实应用会话、不发真实回收请求。

原生 probe 验证原生采样与请求处理接线，只能证明其合成负载中的日志、协议与边界行为。它不证明真实游戏的内存下降、Metal HUD 口径一致、Metal 各后端全部可测、帧表现改善或 DX12 兼容性。最终收益与稳定性仍需重建后的实际游戏会话证据。

使用临时证据根时可在子命令前传 `--root '/完整/诊断根目录'`。工具会实施相同安全检查，不应指向游戏或 Wine 数据目录。

## Wine 版本对照采集

稳定版与 11.22 ARM64 实验版都可通过独立采集器测量实际游戏进程。两轮使用 DXMT 和同一画质、分辨率、帧率上限及场景，进入场景后再开始采集。将下方命令中的 PID 替换为各自的游戏进程 PID。每次输出到新的目录。

```sh
python3 Tools/GameMemory/collect_session.py --pid 1234 --label stable-dxmt \
    --duration 1800 --output /private/tmp/miplay-stable-dxmt-observation
python3 Tools/GameMemory/collect_session.py --pid 5678 --label wine1122-arm64-dxmt \
    --duration 1800 --output /private/tmp/miplay-wine1122-dxmt-observation
```

测试 DirectX 12 时，稳定版使用 `--label stable-gptk-dx12`，11.22 x86_64 实验版使用 `--label wine1122-x86_64-gptk-dx12`，ARM64 实验版使用 `--label wine1122-arm64-vkd3d`。比较「节省内存」的效果时，两轮使用同一运行时和后端，分别记录开关状态，并与本次启动日志的 `launch.memory_policy` 核对。

采集器使用 Apple `metalperftrace listen` 的 PID 过滤与每 10 秒的进程内存采样。保持 Metal HUD 原设置即可。它沿用起始时选中的最大呈现 layer，跳过重叠时间窗。若 Apple 未提供 layer 标识，仅采纳有一个呈现 layer 的时间窗，并在报告标明这一限制。结果在 `summary.json`，包括显示帧率、呈现间隔均值与最大值、GPU 耗时、采样中的进程内存峰值和变化趋势。Apple 的聚合输出没有逐帧值，因此不生成 p95 或 p99。游戏退出或 PID 身份变化时停止采集。进程内存来自 `proc_pid_rusage`，与 Metal 分配量分别记录。

`events.jsonl` 和一份轮转文件各限制为 512 KiB。报告缺少可用帧数据时，仍保留内存样本并返回退出码 2。采集器无需在游戏进程内安装模块，也不发出回收请求。对照时留意两次启动各自是否有自动回收事件。旧版 HUD 日志可用 `--hud-console` 或 `--hud-log` 单独采集，但两轮应选用同一数据源。
