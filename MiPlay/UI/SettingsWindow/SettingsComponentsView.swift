import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Component files and the selected versions are shared by every game.
/// Per-game renderer and frame-generation preferences stay in the game pages.
struct ComponentsSettingsView: View {
    let settingsViewModel: SettingsViewModel

    var body: some View {
        Form {
            graphicsSection(for: .dxmt)
            graphicsSection(for: .gptk)
            lsfgSection
        }
        .formStyle(SettingsFormStyle(bottomInset: 4))
    }

    private func graphicsSection(for backend: GraphicsBackend) -> some View {
        let destination = backend == .dxmt ? ComponentDownloadLinks.dxmt : ComponentDownloadLinks.gptk
        let versionHelp = L10n.text("版本适用于所有游戏，下次启动生效")
        let downloadHelp = backend == .dxmt
            ? L10n.text("下载 DXMT")
            : L10n.text("登录 Apple 账号下载 GPTK")

        return Section {
            LabeledContent(L10n.text("版本")) {
                if settingsViewModel.graphicsComponentOperationBackend == backend,
                   !settingsViewModel.isImportingGraphicsComponent, settingsViewModel.downloadingDXMTReleaseID == nil {
                    OperationProgressView(title: L10n.text("正在切换版本"), fraction: nil)
                } else {
                    versionPicker(for: backend)
                }
            }
            .settingsRowLayout()
            .settingsHelp(versionHelp)

            LabeledContent(L10n.text("下载")) {
                downloadLink(destination: destination,
                             accessibilityLabel: L10n.text("打开 %@ 下载页面", backend.displayName))
            }
            .settingsRowLayout()
            .settingsHelp(downloadHelp)

            LabeledContent(L10n.text("导入")) {
                if settingsViewModel.isImportingGraphicsComponent, settingsViewModel.graphicsComponentOperationBackend == backend {
                    OperationProgressView(title: L10n.text("正在导入 %@", backend.displayName), fraction: nil)
                } else {
                    Button(L10n.text("选择…")) { chooseComponent(for: backend) }
                        .settingsActionButton()
                        .accessibilityLabel(L10n.text("导入 %@ 组件", backend.displayName))
                        .disabled(settingsViewModel.isManagingGraphicsComponents)
                }
            }
            .settingsRowLayout()
            .settingsHelp(graphicsImportMessage(for: backend))
        } header: {
            Text(backend == .dxmt ? "DXMT" : "GPTK")
        }
    }

    @ViewBuilder private func versionPicker(for backend: GraphicsBackend) -> some View {
        let versions = installedVersions(for: backend)
        let selected = settingsViewModel.selectedGraphicsComponents[backend]
        let placeholder = versions.isEmpty
            ? L10n.text(settingsViewModel.isManagingGraphicsComponents ? "正在准备…" : "尚未导入")
            : L10n.text("请选择版本")
        let selectedTitle = selected.map(componentVersionTitle) ?? placeholder
        let label = L10n.text("%@ 版本", backend.displayName)
        let picker = Picker(label, selection: Binding<String?>(
            get: { settingsViewModel.selectedGraphicsComponents[backend]?.id },
            set: { id in
                guard let id else { return }
                Task { await settingsViewModel.selectGraphicsComponent(id: id, backend: backend) }
            }
        )) {
            if selected == nil {
                Text(placeholder).tag(String?.none)
            }
            ForEach(versions, id: \.id) { component in
                Text(componentVersionTitle(component))
                    .tag(Optional(component.id))
            }
        }
        if versions.isEmpty {
            emptyVersionValue(placeholder).accessibilityRepresentation { picker.disabled(true) }
        } else {
            picker
                .settingsValuePicker(width: 264, selectedTitle: selectedTitle)
                .accessibilityLabel(label)
                .disabled(settingsViewModel.isManagingGraphicsComponents)
        }
    }

    private func componentVersionTitle(_ component: GraphicsComponentStore.Component) -> String {
        let bundled = component.backend == .dxmt
            ? settingsViewModel.bundledDXMTComponent
            : settingsViewModel.bundledGPTKComponent
        return component.id == bundled?.id
            ? L10n.text("%@（内置）", component.displayName) : component.displayName
    }

    private func installedVersions(for backend: GraphicsBackend) -> [GraphicsComponentStore.Component] {
        var versions = settingsViewModel.graphicsComponentsByBackend[backend] ?? []
        // A corrupt inactive import must not hide the validated bundled fallback.
        let bundled = backend == .dxmt
            ? settingsViewModel.bundledDXMTComponent
            : settingsViewModel.bundledGPTKComponent
        let extra = [settingsViewModel.selectedGraphicsComponents[backend], bundled]
        for case let component? in extra where !versions.contains(where: { $0.id == component.id }) {
            versions.append(component)
        }
        return versions
    }

