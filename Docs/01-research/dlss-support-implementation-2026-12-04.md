# MiPlay 的 DLSS 兼容支持：实现链路与边界

> 调研日期：2026-12-04  
> 范围：MiPlay 启动器的设置、运行时组件部署、Wine 启动环境，以及本地 DXMT 的 NVAPI/NGX 实现。

## 结论摘要

MiPlay 提供的是 **DLSS 接口兼容**，不是在 Apple Silicon 上运行 NVIDIA 的 DLSS 模型或调用 NVIDIA Tensor Core。游戏仍须原生集成 NGX/DLSS 并提交颜色、深度、运动矢量等输入。DXMT 路径由自带的 `nvngx.dll` 实现一部分 D3D11 NGX API，再将 Super Sampling 的 Evaluate 调用转成 DXMT 的 MetalFX Temporal Upscale 调用；GPTK 路径则部署 Apple GPTK 提供的 `nvngx-on-metalfx.dll`，通过 D3DMetal/MetalFX 适配层提供兼容入口。

因此，设置开关只负责准备并暴露相应的 vendor 扩展。它不会给不支持 DLSS 的游戏添加 DLSS，也不会自动修改游戏的分辨率或质量档位。开关打开、组件部署成功、NGX 报告功能可用和游戏中实际完成超分，是四个不同的验证层级。

## 总体结构

```mermaid
flowchart LR
    A[MiPlay 设置：DLSS 兼容] --> B[持久化 dlssCompatibility]
    B --> C[按游戏配置和组件状态计算 vendorExtensions]
    C --> D[部署图形组件到 Wine runtime 和游戏 prefix]
    C --> E[配置环境变量、DLL 加载规则和必要注册表]
    D --> F{所选后端}
    E --> F
    F -->|DXMT / D3D11| G[nvapi64.dll + nvngx.dll]
    G --> H[DXMT NVAPI / NGX ABI]
    H --> I[MetalFX Temporal Upscale]
    F -->|GPTK / D3DMetal| J[Apple nvapi64.dll + nvngx-on-metalfx.dll]
    J --> K[Apple D3DMetal / MetalFX 适配]
    I --> L[游戏原生 NGX 调用]
    K --> L
```

这里的 DLL、注册表和 GPU 身份信息是兼容层需要的 Windows 可见接口。它们不能把 Mac 上的 Metal GPU 变成 NVIDIA GPU；渲染最终仍由 Apple GPU 和对应的 MetalFX 路径完成。

## MiPlay 启动器做了什么

### 设置与默认值

“通用设置”中的「DLSS 兼容（实验性）」写入 `GameEnvironmentSettings.dlssCompatibility`。新设置默认关闭；旧版配置没有该字段时解码为 `false`，因此升级不会意外打开 vendor 扩展。界面说明游戏必须原生支持 DLSS，并让用户在游戏内选择质量档位。

普通启动会把此设置和游戏兼容配置合并：

```text
wantsVendorExtensions = dlssCompatibility || launchProfile.requiresVendorExtensions
```

所以 `dlssCompatibility` 是用户 opt-in；另有游戏 profile 可以强制需要 vendor extensions。例如崩坏：星穹铁道的 profile 将 `requiresVendorExtensions` 设为 `true`，不依赖用户开关。兼容启动配置则将该开关在本次启动中强制视为关闭。

### 启动顺序和失败处理

1. 根据游戏与图形设置选择 DXMT 或 GPTK 组件、Wine runtime 和 prefix。
2. 对有早期 NGX 探测要求的游戏，在最终启动前写入 Wine 注册表。星穹铁道会准备 NVIDIA 全局标识、`nvlddmkm` 服务标识和 `NGXCore\FullPath`，之后排空辅助 Wine server。
3. 在启动游戏前通过 `GraphicsRuntimeDeployment.stage` 将选定后端的 PE DLL 和 Unix bridge 文件部署到 runtime/prefix，并记录可恢复的原始状态。
4. 若游戏 profile 强制需要 vendor extensions，但 staging 未就绪，则拒绝启动。普通 opt-in 场景会记录 `launch.nvext_prepared` 或 `launch.nvext_unavailable`，并按 staging 结果关闭扩展。
5. 生成后端专属的环境变量和 `WINEDLLOVERRIDES`，再交给 Wine 启动器执行游戏。
6. Wine 退出后恢复 runtime/prefix 中被覆盖的图形文件。

