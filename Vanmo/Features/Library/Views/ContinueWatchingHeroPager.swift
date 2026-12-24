import Kingfisher
import SwiftUI
import UIKit
import VanmoCore

struct ContinueWatchingHeroPager: View {
    let items: [MediaItem]
    let itemIDs: [UUID]
    let totalHistoryCount: Int
    let heroHeight: CGFloat
    let topSafeAreaInset: CGFloat
    // 不在此处使用 @ObservedObject，避免每帧滚动偏移重算整个 pager 与所有 ContinueWatchingHeroPage/KFImage。
    let scrollState: LibraryHeroScrollState
    @ObservedObject var inlineController: HomeInlinePreviewController
    let posterURLs: [UUID: URL]
    let logoURLs: [UUID: URL]
    let loadCachedLogoURL: (MediaItem) async -> URL?
    let onCurrentIndexChanged: (Int) -> Void
    let onDraggingChanged: (Bool) -> Void
    let onInspectDetail: (MediaItem) -> Void
    let onPromoteToFullScreen: (MediaItem) -> Void
    let onOpenAllHistory: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var scrolledItemID: UUID?
    @State private var lastLeadingItemID: UUID?
    @State private var currentIndex: Int = 0
    @State private var isActivelyDragging: Bool = false
    @State private var overscrollDistance: CGFloat = 0
    @State private var peakOverscroll: CGFloat = 0
    @State private var armedOpenAllHistory: Bool = false
    @State private var didTriggerAllHistory: Bool = false
    @State private var settleDragTask: Task<Void, Never>?

    private let elasticThreshold: CGFloat = 58
    private let pageCoordinateSpace = "continueWatchingPagerSpace"

    var body: some View {
        pagerContent
            .frame(height: heroHeight)
            .frame(maxWidth: .infinity)
            .onAppear { syncInitialScrolledItem() }
            .onDisappear {
                settleDragTask?.cancel()
                settleDragTask = nil
                if isActivelyDragging {
                    isActivelyDragging = false
                    onDraggingChanged(false)
                }
            }
            .onChange(of: itemIDs) { _, _ in syncInitialScrolledItem() }
            .onChange(of: scrolledItemID) { _, newID in
                guard let newID, let idx = items.firstIndex(where: { $0.id == newID }) else { return }
                if currentIndex != idx {
                    currentIndex = idx
                    onCurrentIndexChanged(idx)
                }
            }
    }

