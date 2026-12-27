import SwiftUI

/// Secondary content beside the game rail; bounded rows keep the artwork dominant.
struct GameNewsPanel: View {
    let game: GameType
    let imageCache: NewsBannerImageCache
    @State private var model: GameNewsViewModel
    @State private var hoveredPostID: GameNews.Post.ID?
    @State private var showsPostTooltip = false
    @Environment(\.openURL) private var openURL

    // Wide enough for the native 17pt overlay scroller plus a small text gap.
    private let horizontalInset: CGFloat = 20

    private var hasVisibleBanner: Bool {
        model.news?.game == game && !(model.news?.banners.isEmpty ?? true)
    }

    init(game: GameType, provider: any GameNewsProviding, imageCache: NewsBannerImageCache) {
        self.game = game
        self.imageCache = imageCache
        _model = State(initialValue: GameNewsViewModel(provider: provider))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let news = model.news, news.game == game, !news.banners.isEmpty {
                NewsBannerCarousel(game: game, banners: news.banners, imageCache: imageCache)
            }
            VStack(alignment: .leading, spacing: 8) {
                NewsCategoryPicker(selection: $model.category)
                newsRows
                    .frame(height: 96, alignment: .top)
            }
            .padding(.horizontal, horizontalInset)
            .padding(.vertical, 12)
        }
        // Clip the artwork itself while allowing the glass surface to draw its
        // own edge and refraction outside the panel's content.
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .modifier(DarkGlassSurface(interactive: false, samplingTopInset: hasVisibleBanner ? 160 : 0))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("%@游戏新闻", game.displayName))
        .onChange(of: game) { _, _ in clearPostTooltip() }
        .onChange(of: model.category) { _, _ in clearPostTooltip() }
        .task(id: hoveredPostID) {
            guard let id = hoveredPostID else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard !Task.isCancelled, hoveredPostID == id else { return }
            showsPostTooltip = true
        }
        .task(id: game) {
            await model.load(for: game)
        }
    }

    @ViewBuilder private var newsRows: some View {
        if model.news?.game == game, let news = model.news {
            let posts = news.posts(in: model.category)
            if posts.isEmpty {
                statusRow(L10n.text("暂无%@", model.category.title), symbol: "newspaper")
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(posts) { post in
                            Link(destination: post.link) {
                                HStack(spacing: 8) {
                                    Text(post.title).lineLimit(1).truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(post.date)
                                        .font(.body).monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .font(.system(size: 14))
                                .modifier(AdaptiveForegroundProtection(isText: true))
                                .frame(height: 32)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.link)
                            .focusEffectDisabled()
                            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                                openURL(post.link)
                                return .handled
                            }
                            .foregroundStyle(.primary)
                            .anchorPreference(key: NewsTitleTooltip.Preference.self, value: .bounds) { bounds in
                                guard showsPostTooltip, hoveredPostID == post.id else { return nil }
                                return NewsTitleTooltip(title: post.title, rowBounds: bounds)
                            }
                            .onHover { inside in
                                if inside {
                                    guard hoveredPostID != post.id else { return }
                                    showsPostTooltip = false
                                    hoveredPostID = post.id
                                } else if hoveredPostID == post.id {
                                    clearPostTooltip()
                                }
                            }
                            .accessibilityLabel(post.title)
                            .accessibilityValue(post.date)
                            .accessibilityHint(L10n.text("在默认浏览器中打开"))
                        }
                    }
                }
                // Extend only the viewport into the panel's trailing padding.
                // The matching content inset keeps titles/dates aligned with
                // the category buttons while the scroller uses that outer lane.
                .contentMargins(.trailing, horizontalInset, for: .scrollContent)
                .contentMargins(.trailing, 0, for: .scrollIndicators)
                .padding(.trailing, -horizontalInset)
                .scrollDisabled(posts.count <= 3)
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                    clearPostTooltip()
                }
                .id("\(game.rawValue)-\(model.category.rawValue)")
            }
        } else if model.state == .failed {
            statusRow(L10n.text("暂时无法加载新闻"), symbol: "wifi.exclamationmark")
        } else {
            OperationProgressView(title: L10n.text("正在加载新闻…"), usesBackgroundPalette: true)
                .frame(minHeight: 56)
        }
    }

    private func clearPostTooltip() {
        showsPostTooltip = false
        hoveredPostID = nil
    }

    private func statusRow(_ text: String, symbol: String) -> some View {
        Label {
            Text(text).modifier(AdaptiveForegroundProtection(isText: true))
        } icon: {
            Image(systemName: symbol).modifier(AdaptiveForegroundProtection())
        }
        .font(.system(size: 14)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
    }
}

struct NewsTitleTooltip: View {
    let title: String
    let rowBounds: Anchor<CGRect>