`launch.nvext_prepared` 表示组件文件准备完成，不代表游戏已调用 NGX，更不代表超分画面正确。`DXMT_ENABLE_NVEXT` 在禁用或资产未就绪时明确传入 `0`，避免从 MiPlay 或开发环境继承到意外开启的状态。

### DXMT 组件部署

DXMT 的组件导入允许不带 NV 扩展，但 `nvapi64.dll` 和 `nvngx.dll` 必须成对存在。选择启用时，MiPlay 将这对 DLL 从所选 DXMT 组件复制到 Wine 的 `lib/wine/x86_64-windows` 和 prefix 的 `drive_c/windows/system32`。两处都部署，避免运行时 DLL 和 prefix 中的旧副本互相覆盖。

关闭时不使用旧版遗留的 vendor DLL；可用的原始备份会在该会话中恢复。图形部署有 journal，替换采用临时文件再原子 rename，游戏结束后按 journal 恢复。

### GPTK 组件部署

GPTK 路径使用用户导入的 Apple GPTK 组件：

- D3D PE 模块从组件的 `wine/x86_64-windows` 部署；其 Unix 侧 D3D 模块链接到该组件的 `external/libd3dshared.dylib`。
- 开启扩展时，若 GPTK 包含 `nvngx-on-metalfx.dll`，MiPlay 把它作为 `nvngx.dll` 部署；同时部署 GPTK 提供的 `nvapi64.dll`，并为 Wine Unix loader 建立 bridge 链接。
- 环境中设置 `D3DM_ENABLE_METALFX=1`。组件目录型 Wine 还会设置 `D3DMETAL_UPSCALER_PROFILE=nvidia`、vendor/device ID 和对应的 Wine DLL 加载规则。
- 关闭时不部署 Apple vendor DLL，并让 MetalFX 扩展变量为 `0`；组件目录型 Wine 还会用 `WINEDLLOVERRIDES` 显式禁用 `nvapi`/`nvngx`。

`nvngx-on-metalfx.dll` 是 Apple GPTK 侧的适配文件，不是 DXMT 构建出的 NGX DLL。仓库中可读到它的部署和选择逻辑，但 Apple 适配器内部实现并不在 MiPlay 源码内。

## DXMT：D3D11 NGX 到 MetalFX Temporal Upscale

DXMT 自带的 `src/nvngx/nvngx.cpp` 是本仓库中可直接阅读的 NGX 实现。它主要覆盖 D3D11 的 Super Sampling 功能：

### 1. 暴露 NGX/NVAPI 可发现性

DXMT 的 DXGI 初始化读取 `DXMT_ENABLE_NVEXT`。开启时，它设置 Wine 注册表中的 NVIDIA/NGX 发现值，并将内部扩展状态设为 NVIDIA；关闭时删除相关值。`nvngx.dll` 加载时会通过 DXGI 的 DXMT 扩展 GUID 查询该状态，扩展未开启就拒绝加载。

DXGI adapter 描述也会把 `VendorId` 报为 `0x10DE`，让游戏能够走 NVIDIA vendor-extension 探测分支。这是兼容层报告的身份，不表示实际硬件或设备驱动发生变化。DXMT 的 NVAPI DLL 也实现了部分接口；例如返回 RTX 4090 名称，但不少时钟、总线和显存查询明确返回 `NVAPI_NOT_SUPPORTED`，不能视为完整 NVIDIA 驱动/API 实现。

### 2. NGX 能力发现与创建

- `NVSDK_NGX_D3D11_Init*` 当前直接返回成功。
- `GetCapabilityParameters` 将 `SuperSampling.Available` 报为 `1`，并提供最优设置回调；`GetFeatureRequirements` 对 Super Sampling 报为 supported。
- `CreateFeature` 只处理 `NVNGX_FEATURE_SUPERSAMPLING`。它通过 DXMT D3D11 context extension 检查 `MTL_FEATURE_METALFX_TEMPORAL_SCALER`；设备不支持时返回 `FEATURE_NOT_SUPPORTED`。然后读取宽高、输出宽高、质量和创建 flags，生成 feature handle。

能力查询中的 available 值是兼容接口给游戏的发现信号；真正创建时仍有 MetalFX 功能检查。不能只根据 `Available=1` 判断目标机器一定能创建或评估该功能。

### 3. 游戏画质档位转换

`NVNGX_DLSS_GetOptimalSettingsCallback` 根据 NGX 的 `PerfQualityValue` 计算一个输入比例并回填 `Scale`、`SuperSampling.ScaleFactor` 和输出宽高。当前代码对应的比例包括：