    private var pagerContent: some View {
        GeometryReader { proxy in
            let pageWidth = max(proxy.size.width, 1)
            ZStack(alignment: .top) {
                horizontalScrollPager(pageWidth: pageWidth)
                    .frame(height: heroHeight)

                if overscrollDistance > 10 {
                    elasticHistoryDrawer
                        .frame(height: heroHeight)
                }

                if items.count > 1 {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        pagerIndicator
                            .padding(.bottom, 12)
                    }
                    .frame(height: heroHeight)
                }
            }
        }
    }

    private func horizontalScrollPager(pageWidth: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // 最多 5 页固定宽高 Hero，使用 HStack 避免切回首页时触发 LazyStack measureEstimates。
            HStack(spacing: 0) {
                ForEach(items) { item in
                    ContinueWatchingHeroPage(
                        item: item,
                        posterURL: posterURLs[item.id] ?? item.portraitPosterURL,
                        logoURL: logoURLs[item.id] ?? item.logoURL,
                        loadCachedLogoURL: loadCachedLogoURL,
                        width: pageWidth,
                        height: heroHeight,
                        topSafeAreaInset: topSafeAreaInset,
                        scrollState: scrollState,
                        isActiveItem: inlineController.activeItemID == item.id,
                        inlineController: inlineController,
                        onInspectDetail: { onInspectDetail(item) },
                        onPromoteToFullScreen: { onPromoteToFullScreen(item) }
                    )
                    .id(item.id)
                }
            }
            .scrollTargetLayout()
            .background {
                ScrollViewPanObserver(
                    onScrollInteractionChanged: { _, active in
                        if active {
                            markDraggingStarted()
                        } else {
                            scheduleDragSettledCheck()
                        }
                    },
                    onPanEnded: {
                        handleDragEnded()
                    }
                )
            }
            .onGeometryChange(for: CGFloat.self) { innerProxy in
                innerProxy.frame(in: .named(pageCoordinateSpace)).minX
            } action: { minX in
                handleScrollOffsetChange(minX: minX, pageWidth: pageWidth)
            }
        }
        .coordinateSpace(name: pageCoordinateSpace)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $scrolledItemID)
        .scrollBounceBehavior(.always, axes: .horizontal)
        .scrollClipDisabled(true)
        .clipShape(HeroOverflowTopShape(extraTop: 300))
    }

    private func syncInitialScrolledItem() {
        didTriggerAllHistory = false
        armedOpenAllHistory = false
        overscrollDistance = 0
        peakOverscroll = 0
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

    private func markDraggingStarted() {
        if !isActivelyDragging {
            isActivelyDragging = true
            onDraggingChanged(true)
        }
        scheduleDragSettledCheck()
    }

    private func handleDragEnded() {
        if armedOpenAllHistory, !didTriggerAllHistory {
            triggerAllHistoryNavigation()
        }
        scheduleDragSettledCheck()
    }

    private func scheduleDragSettledCheck() {
        settleDragTask?.cancel()
        settleDragTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            if isActivelyDragging {
                isActivelyDragging = false
                onDraggingChanged(false)
            }
            overscrollDistance = 0
            peakOverscroll = 0
            armedOpenAllHistory = false
        }
    }

    private func handleScrollOffsetChange(minX: CGFloat, pageWidth: CGFloat) {
        guard !items.isEmpty, pageWidth > 0 else { return }

        // 任何横向偏移离开静止整数页超过 6pt 即视为正在滑动，立即打断内联播放。
        let expectedCurrentMinX = -CGFloat(currentIndex) * pageWidth
        if abs(minX - expectedCurrentMinX) > 6 {
            markDraggingStarted()
            scheduleDragSettledCheck()
        }

        let lastIndex = items.count - 1
        let lastPageMinX = -CGFloat(lastIndex) * pageWidth
        let extraPull = max(0, lastPageMinX - minX)

        if extraPull > 0.5 {
            overscrollDistance = extraPull
            if extraPull > peakOverscroll {
                peakOverscroll = extraPull
            }
            if extraPull >= elasticThreshold, !armedOpenAllHistory {
                armedOpenAllHistory = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else if armedOpenAllHistory,
                      !didTriggerAllHistory,
                      extraPull < peakOverscroll - 8,
                      extraPull > 8 {
                triggerAllHistoryNavigation()
            }
        } else {
            if overscrollDistance > 0 {
                overscrollDistance = 0
                peakOverscroll = 0
                armedOpenAllHistory = false
            }
        }
    }

    private func triggerAllHistoryNavigation() {
        guard !didTriggerAllHistory else { return }
        didTriggerAllHistory = true
        armedOpenAllHistory = false
        overscrollDistance = 0
        peakOverscroll = 0
        onOpenAllHistory()
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            didTriggerAllHistory = false
        }
    }

    private var elasticHistoryDrawer: some View {
        let progress = min(max((overscrollDistance - 10) / (elasticThreshold - 10), 0), 1)
        let isReady = armedOpenAllHistory
        return HStack {
            Spacer()
            VStack(spacing: 6) {
                Image(systemName: isReady ? "arrow.right.circle.fill" : "clock.arrow.circlepath")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isReady ? CatDesign.accentAmber : CatDesign.textIvory)

                Text(isReady ? L10n.tr("松手进入") : L10n.tr("全部历史记录"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isReady ? CatDesign.accentAmber : CatDesign.textIvory)

                if totalHistoryCount > 0 {
                    Text("\(totalHistoryCount)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(CatDesign.textMuted)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 18)
            .catLiquidGlass(
                in: RoundedRectangle(cornerRadius: 20, style: .continuous),
                tint: isReady ? CatDesign.accentAmber.opacity(0.18) : CatDesign.surfaceGlass,
                fallbackFill: CatDesign.surfaceGlassElevated,
                stroke: isReady ? CatDesign.accentAmber.opacity(0.65) : CatDesign.strokeGlass,
                strokeWidth: 1
            )
            .padding(.trailing, 14)
            .scaleEffect(0.88 + 0.12 * progress)
            .opacity(Double(progress))
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .allowsHitTesting(false)
    }

    private var pagerIndicator: some View {
        HStack(spacing: 6) {
            ForEach(0..<items.count, id: \.self) { index in
                let isSelected = index == currentIndex
                Capsule()
                    .fill(
                        isSelected
                            ? CatDesign.accentAmber
                            : (colorScheme == .dark ? Color.white.opacity(0.35) : CatDesign.textDim.opacity(0.55))
                    )
                    .frame(width: isSelected ? 18 : 6, height: 6)
                    .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8), value: currentIndex)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            colorScheme == .dark ? Color.black.opacity(0.24) : CatDesign.surfacePill,
            in: Capsule()
        )
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.tr("第 %d 页，共 %d 页", currentIndex + 1, items.count))
    }
}

private struct ContinueWatchingHeroPage: View {
    let item: MediaItem
    let posterURL: URL?
    let logoURL: URL?
    let loadCachedLogoURL: (MediaItem) async -> URL?
    let width: CGFloat
    let height: CGFloat
    let topSafeAreaInset: CGFloat
    let scrollState: LibraryHeroScrollState
    let isActiveItem: Bool
    @ObservedObject var inlineController: HomeInlinePreviewController
    let onInspectDetail: () -> Void
    let onPromoteToFullScreen: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var cachedLogoURL: URL?

    private var effectiveLogoURL: URL? {
        logoURL ?? cachedLogoURL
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
        if let genre = item.genres.first { parts.append(genre) }
        let remaining = max(0, item.duration - item.lastPlaybackPosition)
        if item.duration > 0, remaining > 0 {
            let label = remaining >= 60 ? remaining.shortDuration : remaining.formattedDuration
            parts.append(L10n.tr("还剩 %@", label))
        } else if item.duration > 0 {
            parts.append(item.duration >= 60 ? item.duration.shortDuration : item.duration.formattedDuration)
        }
        if let dr = item.dynamicRange, !dr.isEmpty, dr.caseInsensitiveCompare("sdr") != .orderedSame {
            parts.append(dr)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            backgroundArtworkLayer
                .modifier(
                    HeroBackgroundScrollModifier(
                        scrollState: scrollState,
                        baseHeight: height,
                        reduceMotion: reduceMotion
                    )
                )

            if hasActiveInlinePlayer, let vm = inlineController.activeViewModel {
                inlineVideoSurface(viewModel: vm)
                    .modifier(
                        HeroPullDownScaleModifier(
                            scrollState: scrollState,
                            baseHeight: height,
                            reduceMotion: reduceMotion
                        )
                    )
                    .opacity(showingInlineVideo ? 1 : 0)
                    .allowsHitTesting(false)
            }

            scrimOverlays
                .allowsHitTesting(false)

            detailTapLayer

            foregroundInfoAndControls

            if showingInlineControls {
                inlineOverlayControls
                    .transition(.opacity)
            }
        }
        .frame(width: width, height: height)
        .clipShape(HeroOverflowTopShape(extraTop: 300))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showingInlineControls)
        .task(id: item.id) {
            cachedLogoURL = nil
            if logoURL == nil {
                cachedLogoURL = await loadCachedLogoURL(item)
            }
        }
    }

    private var detailTapLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onInspectDetail()
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(headlineTitle)
            .accessibilityHint(L10n.tr("打开详情页面"))
    }

    private var foregroundInfoAndControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                eyebrowPill

                MediaTitleLogoView(
                    title: headlineTitle,
                    logoURL: effectiveLogoURL,
                    titleFont: .system(size: 26, weight: .bold),
                    titleColor: CatDesign.textIvory,
                    maxLogoHeight: 58,
                    contentAlignment: .leading
                )
                .shadow(color: colorScheme == .dark ? .black.opacity(0.45) : .clear, radius: 8, y: 2)

                if !metadataLine.isEmpty {
                    Text(metadataLine)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(CatDesign.textMuted)
                        .lineLimit(1)
                }
            }
            .allowsHitTesting(false)

            if showingInlineControls, let vm = inlineController.activeViewModel {
                InlineLiveReadOnlyProgressBar(
                    timeline: vm.timeline,
                    fallbackDuration: vm.itemForPresentation.duration,
                    fallbackPosition: vm.itemForPresentation.lastPlaybackPosition,
                    onPromoteToFullScreen: onPromoteToFullScreen
                )
            } else {
                InlineStaticReadOnlyProgressBar(progress: item.playbackProgress)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, CatDesign.horizontalMargin)
        .padding(.bottom, 32)
    }

    private var inlineOverlayControls: some View {
        // 左上静音 + 右上全屏（均位于「媒体库」大标题之下）
        HStack {
            inlineMuteButton
            Spacer(minLength: 0)
            inlineFullscreenButton
        }
        .padding(.horizontal, CatDesign.horizontalMargin)
        .modifier(
            HeroTopControlsPaddingModifier(
                scrollState: scrollState,
                topSafeAreaInset: topSafeAreaInset,
                reduceMotion: reduceMotion
            )
        )
        .frame(width: width, height: height, alignment: .top)
    }

    private var inlineMuteButton: some View {
        let isMuted = inlineController.isMuted
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            inlineController.toggleMute()
        } label: {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isMuted ? CatDesign.accentAmber : CatDesign.textIvory)
                .frame(width: 34, height: 34)
                .catLiquidGlass(
                    in: Circle(),
                    tint: isMuted
                        ? CatDesign.accentAmber.opacity(0.16)
                        : (colorScheme == .dark
                            ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255).opacity(0.32)
                            : Color.white.opacity(0.62)),
                    fallbackFill: colorScheme == .dark
                        ? CatDesign.Cinema.surfaceGlass
                        : Color.white.opacity(0.24),
                    stroke: isMuted ? CatDesign.strokeAmber : CatDesign.strokeGlass,
                    strokeWidth: 1
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isMuted ? L10n.tr("取消静音") : L10n.tr("静音"))
    }

    private var inlineFullscreenButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onPromoteToFullScreen()
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(CatDesign.textIvory)
                .frame(width: 34, height: 34)
                .catLiquidGlass(
                    in: Circle(),
                    tint: colorScheme == .dark
                        ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255).opacity(0.32)
                        : Color.white.opacity(0.62),
                    fallbackFill: colorScheme == .dark
                        ? CatDesign.Cinema.surfaceGlass
                        : Color.white.opacity(0.24),
                    stroke: CatDesign.strokeGlass,
                    strokeWidth: 1
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.tr("全屏播放"))
    }

    // MARK: - Artwork & Blur Backdrop

    @ViewBuilder
    private var backgroundArtworkLayer: some View {
        ZStack {
            portraitPosterArtwork
                .frame(width: width, height: height)
                .clipped()

            if showingInlineVideo {
                blurredPosterBackdrop
                    .frame(width: width, height: height)
                    .scaleEffect(1.14)
                    .overlay(Color.black.opacity(colorScheme == .dark ? 0.46 : 0.22))
                    .clipped()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showingInlineVideo)
    }

    @ViewBuilder
    private var portraitPosterArtwork: some View {
        if let posterURL {
            KFImage(posterURL)
                .setProcessor(DownsamplingImageProcessor(size: CGSize(width: max(width, 1), height: max(height, 1))))
                .scaleFactor(displayScale)
                .backgroundDecode()
                .placeholder {
                    portraitFallbackPlaceholder
                }
                .fade(duration: 0.25)
                .resizable()
                .scaledToFill()
        } else {
            portraitFallbackPlaceholder
        }
    }

    @ViewBuilder
    private var blurredPosterBackdrop: some View {
        if let posterURL {
            KFImage(posterURL)
                .setProcessor(
                    DownsamplingImageProcessor(size: CGSize(width: 120, height: 180))
                        |> BlurImageProcessor(blurRadius: 12)
                )
                .scaleFactor(1.0)
                .backgroundDecode()
                .placeholder {
                    Color.clear
                }
                .resizable()
                .scaledToFill()
        } else {
            Color.clear
        }
    }

    private var portraitFallbackPlaceholder: some View {
        ZStack {
            LinearGradient(
                colors: [
                    colorScheme == .dark
                        ? Color(red: 28 / 255, green: 30 / 255, blue: 38 / 255)
                        : Color(red: 0xEF / 255, green: 0xE9 / 255, blue: 0xDD / 255),
                    CatDesign.bgObsidian
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            CatAmberHalo(width: 220, height: 180, opacity: 0.26)
                .offset(y: -40)

            VStack(spacing: 12) {
                Image(systemName: item.mediaType.icon)
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(CatDesign.textIvory.opacity(0.32))
            }
            .offset(y: -46)
        }
    }

    @ViewBuilder
    private func inlineVideoSurface(viewModel: PlayerViewModel) -> some View {
        Group {
            if let avPlayer = viewModel.avPlayer {
                AVPlayerVideoLayer(
                    player: avPlayer,
                    scaleMode: .fill,
                    pictureInPicture: nil,
                    isTransparentBackground: true
                )
            } else if let vpEngine = viewModel.vplayerEngine {
                VPlayerVideoLayer(
                    player: vpEngine.player,
                    scaleMode: .fill,
                    renderRevision: viewModel.vplayerRenderRevision,
                    surfaceSyncRevision: viewModel.vplayerSurfaceSyncRevision,
                    isPictureInPictureActive: false,
                    isTransparentBackground: true
                )
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }

    // MARK: - Scrims & Metadata

    private var scrimOverlays: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [CatDesign.bgObsidian.opacity(0.58), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: max(124, topSafeAreaInset + 72))
            .modifier(
                HeroPullDownTopOffsetModifier(
                    scrollState: scrollState,
                    reduceMotion: reduceMotion
                )
            )

            Spacer()

            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: CatDesign.bgObsidian.opacity(0.62), location: 0.40),
                    .init(color: CatDesign.bgObsidian.opacity(0.84), location: 0.78),
                    .init(color: CatDesign.bgObsidian, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 264)
        }
    }

    private var eyebrowPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(CatDesign.accentAmber)
                .frame(width: 6, height: 6)

            Text(eyebrowText)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(CatDesign.textIvory)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            colorScheme == .dark
                ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255).opacity(0.62)
                : CatDesign.surfaceGlass,
            in: Capsule()
        )
        .overlay(Capsule().strokeBorder(CatDesign.strokeAmber, lineWidth: 0.75))
    }
}

