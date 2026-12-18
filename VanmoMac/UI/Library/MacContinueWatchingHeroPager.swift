import Kingfisher
import SwiftUI
import VanmoCore

struct MacContinueWatchingHeroPager: View {
    @Environment(\.macTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let items: [MediaItem]
    let heroHeight: CGFloat
    let scrollOffset: CGFloat
    @ObservedObject var inlineController: MacHomeInlinePreviewController
    let resolveBackdropURL: (MediaItem) -> URL?
    let loadCachedBackdropURL: (MediaItem) async -> URL?
    let resolveLogoURL: (MediaItem) -> URL?
    let loadCachedLogoURL: (MediaItem) async -> URL?
    let onCurrentIndexChanged: (Int) -> Void
    let onDraggingChanged: (Bool) -> Void
    let onInspectDetail: (MediaItem) -> Void
    let onPromoteToFullScreen: (MediaItem) -> Void
    let onOpenAllHistory: () -> Void

    @State private var scrolledItemID: UUID?
    @State private var lastLeadingItemID: UUID?
    @State private var currentIndex: Int = 0
    @State private var isPagerHovered = false
    @State private var isActivelyDragging = false
    @State private var settleDragTask: Task<Void, Never>?

    private let pageCoordinateSpace = "macContinueWatchingPagerSpace"

    /// 下拉弹性拉伸背景（紧贴顶部），对齐 iOS `ContinueWatchingHeroPager`。
    private var pullDownStretch: CGFloat {
        guard !reduceMotion, scrollOffset > 0 else { return 0 }
        return scrollOffset
    }

    private var effectiveHeroHeight: CGFloat {
        heroHeight + pullDownStretch
    }

    var body: some View {
        GeometryReader { proxy in
            let pageWidth = max(proxy.size.width, 1)
            ZStack(alignment: .top) {
                horizontalScrollPager(pageWidth: pageWidth)
                    .frame(width: pageWidth, height: effectiveHeroHeight)
                    .offset(y: -pullDownStretch)

                if items.count > 1 {
                    desktopArrowControls
                        .frame(width: pageWidth, height: heroHeight)

                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        pagerIndicator
                            .padding(.bottom, 16)
                    }
                    .frame(width: pageWidth, height: heroHeight)
                }
            }
        }
        .frame(height: heroHeight)
        .frame(maxWidth: .infinity)
        .onHover { isPagerHovered = $0 }
        .onAppear { syncInitialScrolledItem() }
        .onDisappear {
            settleDragTask?.cancel()
            settleDragTask = nil
            if isActivelyDragging {
                isActivelyDragging = false
                onDraggingChanged(false)
            }
        }
        .onChange(of: items.map(\.id)) { _, _ in
            syncInitialScrolledItem()
        }
        .onChange(of: scrolledItemID) { _, newID in
            guard let newID, let idx = items.firstIndex(where: { $0.id == newID }) else { return }
            if currentIndex != idx {
                currentIndex = idx
                onCurrentIndexChanged(idx)
            }
        }
    }