| 档位 | 比例 |
|---|---:|
| Ultra Performance | 1/3 |
| Performance | 1/2 |
| Quality | 1/1.5 |
| Ultra Quality | 1/1.3 |
| DLAA | 1.0 |
| Balanced/默认分支 | 0.58 |

这是给游戏的分辨率建议，不是 NVIDIA DLSS 模型的档位实现。游戏仍负责按建议渲染并把正确的纹理、运动矢量和 jitter 提供给后端。

### 4. Evaluate 映射

`EvaluateFeature` 从 NGX 参数中取 `Color`、`Output`、`Depth`、`MotionVectors`，可选取 `ExposureTexture`，并读取 DLSS render subrect 尺寸。随后把 NGX flags/参数映射到 `MTL_TEMPORAL_UPSCALE_D3D11_DESC`：

- 反转深度、自动曝光、运动矢量是否处于 display resolution；
- jitter offset、motion-vector scale、pre-exposure 和 reset 标志；
- 颜色、输出、深度、运动矢量及曝光纹理。

最终调用 DXMT context extension 的 `TemporalUpscale(&desc)`。因此这条路径是 **NGX 调用形状兼容 + MetalFX 时间缩放执行**。它不加载 NVIDIA DLSS 权重或 NVIDIA 驱动实现。代码中创建时保存的质量值没有直接参与 Evaluate；档位主要通过前面的尺寸建议由游戏侧消费。

DXMT 文件中未找到 D3D12 NGX 初始化/创建/评估导出；本地 `nvngx.cpp` 实现对应的是 D3D11 API。因此不要将这一具体实现扩大解释为 DXMT 已实现 D3D12 DLSS。

## GPTK：D3DMetal/MetalFX 路径与绝区零 D3D12

GPTK 是另一条后端路径。对于组件目录型 Wine，MiPlay 为 GPTK 设置 `GRAPHICS_BACKEND=d3dmetal`、GPTK runtime/Unix library 目录，并按 vendor 开关生成加载规则。打开时设置 NVIDIA upscaler profile 和 vendor/device ID，以便游戏/运行时走相应兼容分支。

绝区零还支持在选择 GPTK 时请求 `-use-d3d12`。当绝区零与 D3D12 设置同时启用时，MiPlay 注入 `D3DM_DEVICE_DESCRIPTION=NVIDIA GeForce RTX 4090`。注释记载 GPTK 4.0 beta 3 虽报告 RTX 4090 PCI ID，但设备描述会显示为 “AMD Compatibility Mode”；该变量用于修正给游戏看的描述。对应单测检查此描述只会在 GPTK、vendor 扩展开启且请求该兼容描述时设置。

这条 D3D12 入口与 DXMT 的 D3D11 `nvngx.cpp` 是两件事：GPTK 侧依赖 Apple 提供的 NGX-on-MetalFX DLL 和 D3DMetal bridge。MiPlay 实验记录中的 x86_64 D3D12 程序完成了设备/命令/fence 测试；DLSS 相关记录只确认 NGX 初始化成功并返回 `SuperSampling.Available=1`。游戏菜单、实际超分帧和图像质量仍需游戏内验收。

## 构建与组件来源

DXMT Meson 选项 `enable_nvapi`、`enable_nvngx` 默认都是 `false`，目标 DLL 会被构建成 Wine builtin。要让自建 DXMT 包含这两个组件，构建时必须显式打开对应选项并把 `nvapi64.dll` 与 `nvngx.dll` 一起打包。

MiPlay 当前内置的 `RuntimeAssets/dxmt/ASSET_MANIFEST.json` 记录了一个 NVAPI/NGX 已开启的七文件 DXMT 组件快照及 SHA-256。项目另有用于独立候选构建的构建说明，其默认发布候选刻意关闭 NVAPI、NGX；这类候选包如果未带两个 DLL，就不能因内置快照有它们而推断候选包也支持 vendor 扩展。MiPlay 的组件校验和按需 staging 会继续以用户实际选中的组件内容为准。

## 已有验证与未覆盖范围

仓库已有自动测试覆盖：旧设置迁移与默认关闭、资源未就绪时 fail closed、NVAPI/NGX 资产配对和双位置替换、DXMT/GPTK 切换时文件恢复、GPTK vendor 环境变量、D3D12 adapter 描述条件，以及 GameLauncher 环境变量传递。

已有图形后端生产部署测试会验证 DLL 字节、桥接模块加载、D3D11 合成程序运行和退出恢复。README 明确说明 vendor-extension 用例 **没有执行 DLSS 或 MetalFX 渲染**。另有独立 x86_64 Wine + GPTK 的合成 D3D12 记录确认 NGX 初始化和能力查询，但没有完成游戏内图像与帧率对比。