private struct InlineProgressTrack: View {
    let progress: Double

    private var clampedProgress: Double {
        min(max(progress, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(CatDesign.progressTrack)
                    .frame(height: 3.5)

                if clampedProgress > 0 {
                    Capsule()
                        .fill(CatDesign.accentAmber)
                        .frame(width: max(4, geo.size.width * clampedProgress), height: 3.5)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 24)
    }
}

private struct InlineStaticReadOnlyProgressBar: View {
    let progress: Double

    var body: some View {
        InlineProgressTrack(progress: progress)
    }
}

private struct InlineLiveReadOnlyProgressBar: View {
    @ObservedObject var timeline: PlayerTimelineState
    let fallbackDuration: TimeInterval
    let fallbackPosition: TimeInterval
    let onPromoteToFullScreen: () -> Void

    private var progress: Double {
        let dur = timeline.duration > 0 ? timeline.duration : fallbackDuration
        guard dur > 0 else { return 0 }
        let cur = timeline.currentTime > 0 ? timeline.currentTime : fallbackPosition
        return min(max(cur / dur, 0), 1)
    }

    var body: some View {
        // 只读进度条：与起始状态位置完全一致，不支持卡片内拖动进度，点按或水平滑动直接无感进入全屏播放器
        InlineProgressTrack(progress: progress)
            .overlay {
                ReadOnlyProgressTouchBridge {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onPromoteToFullScreen()
                }
            }
            .accessibilityLabel(L10n.tr("播放进度"))
            .accessibilityHint(L10n.tr("点击或滑动进入全屏播放器"))
    }
}

private struct ReadOnlyProgressTouchBridge: UIViewRepresentable {
    let onTriggerFullscreen: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTriggerFullscreen: onTriggerFullscreen)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isExclusiveTouch = true

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTrigger))
        tap.cancelsTouchesInView = true
        tap.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = context.coordinator

        context.coordinator.tapRecognizer = tap
        context.coordinator.panRecognizer = pan

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTriggerFullscreen = onTriggerFullscreen
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTriggerFullscreen: () -> Void
        weak var tapRecognizer: UITapGestureRecognizer?
        weak var panRecognizer: UIPanGestureRecognizer?
        private var didTriggerForCurrentTouch = false

        init(onTriggerFullscreen: @escaping () -> Void) {
            self.onTriggerFullscreen = onTriggerFullscreen
        }

        private func fireOnce() {
            guard !didTriggerForCurrentTouch else { return }
            didTriggerForCurrentTouch = true
            onTriggerFullscreen()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                self?.didTriggerForCurrentTouch = false
            }
        }

        @objc func handleTrigger() {
            fireOnce()
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed:
                fireOnce()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === panRecognizer, let pan = panRecognizer {
                let velocity = pan.velocity(in: pan.view)
                // 仅水平滑动进度条时拦截触发全屏；垂直或极慢纵向触摸让位给首页 ScrollView 上下滚动
                if abs(velocity.x) > 0 || abs(velocity.y) > 0 {
                    return abs(velocity.x) > abs(velocity.y)
                }
                let translation = pan.translation(in: pan.view)
                return abs(translation.x) > abs(translation.y)
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 横向滑过进度条时优先触发全屏，避免外层 ScrollView 抢占并误停即将移交的内联引擎
            if gestureRecognizer === panRecognizer,
               otherGestureRecognizer is UIPanGestureRecognizer,
               otherGestureRecognizer.view is UIScrollView {
                return true
            }
            return false
        }
    }
}

