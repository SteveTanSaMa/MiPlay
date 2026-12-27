# Wine 版本管理（全局）

## 背景与决策

- 2026-12-08：默认运行时迁移到 WineForge 后，重新开放"版本列表"。本设计取代 ADR-037/040 中"单一固定 runtime、不提供版本列表"的部分。
- 选择范围为**全局**：不引入按游戏覆盖。理由是多版本同时存在会成倍占用空间（单个 runtime ≈724M，另加共享 prefix 与每款游戏环境）。
- 管理逻辑简化为三个动作：**下载 / 删除 / 选中**。不提供按游戏覆盖、任意来源或用户 URL。

## 模型

- 版本清单 = 打包 catalog 中 `selectable == true` 且 `source.strategy == pinnedAsset` 的条目。
- 安装状态 = `WineVersions/<tag>/bin/wine` 可执行。
- 选中状态 = `AppData.wineRuntimeVariant`（全局单值）。
- 每款游戏继续从当前选中 runtime 克隆独立环境；切换版本时，共享 prefix 因 `runtimeIdentity` 不同会在下次准备时重建。

## 已适配版本

- `wineforge-11.22-0.6.0.9`（Wine 11.22，默认）——原固定版本。
- `wineforge-12.0-rc2-0.6.11`（Wine 12.0-rc2，x86_64，可选）。
- `0.6.10`（Wine 11.23）与当前补丁集也不兼容（fullscreen/focus 结构变化），且上游可能重传，暂不纳入。

## 版本注册脚本

- `Tools/WineCompatibility/add_wineforge_release.py`：输入 tag、Wine 版本、selectionID、release tag、DMG、源码 revision/sha/directory、engine root；自动计算 DMG 身份与 stock 哈希，克隆模板 profile，写入两个 catalog。

## API

- `WineVersionManager.fetchAvailableVersions()`：列出全部可选 pinned 条目及其安装/选中状态。
- `getInstalledVersions()`：过滤出已安装条目。
- `deleteVersion(tagName:)`：删除 runtime 目录；游戏 launching/running、激活的下载、或目录内仍有存活进程时拒绝。
- `SettingsViewModel.refreshWineVersionList()`、`deleteWineVersion(_:)`、`setupWineRuntime(tagName:)`、`downloadWineVersion(_:)`。

## 多版本下载与切换（全局）

- `WineRuntimeVariant.isExperimental` 改为 `!isSelectable`：所有可选 catalog 条目共享 `WineVersions/` 布局；只有不可选的历史构建（ARM64 alpha）走 `WineExperiments/`。
- `WineRuntimeDescriptor.sourceRoot`、`WineVersionManager.initialize`、readiness、catalog、delete、旧资产迁移均改为使用"当前选中 tag"或全部可选 tag。
- `TaskScheduler.wineRuntimeSetup` 从 `context["runtimeIdentity"]` 取目标 tag；`TaskSchedulerScheduling` 用该 tag 查找 catalog 条目并调用 `downloadAndInstall(version:)`（下载流本身已按 `version.tagName` 参数化）。
- `WineGameEnvironmentStorage`：不同 managed 变体共享同一游戏目录，查询非当前变体时返回"该变体无环境"而不是身份错误；旧资产迁移保留所有可选 tag。

## UI（设置 → Wine）

- 列表行：前导图标——已安装为绿色对勾，未安装为云朵下载按钮；行尾——已安装显示垃圾桶删除按钮；当前选中显示"使用中"。
- 点击已安装行切换全局选中；未安装行点击云朵下载。
- 下方保留来源、运行状态与环境准备行。

## 未做 / 后续

- 新增的 UI 文案尚未写入 `MiPlay/Resources/Localizable.xcstrings`；当前会回退为中文源串，zh-Hans 正确，其他语言待补翻译。