    private func horizontalScrollPager(pageWidth: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(items) { item in
                    MacContinueWatchingHeroPage(
                        item: item,
                        backdropURL: resolveBackdropURL(item),
                        loadCachedBackdropURL: loadCachedBackdropURL,
                        logoURL: resolveLogoURL(item),
                        loadCachedLogoURL: loadCachedLogoURL,
                        width: pageWidth,
                        height: heroHeight,
                        effectiveHeight: effectiveHeroHeight,
                        scrollOffset: scrollOffset,
                        isActiveItem: inlineController.activeItemID == item.id,
                        inlineController: inlineController,
                        onInspectDetail: { onInspectDetail(item) },
                        onPromoteToFullScreen: { onPromoteToFullScreen(item) },
                        onOpenAllHistory: onOpenAllHistory
                    )
                    .id(item.id)
                }
            }
            .scrollTargetLayout()
            .onGeometryChange(for: CGFloat.self) { innerProxy in
                innerProxy.frame(in: .named(pageCoordinateSpace)).minX
            } action: { minX in
                handleScrollOffsetChange(minX: minX, pageWidth: pageWidth)
            }
        }
        .coordinateSpace(name: pageCoordinateSpace)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $scrolledItemID)
    }

    private var desktopArrowControls: some View {
        HStack {
            if currentIndex > 0 {
                pagerArrowButton(systemName: "chevron.left", label: L10n.tr("上一页")) {
                    stepPage(by: -1)
                }
            }

            Spacer(minLength: 0)

            if currentIndex < items.count - 1 {
                pagerArrowButton(systemName: "chevron.right", label: L10n.tr("下一页")) {
                    stepPage(by: 1)
                }
            }
        }
        .padding(.horizontal, 14)
        .opacity(isPagerHovered ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isPagerHovered)
    }

    private func pagerArrowButton(
        systemName: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .frame(width: 34, height: 34)
                .background(theme.surfaceGlass, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(theme.strokeGlass, lineWidth: 0.9)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var pagerIndicator: some View {
        HStack(spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isSelected = index == currentIndex
                Button {
                    selectPage(index: index, itemID: item.id)
                } label: {
                    Capsule()
                        .fill(
                            isSelected
                                ? theme.accentAmber
                                : theme.tertiaryText.opacity(theme.isDark ? 0.55 : 0.42)
                        )
                        .frame(width: isSelected ? 20 : 7, height: 6)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8),
                            value: currentIndex
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("第 %d 页，共 %d 页", index + 1, items.count))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(theme.surfaceGlass, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(theme.strokeGlass, lineWidth: 0.8)
        }
    }

    private func stepPage(by delta: Int) {
        let next = min(max(currentIndex + delta, 0), items.count - 1)
        guard next != currentIndex, items.indices.contains(next) else { return }
        selectPage(index: next, itemID: items[next].id)
    }

    private func selectPage(index: Int, itemID: UUID) {
        onDraggingChanged(true)
        if reduceMotion {
            scrolledItemID = itemID
        } else {
            withAnimation(.easeInOut(duration: 0.28)) {
                scrolledItemID = itemID
            }
        }
        currentIndex = index
        onCurrentIndexChanged(index)
        scheduleDragSettledCheck()
    }

    private func syncInitialScrolledItem() {
        guard !items.isEmpty else {
            lastLeadingItemID = nil
            scrolledItemID = nil
            currentIndex = 0
            return
        }
        let leadingID = items.first?.id
        if leadingID != lastLeadingItemID {
            lastLeadingItemID = leadingID
            currentIndex = 0
            scrolledItemID = leadingID
        } else if let scrolledItemID, let idx = items.firstIndex(where: { $0.id == scrolledItemID }) {
            currentIndex = idx
        } else {
            let clamped = min(currentIndex, items.count - 1)
            currentIndex = clamped
            scrolledItemID = items[clamped].id
        }
        onCurrentIndexChanged(currentIndex)
    }

    private func handleScrollOffsetChange(minX: CGFloat, pageWidth: CGFloat) {
        guard !items.isEmpty, pageWidth > 0 else { return }
        let expectedCurrentMinX = -CGFloat(currentIndex) * pageWidth
        if abs(minX - expectedCurrentMinX) > 6 {
            if !isActivelyDragging {
                isActivelyDragging = true
                onDraggingChanged(true)
            }
            scheduleDragSettledCheck()
        }
    }

    private func scheduleDragSettledCheck() {
        settleDragTask?.cancel()
        settleDragTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled else { return }
            if isActivelyDragging {
                isActivelyDragging = false
                onDraggingChanged(false)
            }
        }
    }
}

