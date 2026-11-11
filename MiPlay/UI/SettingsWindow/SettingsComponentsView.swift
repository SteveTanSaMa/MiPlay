import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Component files and the selected versions are shared by every game.
/// Per-game renderer and frame-generation preferences stay in the game pages.
struct ComponentsSettingsSection: View {
    let settingsViewModel: SettingsViewModel

    var body: some View {
        Group {
            graphicsSection(for: .dxmt)
            graphicsSection(for: .gptk)
            lsfgSection
        }
    }

    private func graphicsSection(for backend: GraphicsBackend) -> some View {
        Section {
            LabeledContent("版本") {
                versionPicker(for: backend)
            }
            .settingsRowLayout()

            LabeledContent("下载") {
                downloadLink(destination: backend == .dxmt ? ComponentDownloadLinks.dxmt : ComponentDownloadLinks.gptk,
                             accessibilityLabel: "打开 \(backend.displayName) 下载页面")
            }
            .settingsRowLayout()

            LabeledContent("导入") {
                HStack(spacing: 10) {
                    if settingsViewModel.isManagingGraphicsComponents,
                       settingsViewModel.graphicsComponentOperationBackend == backend {
                        ProgressView().controlSize(.small)
                    }
                    Button("选择…") { chooseComponent(for: backend) }
                        .settingsActionButton()
                        .accessibilityLabel("导入 \(backend.displayName) 组件")
                        .disabled(settingsViewModel.isManagingGraphicsComponents)
                }
            }
            .settingsRowLayout()
        } header: {
            Text(backend == .dxmt ? "DXMT" : "GPTK")
        } footer: {
            if backend == .dxmt {
                Text("导入解压后的 DXMT 组件文件夹。内置版本可在版本菜单中恢复；版本选择由所有游戏共用，下次启动生效")
            } else {
                Text("从 Apple Developer 下载后导入 DMG 或组件文件夹。下载需要登录 Apple 账号")
            }
        }
    }

    private func versionPicker(for backend: GraphicsBackend) -> some View {
        let versions = installedVersions(for: backend)
        let selected = settingsViewModel.selectedGraphicsComponents[backend]
        return Picker("\(backend.displayName) 版本", selection: Binding<String?>(
            get: { settingsViewModel.selectedGraphicsComponents[backend]?.id },
            set: { id in
                guard let id else { return }
                Task { await settingsViewModel.selectGraphicsComponent(id: id, backend: backend) }
            }
        )) {
            if selected == nil {
                Text(versions.isEmpty
                     ? (settingsViewModel.isManagingGraphicsComponents ? "正在准备…" : "尚未导入")
                     : "请选择版本")
                    .tag(String?.none)
            }
            ForEach(versions, id: \.id) { component in
                Text(component.id == settingsViewModel.bundledDXMTComponent?.id
                     ? "\(component.displayName)（内置）" : component.displayName)
                    .tag(Optional(component.id))
            }
        }
        .settingsValuePicker()
        .accessibilityLabel("\(backend.displayName) 版本")
        .disabled(versions.isEmpty || settingsViewModel.isManagingGraphicsComponents)
    }

    private func installedVersions(for backend: GraphicsBackend) -> [GraphicsComponentStore.Component] {
        var versions = settingsViewModel.graphicsComponentsByBackend[backend] ?? []
        // A corrupt inactive import must not hide the validated bundled fallback.
        let extra = [settingsViewModel.selectedGraphicsComponents[backend],
                     backend == .dxmt ? settingsViewModel.bundledDXMTComponent : nil]
        for case let component? in extra where !versions.contains(where: { $0.id == component.id }) {
            versions.append(component)
        }
        return versions
    }

    private var lsfgSection: some View {
        Section {
            LabeledContent("版本") {
                Picker("LSFG 版本", selection: Binding<String?>(
                    get: { settingsViewModel.selectedLSFGShaderID },
                    set: { id in
                        guard let id else { return }
                        Task { await settingsViewModel.selectLSFGShader(id: id) }
                    }
                )) {
                    if settingsViewModel.selectedLSFGShaderID == nil {
                        Text(settingsViewModel.lsfgShaderPackages.isEmpty ? "尚未导入" : "请选择版本")
                            .tag(String?.none)
                    }
                    ForEach(settingsViewModel.lsfgShaderPackages) { package in
                        Text(shaderVersionTitle(package)).tag(Optional(package.id))
                    }
                }
                .settingsValuePicker()
                .accessibilityLabel("LSFG 版本")
                .disabled(settingsViewModel.lsfgShaderPackages.isEmpty || settingsViewModel.isManagingLSFGShaders)
            }
            .settingsRowLayout()

            LabeledContent("下载") {
                downloadLink(destination: ComponentDownloadLinks.lsfg,
                             accessibilityLabel: "打开 Lossless Scaling Steam 页面")
            }
            .settingsRowLayout()

            LabeledContent("导入") {
                HStack(spacing: 10) {
                    if settingsViewModel.isImportingLSFGShader {
                        ProgressView().controlSize(.small)
                    }
                    Button("选择…", action: chooseShaderPackage)
                        .settingsActionButton()
                        .accessibilityLabel("导入 LSFG 插帧资源")
                        .disabled(settingsViewModel.isManagingLSFGShaders)
                }
            }
            .settingsRowLayout()
        } header: {
            Text("LSFG")
        } footer: {
            Text("导入 Lossless Scaling「lsfg-vk」测试分支中的 lsfg-vk.dll。版本号从文件读取，可切换已导入版本，下次启动生效")
            if !settingsViewModel.lsfgComponentInstalled {
                Text("此版本缺少 LSFG 运行组件，暂时无法启用插帧")
            }
        }
    }

    private func shaderVersionTitle(_ package: LSFGResources.ShaderPackage) -> String {
        let title = package.version ?? "文件未提供版本号"
        let duplicates = settingsViewModel.lsfgShaderPackages.filter { $0.version == package.version }.count > 1
        return duplicates || package.version == nil ? "\(title) · \(package.id.prefix(8))" : title
    }

    private func downloadLink(destination: URL, accessibilityLabel: String) -> some View {
        Link(destination: destination) {
            Text(destination.absoluteString)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(Color.accentColor)
        .help(destination.absoluteString)
        .focusEffectDisabled()
        .accessibilityLabel(accessibilityLabel)
    }

    private func chooseComponent(for backend: GraphicsBackend) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = backend == .gptk
        panel.allowsMultipleSelection = false
        panel.prompt = "导入"
        if backend == .gptk {
            panel.allowedContentTypes = [UTType(filenameExtension: "dmg") ?? .data]
            panel.message = "选择 Game Porting Toolkit 的 .dmg 镜像或组件文件夹。"
        } else {
            panel.message = "选择解压后的 DXMT 组件文件夹。"
        }
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await settingsViewModel.importGraphicsComponent(from: url, backend: backend) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func chooseShaderPackage() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "dll") ?? .data]
        panel.prompt = "导入"
        panel.message = "选择 Lossless Scaling 的 lsfg-vk.dll；普通 Lossless.dll 不适用于此插帧组件。"
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await settingsViewModel.importLSFGShader(from: url) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}

/// Browser destinations are deliberately separate from installed-version choices.
private enum ComponentDownloadLinks {
    static let dxmt = URL(string: "https://github.com/3Shain/dxmt/releases")!
    static let gptk = URL(string: "https://developer.apple.com/download/all/?q=Game%20Porting%20Toolkit")!
    static let lsfg = URL(string: "https://store.steampowered.com/app/993090/Lossless_Scaling/")!
}