所以目前有代码级 NGX/MetalFX 集成和环境/部署测试；这组证据不等于每款游戏都兼容。报告也不将 UI 文案里的“帧生成”视作已验证功能：DXMT `nvngx.cpp` 中实现的 NGX feature 是 Super Sampling，尚无此仓库内的 NGX Frame Generation Evaluate 路径或实机帧生成验收记录。

## 给相似项目的实现要点

可以把方案拆成三层来复用：

1. **Windows 兼容面**：按目标后端补足游戏探测的 NVAPI/DXGI/NGX 接口与注册表信号，只暴露已实现的 feature。
2. **Metal 执行面**：将游戏提交的颜色、深度、运动矢量、jitter、曝光和 reset 信息映射到 MetalFX Temporal Upscaler；对设备能力做运行时检查。
3. **启动器部署面**：开关默认关闭、设置持久化兼容；成对校验 vendor DLL；部署到 runtime 和 prefix；启动环境显式开/关；失败时不声称就绪；通过 journal/备份在游戏退出后恢复。

验证时分别检查“游戏发现 feature”“feature 创建成功”“Evaluate 真正提交 MetalFX”“游戏画面正常”和“同场景 GPU 时间/帧表现”。不要把伪造的 NVIDIA adapter 描述、DLL 已加载或 NGX availability 查询单独当成 DLSS 渲染证据。

## 代码导航

| 位置 | 关键内容 |
|---|---|
| [`AppData.swift`](../../MiPlay/Infrastructure/Persistence/AppData.swift) | `GameEnvironmentSettings`、默认值、旧配置解码、扩展环境 |
| [`SettingsAppViews.swift`](../../MiPlay/UI/SettingsWindow/SettingsAppViews.swift) | DLSS 兼容开关与说明 |
| [`GameLaunchSession.swift`](../../MiPlay/Domain/Launch/GameLaunchSession.swift#L361) | `wantsVendorExtensions`、组件 staging、fail closed、启动环境合成 |
| [`LaunchCompatibilityEnvironment.swift`](../../MiPlay/Domain/Launch/LaunchCompatibilityEnvironment.swift#L58) | 游戏 profile、星穹铁道强制 vendor extensions |
| [`GameLaunchPreparation.swift`](../../MiPlay/Domain/Launch/GameLaunchPreparation.swift#L130) | 星穹铁道早期 NGX 注册表准备 |
| [`GraphicsRuntimeDeployment.swift`](../../MiPlay/Infrastructure/Graphics/GraphicsRuntimeDeployment.swift#L75) | DXMT/GPTK 两条 DLL 部署、备份与恢复 |
| [`GraphicsLaunchEnvironment.swift`](../../MiPlay/Infrastructure/Graphics/GraphicsLaunchEnvironment.swift#L26) | DXMT/GPTK 后端环境变量和 Wine DLL overrides |
| [`GraphicsComponentStore.swift`](../../MiPlay/Infrastructure/Graphics/GraphicsComponentStore.swift#L253) | DXMT NVAPI/NGX 成对检查与组件导入 |
| [`LaunchOptimizationTests.swift`](../../MiPlayTests/LaunchOptimizationTests.swift#L1254) | 设置迁移、部署及环境选择测试 |
| [`Graphics README`](../../Tools/Graphics/README.md#L103) | 图形 smoke test 的覆盖边界 |
| [`WineExperiments README`](../../Tools/WineExperiments/README.md#L87) | GPTK D3D12/NGX 查询实验记录 |
| [`ASSET_MANIFEST.json`](../../RuntimeAssets/dxmt/ASSET_MANIFEST.json) | 当前内置 DXMT 组件及文件哈希 |
| [`nvngx.cpp`](../../../MiPlay%20DXMT/src/nvngx/nvngx.cpp#L44) | DXMT D3D11 NGX API 与 MetalFX Temporal Upscale 调用 |
| [`dxgi.cpp`](../../../MiPlay%20DXMT/src/dxgi/dxgi.cpp#L17) | DXMT NVEXT 开关、注册表与初始化 |
| [`nvapi.cpp`](../../../MiPlay%20DXMT/src/nvapi/nvapi.cpp#L21) | DXMT 的部分 NVAPI 实现 |

> 版本口径：报告按 2026-12-04 工作区中可见的源码和资产分析。MiPlay App 工作树含本地未提交修改；请将本文视为该工作区快照的代码说明，不等同于某个已发布版本的承诺。