/// 监听所属 `UIScrollView` 的底层平移手势与减速状态，只要触发任意方向滑动就立刻回调停播。
struct ScrollViewPanObserver: UIViewRepresentable {
    let onScrollInteractionChanged: (UUID, Bool) -> Void
    var onPanEnded: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onScrollInteractionChanged: onScrollInteractionChanged,
            onPanEnded: onPanEnded
        )
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onAttach = { [weak coordinator = context.coordinator] probe in
            coordinator?.attachIfNeeded(from: probe)
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.onScrollInteractionChanged = onScrollInteractionChanged
        context.coordinator.onPanEnded = onPanEnded
        if !context.coordinator.isAttached {
            context.coordinator.attachIfNeeded(from: uiView)
        }
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        var onAttach: ((ProbeView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onAttach?(self)
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onAttach?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        let observerID = UUID()
        var onScrollInteractionChanged: (UUID, Bool) -> Void
        var onPanEnded: (() -> Void)?
        private weak var attachedScrollView: UIScrollView?
        private weak var attachedPan: UIPanGestureRecognizer?
        private var settleTask: Task<Void, Never>?
        private var isActive = false

        var isAttached: Bool {
            attachedScrollView != nil && attachedPan != nil
        }

        init(
            onScrollInteractionChanged: @escaping (UUID, Bool) -> Void,
            onPanEnded: (() -> Void)?
        ) {
            self.onScrollInteractionChanged = onScrollInteractionChanged
            self.onPanEnded = onPanEnded
        }

        func attachIfNeeded(from view: UIView) {
            var cursor = view.superview
            var found: UIScrollView?
            while let current = cursor {
                if let scrollView = current as? UIScrollView {
                    found = scrollView
                    break
                }
                cursor = current.superview
            }
            guard let scrollView = found else { return }
            if attachedScrollView === scrollView, attachedPan === scrollView.panGestureRecognizer {
                return
            }
            detach()
            attachedScrollView = scrollView
            let pan = scrollView.panGestureRecognizer
            pan.addTarget(self, action: #selector(handlePan(_:)))
            attachedPan = pan
        }

        func detach() {
            settleTask?.cancel()
            settleTask = nil
            if let pan = attachedPan {
                pan.removeTarget(self, action: #selector(handlePan(_:)))
            }
            attachedPan = nil
            attachedScrollView = nil
            if isActive {
                isActive = false
                let id = observerID
                let callback = onScrollInteractionChanged
                Task { @MainActor in
                    callback(id, false)
                }
            }
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed:
                settleTask?.cancel()
                settleTask = nil
                if !isActive {
                    isActive = true
                    onScrollInteractionChanged(observerID, true)
                }
            case .ended, .cancelled, .failed:
                onPanEnded?()
                scheduleSettleCheck()
            default:
                break
            }
        }

        private func scheduleSettleCheck() {
            settleTask?.cancel()
            settleTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(90))
                    guard !Task.isCancelled else { return }
                    let sv = self.attachedScrollView
                    let stillMoving = sv?.isDragging == true
                        || sv?.isTracking == true
                        || sv?.isDecelerating == true
                    if !stillMoving {
                        if self.isActive {
                            self.isActive = false
                            self.onScrollInteractionChanged(self.observerID, false)
                        }
                        self.settleTask = nil
                        return
                    }
                }
            }
        }
    }
}