    var body: some View {
        GeometryReader { geometry in
            let row = geometry[rowBounds]
            Text(title)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: .rect(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.15)))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                .frame(width: row.width, height: max(0, row.minY - 5), alignment: .bottomLeading)
                .offset(x: row.minX)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    struct Preference: PreferenceKey {
        static let defaultValue: NewsTitleTooltip? = nil

        static func reduce(value: inout NewsTitleTooltip?, nextValue: () -> NewsTitleTooltip?) {
            value = nextValue() ?? value
        }
    }
}

private struct NewsBannerCarousel: View {
    let game: GameType
    let banners: [GameNews.Banner]
    let imageCache: NewsBannerImageCache
    @State private var index = 0
    @State private var hovering = false
    @State private var resumeAfter: Date?
    @AccessibilityFocusState private var accessibilityFocus: BannerControl?
    @FocusState private var keyboardFocus: BannerControl?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var current: GameNews.Banner? {
        guard !banners.isEmpty else { return nil }
        return banners[min(index, banners.count - 1)]
    }
    private var canRotate: Bool {
        banners.count > 1 && !reduceMotion && scenePhase == .active && !hovering
            && accessibilityFocus == nil && keyboardFocus == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if let banner = current {
                Link(destination: banner.link) {
                    NewsBannerImageView(url: banner.imageURL, imageCache: imageCache)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                    openURL(banner.link)
                    return .handled
                }
                .accessibilityLabel(L10n.text("%@官方活动，%@/%@", game.displayName, String(min(index + 1, banners.count)), String(banners.count)))
                .accessibilityHint(L10n.text("在默认浏览器中打开"))
                .onKeyPress(keys: [.leftArrow, .rightArrow], phases: .down) { press in
                    manuallyAdvance(press.key == .leftArrow ? -1 : 1)
                    return .handled
                }
                .accessibilityAction(named: Text(L10n.text("上一个活动"))) { manuallyAdvance(-1) }
                .accessibilityAction(named: Text(L10n.text("下一个活动"))) { manuallyAdvance(1) }
                .focused($keyboardFocus, equals: .banner)
                .accessibilityFocused($accessibilityFocus, equals: .banner)
            }
        }
        .overlay {
            if banners.count > 1 {
                HStack {
                    bannerArrow(L10n.text("上一个活动"), symbol: "chevron.left", delta: -1)
                    Spacer()
                    bannerArrow(L10n.text("下一个活动"), symbol: "chevron.right", delta: 1)
                }
                .padding(.horizontal, 8)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .accessibilityHidden(!hovering)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: hovering)
            }
        }
        .onHover { hovering = $0 }
        .onChange(of: game) { _, _ in index = 0; resumeAfter = nil }
        .onChange(of: banners) { _, _ in index = 0; resumeAfter = nil }
        .task(id: RotationKey(game: game, ids: banners.map(\.id), enabled: canRotate, resumeAfter: resumeAfter)) {
            guard canRotate else { return }
            var delay = max(8, resumeAfter?.timeIntervalSinceNow ?? 0)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled else { return }
                advance(1)
                delay = 8
            }
        }
    }

    private func bannerArrow(_ label: String, symbol: String, delta: Int) -> some View {
        Button {
            manuallyAdvance(delta)
        } label: {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 32, height: 36)
                .foregroundStyle(.white)
                // These arrows cover the changing news banner, not the game
                // artwork sampled for the rest of the launcher.
                .modifier(DarkGlassSurface(adaptsToBackground: false))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityLabel(label)
        .help(label)
    }

    private func manuallyAdvance(_ delta: Int) {
        resumeAfter = Date().addingTimeInterval(20)
        advance(delta)
    }

    private func advance(_ delta: Int) {
        guard !banners.isEmpty else { index = 0; return }
        // Image replacement uses a short fade; accessibility motion disables all animation.
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            index = (min(index, banners.count - 1) + delta + banners.count) % banners.count
        }
    }
    private enum BannerControl: Hashable { case banner }
    private struct RotationKey: Hashable { let game: GameType; let ids: [String]; let enabled: Bool; let resumeAfter: Date? }
}

private struct NewsBannerImageView: View {
    let url: URL
    let imageCache: NewsBannerImageCache
    @State private var loaded: NewsBannerImage?
    @State private var failed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let loaded {
                Image(decorative: loaded.cgImage, scale: 1)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 160)
                    .transition(.opacity)
            } else if failed {
                Label(L10n.text("查看官方活动"), systemImage: "arrow.up.right")
                    .font(.system(size: 14))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OperationProgressView(title: L10n.text("正在加载图片…"), usesBackgroundPalette: true)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: 160)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: loaded != nil)
        .task(id: url) {
            loaded = nil
            failed = false
            do {
                let image = try await imageCache.image(for: url)
                guard !Task.isCancelled else { return }
                loaded = image
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }
}
