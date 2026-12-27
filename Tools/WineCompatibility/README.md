# Wine 补丁构建

```sh
./Tools/WineCompatibility/build.py --list
./Tools/WineCompatibility/build.py wineforge-11.22-0.6.0.9 window-loader \
  --source /path/to/wine-source.tar.gz --output /path/to/artifacts
```

使用运行时标识和功能名选择构建脚本。可用 `--runtime` 指定原版运行时目录、`--source` 复用源码归档、`--output` 保存到临时目录。默认从 MiPlay 的应用数据目录读取原版运行时，并将产物写到清单中的资源目录。构建会核对源码及对应原版模块的 SHA-256。稳定版音频和完整 DualSense 构建在本机尚未安装默认运行时的情况下支持仅凭已校验的源码构建。

原有各模块构建入口和参数仍可使用。直接运行脚本时，默认从发行清单选择对应系列的版本。也可设置 `MIPLAY_WINE_RUNTIME_TAG` 选择同系列的已登记版本，或用 `MIPLAY_WINE_RUNTIME`、`MIPLAY_WINE_SOURCE`、`MIPLAY_WINE_BUILD_OUTPUT` 指定路径。原有专用覆盖变量和 ABI 检查仍生效，公共输出变量优先于专用输出变量。使用 `MIPLAY_BUILD_JOBS` 控制并行度。

接入新版 Wine 时，在发行清单登记版本和构建系列，在兼容性清单登记固定源码提交、归档 SHA-256、原版模块指纹和各角色对应的产物。同一系列的源码结构和 ABI 通过验证后可复用现有脚本。各角色的产物名须匹配其运行时目标文件名，例如 `windowDriver` 对应 `winemac.so`。窗口加载器的版本号取自已验证的源码，链接参数、补丁应用顺序和模块专用验证保留在构建脚本内。[发行清单](../../RuntimeAssets/wine-distributions.json) · [兼容性清单](../../RuntimeAssets/wine-compatibility.json)

如果新版通过了同一二进制的兼容性验证，两个版本可以在清单中直接引用同一个产物路径，各自保留原版指纹和依赖。运行时的安装来源和下载策略仍由 Wine 版本配置管理。