// MARK: - Isolated Scroll Transforms

/// 允许顶部下拉弹性拉伸溢出，同时严格裁切左右相邻页与底部边界。
private struct HeroOverflowTopShape: Shape {
    let extraTop: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - extraTop, width: rect.width, height: rect.height + extraTop))
    }
}

private func heroPullDownScale(offset: CGFloat, baseHeight: CGFloat, reduceMotion: Bool) -> CGFloat {
    guard !reduceMotion, offset > 0 else { return 1 }
    return (baseHeight + offset) / max(baseHeight, 1)
}

/// 独立订阅 `LibraryHeroScrollState`，避免滚动偏移每帧触发 `ContinueWatchingHeroPage` 与 `KFImage` 重建。
private struct HeroBackgroundScrollModifier: ViewModifier {
    @ObservedObject var scrollState: LibraryHeroScrollState
    let baseHeight: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let offset = scrollState.offset
        let scale = heroPullDownScale(offset: offset, baseHeight: baseHeight, reduceMotion: reduceMotion)
        let parallaxY: CGFloat = (!reduceMotion && offset < 0) ? -offset * 0.42 : 0
        let fadeOpacity: Double = offset < 0
            ? 1.0 - min(max(Double(-offset) / 320.0, 0), 0.72)
            : 1.0

