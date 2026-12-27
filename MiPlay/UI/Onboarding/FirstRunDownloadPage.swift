import SwiftUI

struct FirstRunDownloadPage: View {
    @Binding var selection: WineRuntimeVariant?
    let canSelectWine: Bool
    let wine: FirstRunResourceStatus
    let media: FirstRunResourceStatus
    let primaryTitle: String
    let primaryDisabled: Bool
    let onPrimary: () -> Void
    let onRetryMedia: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { window in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    FirstRunDownloadProgress(wine: wine, media: media)
                        .padding(.top, 24)
                    VStack(spacing: 0) {
                        resourceRow(title: L10n.text("Wine 运行环境"), icon: "shippingbox", status: wine) {
                            if let selected = selection {
                                if canSelectWine {
                                    Picker(L10n.text("Wine 版本"), selection: $selection) {
                                        ForEach(WineRuntimeVariant.selectableCases.filter { !$0.usesCXPreview }, id: \.self) { choice in
                                            Text(choice.descriptor.displayName).tag(Optional(choice))
                                                .disabled(!choice.isAvailable())
                                        }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                    .controlSize(.small)
                                    .accessibilityLabel(L10n.text("Wine 版本"))
                                } else {
                                    Text(selected.descriptor.displayName)
                                }
                                if selected.usesMetalSharp {
                                    Text(L10n.text("支持沉浸式窗口和 DualSense 原生触觉"))
                                } else if selected.isExperimental {
                                    Text(L10n.text("ARM Wine 使用独立游戏环境，自动启用 CrossArch。暂不支持原生手柄触觉。"))
                                }
                            }
                        }
                        Divider()
                        resourceRow(title: L10n.text("主页背景素材"), icon: "photo.on.rectangle.angled", status: media) {
                            if let failure = media.failure {
                                Text(verbatim: failure)
                                    .textSelection(.enabled)
                                Button(L10n.text("重试背景下载"), action: onRetryMedia)
                                    .buttonStyle(.link)
                                    .accessibilityIdentifier("firstRunRetryMedia")
                            } else {
                                Text(L10n.text("游戏主页使用的图片或视频。"))
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 7)

                    Button(action: onPrimary) {
                        Label(primaryTitle, systemImage: primarySymbol)
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(primaryDisabled)
                    .accessibilityIdentifier("firstLaunchPrimary")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, 12)
                }
                .frame(maxWidth: 688)
                .padding(.horizontal, window.size.width < 660 ? 28 : 48)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: window.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(colors: [.blue.opacity(0.045), .clear, .cyan.opacity(0.025)],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
            }
            .ignoresSafeArea()
        }
        .accessibilityIdentifier("firstRunWineSetup")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(colorScheme == .dark ? "DockIconDark" : "DockIconLight")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 31, height: 31)
                    .accessibilityHidden(true)
                Text(verbatim: "MiPlay")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 5)
            Text(L10n.text("下载运行资源"))
                .font(.system(size: 37, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text(L10n.text("MiPlay 会检查本机已有的资源，按需下载。"))
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var primarySymbol: String {
        if wine.isReady && (media.isReady || media.failure != nil) { return "arrow.right" }
        if wine.failure != nil { return "arrow.clockwise" }
        return "arrow.down.to.line"
    }

    private func resourceRow<Detail: View>(
        title: String, icon: String, status: FirstRunResourceStatus, @ViewBuilder detail: () -> Detail
    ) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 35, height: 35)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                detail()
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Label {
                HStack(spacing: 4) {
                    Text(verbatim: status.title)
                    if let fraction = status.operation?.fraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down).locale(L10n.locale))
                            .monospacedDigit()
                    }
                }
            } icon: {
                Image(systemName: status.symbol)
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(status.tint)
            .accessibilityElement(children: .combine)
        }
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
    }
}