    private var lsfgSection: some View {
        Section {
            LabeledContent(L10n.text("版本")) {
                if settingsViewModel.isManagingLSFGShaders && !settingsViewModel.isImportingLSFGShader {
                    OperationProgressView(title: L10n.text("正在切换版本"), fraction: nil)
                } else {
                    shaderVersionPicker
                }
            }
            .settingsRowLayout()
            .settingsHelp(L10n.text("版本适用于所有游戏，下次启动生效"))

            LabeledContent(L10n.text("下载")) {
                downloadLink(destination: ComponentDownloadLinks.lsfg,
                             accessibilityLabel: L10n.text("打开 Lossless Scaling Steam 页面"))
            }
            .settingsRowLayout()
            .settingsHelp(L10n.text("下载 Lossless Scaling"))

            LabeledContent(L10n.text("导入")) {
                if settingsViewModel.isImportingLSFGShader {
                    OperationProgressView(title: L10n.text("正在导入 %@", "LSFG"), fraction: nil)
                } else {
                    Button(L10n.text("选择…"), action: chooseShaderPackage)
                        .settingsActionButton()
                        .accessibilityLabel(L10n.text("导入 LSFG 插帧资源"))
                        .disabled(settingsViewModel.isManagingLSFGShaders)
                }
            }
            .settingsRowLayout()
            .settingsHelp(L10n.text("从 lsfg-vk 测试分支导入 lsfg-vk.dll"))
        } header: {
            HStack {
                Text("LSFG")
                if !settingsViewModel.lsfgComponentInstalled {
                    Spacer()
                    Text(L10n.text("尚未安装"))
                        .settingsHelp(L10n.text("此版本缺少 LSFG 运行组件，暂时无法启用插帧"))
                }
            }
        }
    }

    @ViewBuilder private var shaderVersionPicker: some View {
        let packages = settingsViewModel.lsfgShaderPackages
        let selected = packages.first { $0.id == settingsViewModel.selectedLSFGShaderID }
        let placeholder = L10n.text(packages.isEmpty ? "尚未导入" : "请选择版本")
        let label = L10n.text("LSFG 版本")
        let picker = Picker(label, selection: Binding<String?>(
            get: { settingsViewModel.selectedLSFGShaderID },
            set: { id in
                guard let id else { return }
                Task { await settingsViewModel.selectLSFGShader(id: id) }
            }
        )) {
            if settingsViewModel.selectedLSFGShaderID == nil {
                Text(placeholder).tag(String?.none)
            }
            ForEach(packages) { package in
                Text(shaderVersionTitle(package)).tag(Optional(package.id))
            }
        }
        if packages.isEmpty {
            emptyVersionValue(placeholder).accessibilityRepresentation { picker.disabled(true) }
        } else {
            picker
                .settingsValuePicker(selectedTitle: selected.map(shaderVersionTitle) ?? placeholder)
                .accessibilityLabel(label)
                .disabled(settingsViewModel.isManagingLSFGShaders)
        }
    }

    /// The empty menu has no choices. Fit its entire status in the compact
    /// control, including languages whose translation is wider than 70 pt.
    private func emptyVersionValue(_ title: String) -> some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 15))
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8, weight: .medium))
        }
        .fixedSize()
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(minWidth: 100, minHeight: 28, alignment: .trailing)
        .foregroundStyle(SettingsPalette.secondary.opacity(0.8))
        .background(SettingsPalette.control.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
    }

    private func graphicsImportMessage(for backend: GraphicsBackend) -> String {
        backend == .gptk
            ? L10n.text("选择 Game Porting Toolkit 的 .dmg 镜像或组件文件夹。")
            : L10n.text("选择解压后的 DXMT 组件文件夹。")
    }

    private var lsfgImportMessage: String {
        L10n.text("选择 Lossless Scaling 的 lsfg-vk.dll；普通 Lossless.dll 不适用于此插帧组件。")
    }

    private func shaderVersionTitle(_ package: LSFGResources.ShaderPackage) -> String {
        let title = package.version ?? L10n.text("文件未提供版本号")
        let duplicates = settingsViewModel.lsfgShaderPackages.filter { $0.version == package.version }.count > 1
        return duplicates || package.version == nil ? "\(title) · \(package.id.prefix(8))" : title
    }

    private func downloadLink(destination: URL, accessibilityLabel: String) -> some View {
        Link(destination: destination) {
            Text(destination.absoluteString)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .foregroundStyle(SettingsPalette.link)
        .focusEffectDisabled()
        .accessibilityLabel(accessibilityLabel)
    }

    private func chooseComponent(for backend: GraphicsBackend) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = backend == .gptk
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.text("导入")
        panel.message = graphicsImportMessage(for: backend)
        if backend == .gptk {
            panel.allowedContentTypes = [UTType(filenameExtension: "dmg") ?? .data]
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
        panel.prompt = L10n.text("导入")
        panel.message = lsfgImportMessage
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