private struct MacContinueWatchingHeroPage: View {
    @Environment(\.macTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let item: MediaItem
    let backdropURL: URL?
    let loadCachedBackdropURL: (MediaItem) async -> URL?
    let logoURL: URL?
    let loadCachedLogoURL: (MediaItem) async -> URL?
    let width: CGFloat
    let height: CGFloat
    let effectiveHeight: CGFloat
    let scrollOffset: CGFloat
    let isActiveItem: Bool
    @ObservedObject var inlineController: MacHomeInlinePreviewController
    let onInspectDetail: () -> Void
    let onPromoteToFullScreen: () -> Void
    let onOpenAllHistory: () -> Void

    @State private var cachedBackdropURL: URL?
    @State private var cachedLogoURL: URL?

    private var effectiveLogoURL: URL? {
        logoURL ?? cachedLogoURL
    }

    /// 优先使用真横版 Backdrop 剧照，仅在本地视频等完全没有剧照时回退到非竖版封面。
    private var effectiveBackdropURL: URL? {
        if let url = backdropURL ?? cachedBackdropURL {
            return highResolutionBackdropURL(from: url)
        }
        if item.mediaType == .tvEpisode {
            if let episodeStill = item.posterURL, episodeStill != item.seriesPosterURL {
                return highResolutionBackdropURL(from: episodeStill)
            }
            return nil
        }
        return item.posterURL.map { highResolutionBackdropURL(from: $0) }
    }

    private var parallaxBackgroundOffsetY: CGFloat {
        guard !reduceMotion, scrollOffset < 0 else { return 0 }
        return -scrollOffset * 0.42
    }

    private var scrollFadeOpacity: Double {
        guard scrollOffset < 0 else { return 1.0 }
        return 1.0 - min(max(Double(-scrollOffset) / 320.0, 0), 0.72)
    }

    private var hasActiveInlinePlayer: Bool {
        isActiveItem && inlineController.activeViewModel != nil
    }

    private var showingInlineVideo: Bool {
        hasActiveInlinePlayer && inlineController.isVideoVisible
    }

    private var showingInlineControls: Bool {
        guard isActiveItem,
              inlineController.hasPreparedPlayback,
              inlineController.activeViewModel != nil else {
            return false
        }
        switch inlineController.playbackState {
        case .playing, .paused, .buffering:
            return true
        default:
            return false
        }
    }

    private var eyebrowText: String {
        if item.mediaType == .tvEpisode,
           let season = item.seasonNumber,
           let episode = item.episodeNumber {
            return "\(L10n.tr("继续观看")) · S\(String(format: "%02d", season)) E\(String(format: "%02d", episode))"
        }
        return L10n.tr("继续观看")
    }

    private var headlineTitle: String {
        if item.mediaType == .tvEpisode {
            return item.showTitle ?? item.title
        }
        return item.displayTitle
    }

    private var metadataLine: String {
        var parts: [String] = []
        if let year = item.year { parts.append("\(year)") }
        if let genre = item.genres.first, !genre.isEmpty { parts.append(genre) }
        let remaining = max(0, item.duration - item.lastPlaybackPosition)
        if item.duration > 0, remaining > 0 {
            parts.append(L10n.tr("还剩 %@", MacFormatters.formatDuration(remaining)))
        } else if item.duration > 0 {
            parts.append(MacFormatters.formatDuration(item.duration))
        }
        if let dr = item.dynamicRange, !dr.isEmpty, dr.caseInsensitiveCompare("sdr") != .orderedSame {
            parts.append(dr.uppercased())
        } else if let h = item.videoHeight, h >= 2000 {
            parts.append("4K")
        }
        return parts.joined(separator: "  ·  ")
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            backgroundArtworkLayer
                .offset(y: parallaxBackgroundOffsetY)
                .opacity(scrollFadeOpacity)

            if hasActiveInlinePlayer, let vm = inlineController.activeViewModel {
                inlineVideoSurface(viewModel: vm)
                    .offset(y: parallaxBackgroundOffsetY)
                    .opacity(showingInlineVideo ? scrollFadeOpacity : 0)
                    .allowsHitTesting(false)
            }

            scrimOverlays
                .allowsHitTesting(false)

            detailTapLayer

            topOverlayControls

            foregroundInfoAndActions
        }
        .frame(width: width, height: effectiveHeight)
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showingInlineControls)
        .task(id: item.id) {
            cachedBackdropURL = nil
            cachedLogoURL = nil
            let resolvedBackdrop: URL? = backdropURL == nil ? await loadCachedBackdropURL(item) : nil
            guard !Task.isCancelled else { return }
            let resolvedLogo: URL? = logoURL == nil ? await loadCachedLogoURL(item) : nil
            guard !Task.isCancelled else { return }
            cachedBackdropURL = resolvedBackdrop
            cachedLogoURL = resolvedLogo
        }
    }

    private var backgroundArtworkLayer: some View {
        ZStack {
            heroArtworkImage
                .frame(width: width, height: effectiveHeight)
                .clipped()

            if showingInlineVideo {
                heroArtworkImage
                    .frame(width: width, height: effectiveHeight)
                    .scaleEffect(1.12)
                    .blur(radius: 28)
                    .overlay(theme.appBackground.opacity(theme.isDark ? 0.42 : 0.36))
                    .clipped()
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showingInlineVideo)
    }

    @ViewBuilder
    private var heroArtworkImage: some View {
        if let artworkURL = effectiveBackdropURL {
            KFImage(artworkURL)
                .placeholder {
                    artworkPlaceholder
                }
                .loadTransition(.opacity, animation: (reduceMotion || artworkURL.isFileURL) ? nil : .linear(duration: 0.25))
                .resizable()
                .aspectRatio(contentMode: .fill)
                .opacity(theme.isDark ? 0.92 : 0.78)
        } else {
            artworkPlaceholder
        }
    }

    private var artworkPlaceholder: some View {
        ZStack {
            LinearGradient(
                colors: theme.isDark
                    ? [
                        Color(red: 28 / 255, green: 30 / 255, blue: 38 / 255),
                        Color(red: 14 / 255, green: 15 / 255, blue: 20 / 255),
                    ]
                    : [
                        Color(red: 0xEF / 255, green: 0xE9 / 255, blue: 0xDD / 255),
                        theme.appBackground,
                    ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            MacCatAmbientHalo()
        }
    }

    @ViewBuilder
    private func inlineVideoSurface(viewModel: MacPlayerViewModel) -> some View {
        Group {
            if let vplayer = viewModel.vplayerInstance {
                MacVPlayerView(
                    player: vplayer,
                    scaleMode: .fill,
                    renderRevision: viewModel.vplayerRenderRevision,
                    surfaceSyncRevision: viewModel.vplayerSurfaceSyncRevision,
                    isPictureInPictureActive: false
                )
            } else {
                MacAVPlayerView(
                    player: viewModel.player,
                    videoGravity: .resizeAspectFill,
                    configureRevision: viewModel.avPlayerSurfaceRevision,
                    pictureInPicture: nil,
                    allowsPictureInPicture: false
                )
            }
        }
        .frame(width: width, height: effectiveHeight)
        .clipped()
    }

    private var scrimOverlays: some View {
        let scrimBase = theme.appBackground
        return ZStack {
            // 表面横向可读性蒙层：随日/夜间主题自动切换为暖燕麦色 / 曜石黑，避免日间出现生硬黑块。
            LinearGradient(
                stops: [
                    .init(color: scrimBase.opacity(theme.isDark ? 0.88 : 0.78), location: 0.0),
                    .init(color: scrimBase.opacity(theme.isDark ? 0.50 : 0.44), location: 0.46),
                    .init(color: scrimBase.opacity(theme.isDark ? 0.08 : 0.04), location: 1.0),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )

            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        scrimBase.opacity(theme.isDark ? 0.42 : 0.34),
                        Color.clear,
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 84)

                Spacer()

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: scrimBase.opacity(theme.isDark ? 0.58 : 0.54), location: 0.42),
                        .init(color: scrimBase.opacity(theme.isDark ? 0.88 : 0.86), location: 0.78),
                        .init(color: scrimBase, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 220)
            }
        }
    }

    private var detailTapLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(perform: onInspectDetail)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(headlineTitle)
            .accessibilityHint(L10n.tr("打开详情页面"))
    }

    private var topOverlayControls: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)

            if showingInlineControls {
                inlineMuteButton
                inlineFullscreenButton
            }

            Button(action: onOpenAllHistory) {
                HStack(spacing: 4) {
                    Text(L10n.tr("全部历史记录"))
                    Text("›")
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(theme.surfaceGlass, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(theme.strokeGlass, lineWidth: 0.9)
                }
            }
            .buttonStyle(.plain)
            .help(L10n.tr("查看全部历史记录"))
        }
        .padding(.horizontal, MacDesignTokens.Layout.contentPadding)
        .padding(.top, 18)
        .frame(width: width, height: effectiveHeight, alignment: .topTrailing)
    }

    private var inlineMuteButton: some View {
        let isMuted = inlineController.isMuted
        return Button {
            inlineController.toggleMute()
        } label: {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isMuted ? theme.accentAmber : theme.primaryText)
                .frame(width: 32, height: 32)
                .background(isMuted ? theme.amberTintFill : theme.surfaceGlass, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(isMuted ? theme.strokeAmber : theme.strokeGlass, lineWidth: 0.9)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isMuted ? L10n.tr("取消静音") : L10n.tr("静音"))
        .help(isMuted ? L10n.tr("取消静音") : L10n.tr("静音"))
    }

    private var inlineFullscreenButton: some View {
        Button(action: onPromoteToFullScreen) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .frame(width: 32, height: 32)
                .background(theme.surfaceGlass, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(theme.strokeGlass, lineWidth: 0.9)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.tr("全屏播放"))
        .help(L10n.tr("全屏播放"))
    }

    private var foregroundInfoAndActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            eyebrowPill

            MediaTitleLogoView(
                title: headlineTitle,
                logoURL: effectiveLogoURL,
                titleFont: .system(size: 34, weight: .bold),
                titleColor: theme.primaryText,
                maxLogoHeight: 72,
                contentAlignment: .leading
            )
            .frame(maxWidth: min(560, width * 0.56), alignment: .leading)
            .shadow(color: theme.isDark ? .black.opacity(0.45) : .clear, radius: 8, y: 2)

            if !metadataLine.isEmpty {
                Text(metadataLine)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
            }

            Group {
                if showingInlineControls, let vm = inlineController.activeViewModel {
                    MacInlineLiveProgressTrack(viewModel: vm, timeline: vm.timeline)
                } else {
                    MacCatProgressTrack(
                        progress: item.playbackProgress,
                        trackColor: theme.progressTrack,
                        fillColor: theme.accentAmber,
                        height: 3.5,
                        showsPawThumb: true,
                        pawSize: 10
                    )
                }
            }
            .frame(maxWidth: min(400, width * 0.42))
            .allowsHitTesting(false)

            HStack(spacing: 10) {
                Button(action: onPromoteToFullScreen) {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(item.lastPlaybackPosition > 0 ? L10n.tr("继续播放") : L10n.tr("立即播放"))
                    }
                }
                .buttonStyle(MacCatAmberButtonStyle(height: 38, horizontalPadding: 18))

                Button(action: onInspectDetail) {
                    Text(L10n.tr("查看详情"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 16)
                        .frame(height: 38)
                        .background(theme.surfaceGlass, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(theme.strokeGlass, lineWidth: 0.9)
                        }
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, MacDesignTokens.Layout.contentPadding)
        .padding(.bottom, 44)
    }

    private var eyebrowPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(theme.accentAmber)
                .frame(width: 6, height: 6)

            Text(eyebrowText)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(theme.surfaceGlass, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(theme.strokeAmber, lineWidth: 0.8)
        }
    }

    private func highResolutionBackdropURL(from url: URL) -> URL {
        guard url.path.contains("/Items/"),
              (url.path.contains("/Images/Primary") || url.path.contains("/Images/Backdrop")),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        var queryItems = components.queryItems ?? []
        queryItems.removeAll { item in
            item.name.caseInsensitiveCompare("maxHeight") == .orderedSame ||
                item.name.caseInsensitiveCompare("maxWidth") == .orderedSame ||
                item.name.caseInsensitiveCompare("quality") == .orderedSame
        }
        queryItems.append(URLQueryItem(name: "maxWidth", value: "1920"))
        queryItems.append(URLQueryItem(name: "quality", value: "90"))
        components.queryItems = queryItems
        return components.url ?? url
    }
}

private struct MacInlineLiveProgressTrack: View {
    @Environment(\.macTheme) private var theme
    @ObservedObject var viewModel: MacPlayerViewModel
    @ObservedObject var timeline: MacPlayerTimelineState

    private var progress: Double {
        let dur = timeline.duration > 0 ? timeline.duration : viewModel.itemForPresentation.duration
        guard dur > 0 else { return 0 }
        let cur = timeline.currentTime > 0 ? timeline.currentTime : viewModel.itemForPresentation.lastPlaybackPosition
        return min(max(cur / dur, 0), 1)
    }

    var body: some View {
        MacCatProgressTrack(
            progress: progress,
            trackColor: theme.progressTrack,
            fillColor: theme.accentAmber,
            height: 3.5,
            showsPawThumb: true,
            pawSize: 10
        )
    }
}