        content
            .scaleEffect(scale, anchor: .bottom)
            .offset(y: parallaxY)
            .opacity(fadeOpacity)
    }
}

private struct HeroPullDownScaleModifier: ViewModifier {
    @ObservedObject var scrollState: LibraryHeroScrollState
    let baseHeight: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let scale = heroPullDownScale(offset: scrollState.offset, baseHeight: baseHeight, reduceMotion: reduceMotion)
        content
            .scaleEffect(scale, anchor: .bottom)
    }
}

private struct HeroPullDownTopOffsetModifier: ViewModifier {
    @ObservedObject var scrollState: LibraryHeroScrollState
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let offset = scrollState.offset
        let pullDownOffset: CGFloat = (!reduceMotion && offset > 0) ? -offset : 0
        content
            .offset(y: pullDownOffset)
    }
}

private struct HeroTopControlsPaddingModifier: ViewModifier {
    @ObservedObject var scrollState: LibraryHeroScrollState
    let topSafeAreaInset: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let headerTop = topSafeAreaInset > 0 ? topSafeAreaInset + 6 : 56
        let headerRowHeight: CGFloat = 40
        let offset = scrollState.offset
        let pullDownStretch: CGFloat = (!reduceMotion && offset > 0) ? offset : 0
        let heroScreenTopY = offset - pullDownStretch
        let upwardCompensation = heroScreenTopY < 0 ? -heroScreenTopY : 0
        content
            .padding(.top, headerTop + headerRowHeight + 12 + upwardCompensation)
    }
}

#Preview("Continue Watching Hero Pager") {
    let sample = MediaItem(
        title: "DUNE: PROPHECY",
        fileURL: URL(fileURLWithPath: "/tmp/sample.mp4"),
        mediaType: .tvEpisode,
        duration: 3600
    )
    sample.showTitle = "DUNE: PROPHECY"
    sample.seasonNumber = 1
    sample.episodeNumber = 3
    sample.year = 2024
    sample.lastPlaybackPosition = 1420

    return ContinueWatchingHeroPager(
        items: [sample],
        itemIDs: [sample.id],
        totalHistoryCount: 1,
        heroHeight: 540,
        topSafeAreaInset: 54,
        scrollState: LibraryHeroScrollState(),
        inlineController: HomeInlinePreviewController(),
        posterURLs: [:],
        logoURLs: [:],
        loadCachedLogoURL: { _ in nil },
        onCurrentIndexChanged: { _ in },
        onDraggingChanged: { _ in },
        onInspectDetail: { _ in },
        onPromoteToFullScreen: { _ in },
        onOpenAllHistory: {}
    )
    .background(CatDesign.bgObsidian)
    .preferredColorScheme(.dark)
}
