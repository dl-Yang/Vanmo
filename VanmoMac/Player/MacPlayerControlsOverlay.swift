import AppKit
import AVFoundation
import AVKit
import SwiftUI
import VanmoCore

struct MacPlayerControlsOverlay: View {
    @ObservedObject var viewModel: MacPlayerViewModel
    @ObservedObject var chromeController: MacPlayerChromeController
    let item: MediaItem?
    let title: String
    let showsLoadingChrome: Bool
    @Binding var activeDrawerTab: MacPlayerDrawerTab?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringTimeline = false
    @State private var isDraggingTimeline = false
    @State private var showChaptersPopover = false

    var body: some View {
        ZStack {
            if activeDrawerTab != nil || showChaptersPopover {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissFloatingPanels()
                    }
            }

            VStack(spacing: 0) {
                topFloatingHeader
                    .onHover { chromeController.setControlRegionHovered("header", hovered: $0) }
                    .padding(.horizontal, 24)
                    .padding(.top, 18)

                Spacer()

                VStack(alignment: .trailing, spacing: 10) {
                    MacPlayerSkipIntroButton(
                        viewModel: viewModel,
                        timeline: viewModel.timeline,
                        isSuppressedByScrub: isHoveringTimeline || isDraggingTimeline || showChaptersPopover
                    )
                    .onHover { chromeController.setControlRegionHovered("skipIntro", hovered: $0) }

                    bottomCinemaDeckContainer
                        .onHover { chromeController.setControlRegionHovered("deck", hovered: $0) }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
            }

            if activeDrawerTab != nil {
                VStack(alignment: .trailing, spacing: 0) {
                    MacPlayerTrackDrawer(viewModel: viewModel, activeTab: $activeDrawerTab)
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .onHover { chromeController.setControlRegionHovered("drawer", hovered: $0) }
                        .padding(.top, 68)
                        .padding(.trailing, 24)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
            }

            if showChaptersPopover {
                VStack(alignment: .trailing, spacing: 0) {
                    Spacer()
                    MacPlayerChaptersPopover(
                        viewModel: viewModel,
                        timeline: viewModel.timeline,
                        onDismiss: { showChaptersPopover = false }
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .onHover { chromeController.setControlRegionHovered("chapters", hovered: $0) }
                    .padding(.trailing, 24)
                    .padding(.bottom, 124)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
            }
        }
        .onChange(of: isHoveringTimeline) { _, hovering in
            chromeController.setHoveringTimeline(hovering)
        }
        .onChange(of: isDraggingTimeline) { _, dragging in
            chromeController.setDraggingTimeline(dragging)
        }
        .onChange(of: activeDrawerTab != nil || showChaptersPopover) { _, open in
            chromeController.setDrawerOrPopoverOpen(open)
        }
        .onChange(of: activeDrawerTab) { _, tab in
            if tab == nil {
                chromeController.setControlRegionHovered("drawer", hovered: false)
            }
        }
        .onChange(of: showChaptersPopover) { _, shown in
            if !shown {
                chromeController.setControlRegionHovered("chapters", hovered: false)
            }
        }
        .onChange(of: chromeController.controlsVisible) { _, visible in
            if !visible {
                isHoveringTimeline = false
                isDraggingTimeline = false
                viewModel.clearScrubPreview()
                activeDrawerTab = nil
                showChaptersPopover = false
            }
        }
        .onDisappear {
            isHoveringTimeline = false
            isDraggingTimeline = false
            activeDrawerTab = nil
            showChaptersPopover = false
            viewModel.clearScrubPreview()
            chromeController.clearTransientInteractions()
        }
    }

    private func dismissFloatingPanels() {
        if reduceMotion {
            activeDrawerTab = nil
            showChaptersPopover = false
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                activeDrawerTab = nil
                showChaptersPopover = false
            }
        }
    }

    // MARK: - Top Floating Glass Header

    private var topFloatingHeader: some View {
        HStack(spacing: 12) {
            // 左侧为交通灯留白
            Color.clear
                .frame(width: 60, height: 12)

            titleAndSpecPill

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if viewModel.canSelectEpisode {
                    headerDrawerPill(
                        title: L10n.tr("选集"),
                        isActive: activeDrawerTab == .episodes
                    ) {
                        toggleDrawer(.episodes)
                    }
                }

                headerDrawerPill(
                    title: viewModel.videoQuality.displayName,
                    isActive: activeDrawerTab == .quality
                ) {
                    toggleDrawer(.quality)
                }
                .help(L10n.tr("切换画质"))
                .accessibilityLabel("\(L10n.tr("画质")): \(viewModel.videoQuality.displayName)")

                headerDrawerPill(
                    title: L10n.tr("音频 / 字幕"),
                    isActive: activeDrawerTab == .audio || activeDrawerTab == .subtitles
                ) {
                    toggleDrawer(.subtitles)
                }
            }
        }
    }

    private var titleAndSpecPill: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(MacDesignTokens.Typography.playerTitle)
                .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                .lineLimit(1)

            if let episodeTag = currentEpisodeSubtitle {
                Text(episodeTag)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacDesignTokens.Cinema.amber)
                    .lineLimit(1)
            }

            if let spec = qualitySpecLabel {
                Text(spec)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(MacDesignTokens.Cinema.surfacePill, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 0.75)
                    }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(MacDesignTokens.Cinema.panelGlass, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 0.9)
        }
    }

    private func headerDrawerPill(
        title: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isActive {
                    MacPawDotIndicator(size: 10, useCinemaGlow: true)
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isActive ? MacDesignTokens.Cinema.amber : MacDesignTokens.Cinema.textIvory)
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(
                isActive ? MacDesignTokens.Cinema.amberTint : MacDesignTokens.Cinema.panelGlass,
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(isActive ? MacDesignTokens.Cinema.strokeAmber : MacDesignTokens.Cinema.strokeGlass, lineWidth: 0.9)
            }
        }
        .buttonStyle(.plain)
    }

    private func toggleDrawer(_ tab: MacPlayerDrawerTab) {
        let update = {
            showChaptersPopover = false
            if activeDrawerTab == tab || (tab == .subtitles && (activeDrawerTab == .audio || activeDrawerTab == .subtitles)) {
                activeDrawerTab = nil
            } else {
                activeDrawerTab = tab
            }
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(.easeInOut(duration: 0.18), update)
        }
    }

    private func toggleChaptersPopover() {
        let update = {
            activeDrawerTab = nil
            showChaptersPopover.toggle()
        }
        if reduceMotion {
            update()
        } else {
            withAnimation(.easeInOut(duration: 0.18), update)
        }
    }

    // MARK: - Bottom Liquid Glass Control Deck

    private var bottomCinemaDeckContainer: some View {
        VStack(spacing: 12) {
            if !viewModel.isLiveStream {
                MacPlayerScrubberTimelineView(
                    viewModel: viewModel,
                    chromeController: chromeController,
                    timeline: viewModel.timeline,
                    controlsVisible: chromeController.controlsVisible,
                    isHoveringTimeline: $isHoveringTimeline,
                    isDraggingTimeline: $isDraggingTimeline
                )
            }

            HStack {
                if viewModel.isLiveStream {
                    liveBadge
                } else {
                    MacPlayerTimeDisplayView(timeline: viewModel.timeline)
                }
                Spacer(minLength: 12)
                centerTransportCluster
                Spacer(minLength: 12)
                rightUtilityCluster
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: MacDesignTokens.Layout.playerControlPanelWidth)
        .frame(height: viewModel.isLiveStream ? 66 : MacDesignTokens.Layout.playerControlPanelHeight)
        .background(
            MacDesignTokens.Cinema.panelGlass,
            in: RoundedRectangle(cornerRadius: MacDesignTokens.Layout.playerControlPanelRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: MacDesignTokens.Layout.playerControlPanelRadius, style: .continuous)
                .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.7), radius: 22, y: 10)
    }

    private var liveBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
            Text("LIVE")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(MacDesignTokens.Cinema.textIvory)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.red.opacity(0.24), in: Capsule())
    }

    private var centerTransportCluster: some View {
        HStack(spacing: 16) {
            if viewModel.canSelectEpisode {
                Button {
                    Task { await viewModel.playPreviousEpisode() }
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!viewModel.canGoPreviousEpisode)
                .opacity(viewModel.canGoPreviousEpisode ? 1 : 0.35)
                .help(L10n.tr("上一集"))
                .accessibilityLabel(L10n.tr("上一集"))
            }

            if !viewModel.isLiveStream {
                Button {
                    viewModel.skip(by: -15)
                } label: {
                    Image("MacPlayerSkipBack15")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("后退 15 秒"))
                .accessibilityLabel(L10n.tr("后退 15 秒"))
            }

            Button(action: viewModel.togglePlayPause) {
                Group {
                    if showsLoadingChrome {
                        MacPlayerLoadingArc()
                    } else if viewModel.playbackState == .playing {
                        Image("MacPlayerPause")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                    }
                }
                .frame(width: 38, height: 38)
                .background(MacDesignTokens.Cinema.surfacePill, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 0.9)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                showsLoadingChrome
                    ? L10n.tr("正在加载")
                    : (viewModel.playbackState == .playing ? L10n.tr("暂停") : L10n.tr("播放"))
            )

            if !viewModel.isLiveStream {
                Button {
                    viewModel.skip(by: 15)
                } label: {
                    Image("MacPlayerSkipFwd15")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(L10n.tr("前进 15 秒"))
                .accessibilityLabel(L10n.tr("前进 15 秒"))
            }

            if viewModel.canSelectEpisode {
                Button {
                    Task { await viewModel.playNextEpisode() }
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!viewModel.canGoNextEpisode)
                .opacity(viewModel.canGoNextEpisode ? 1 : 0.35)
                .help(L10n.tr("下一集"))
                .accessibilityLabel(L10n.tr("下一集"))
            }
        }
    }

    private var rightUtilityCluster: some View {
        HStack(spacing: 12) {
            rateAndScaleMenu

            if !viewModel.isLiveStream {
                Button(action: toggleChaptersPopover) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(
                            showChaptersPopover
                                ? MacDesignTokens.Cinema.amber
                                : MacDesignTokens.Cinema.textIvory
                        )
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("章节与片头"))
                .accessibilityLabel(L10n.tr("章节与片头"))
            }

            volumeSliderGroup

            MacAirPlayRouteButton(
                player: viewModel.usesVPlayer ? nil : (viewModel.supportsVideoAirPlay ? viewModel.player : nil),
                onWillPresentRoutes: {
                    chromeController.setAirPlayRoutePickerOpen(true)
                    viewModel.notifyAirPlayRoutesOpeningIfNeeded()
                },
                onDidEndPresentingRoutes: {
                    chromeController.setAirPlayRoutePickerOpen(false)
                }
            )
            .frame(width: 24, height: 24)
            .help(L10n.tr("投屏"))
            .accessibilityLabel(L10n.tr("投屏"))

            if viewModel.isPictureInPictureSupported {
                Button(action: viewModel.togglePictureInPicture) {
                    Image(systemName: viewModel.isPictureInPictureActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(
                            viewModel.isPictureInPictureActive
                                ? MacDesignTokens.Cinema.amber
                                : MacDesignTokens.Cinema.textIvory
                        )
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!viewModel.canTogglePictureInPicture)
                .opacity(viewModel.canTogglePictureInPicture ? 1 : 0.42)
                .help(
                    viewModel.canTogglePictureInPicture
                        ? (viewModel.isPictureInPictureActive ? L10n.tr("退出画中画") : L10n.tr("进入画中画"))
                        : L10n.tr("画中画暂不可用")
                )
                .accessibilityLabel(
                    viewModel.isPictureInPictureActive ? L10n.tr("退出画中画") : L10n.tr("进入画中画")
                )
            }

            Button(action: viewModel.toggleFullScreen) {
                Image("MacPlayerFullscreen")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.tr("切换全屏"))
            .accessibilityLabel(L10n.tr("切换全屏"))
        }
    }

    private var rateAndScaleMenu: some View {
        Menu {
            Section(L10n.tr("倍速")) {
                ForEach(PlayerConfig.availableRates, id: \.self) { rate in
                    Button {
                        viewModel.setRate(rate)
                    } label: {
                        HStack {
                            Text(MacFormatters.playbackRate(rate))
                            if viewModel.config.playbackRate == rate {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Section(L10n.tr("画面比例")) {
                ForEach(VideoScaleMode.allCases, id: \.self) { mode in
                    Button {
                        viewModel.setScaleMode(mode)
                    } label: {
                        HStack {
                            Label(mode.displayName, systemImage: mode.icon)
                            if viewModel.config.scaleMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            Text(MacFormatters.playbackRate(viewModel.config.playbackRate))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MacDesignTokens.Cinema.textIvory)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(MacDesignTokens.Cinema.surfacePill, in: Capsule())
        .fixedSize()
    }

    private var volumeSliderGroup: some View {
        HStack(spacing: 7) {
            Button {
                viewModel.setVolume(viewModel.volume > 0.01 ? 0 : 0.7)
            } label: {
                Group {
                    if viewModel.volume > 0.01 {
                        Image("MacPlayerVolume")
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(MacDesignTokens.Cinema.textMuted)
                    }
                }
                .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewModel.volume > 0.01 ? L10n.tr("静音") : L10n.tr("取消静音"))

            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                let fillWidth = max(0, width * min(max(viewModel.volume, 0), 1))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(MacDesignTokens.Cinema.track)
                        .frame(height: 3)

                    Capsule()
                        .fill(MacDesignTokens.Cinema.amber)
                        .frame(width: fillWidth, height: 3)

                    Circle()
                        .fill(MacDesignTokens.Cinema.textIvory)
                        .frame(width: 8, height: 8)
                        .offset(x: min(max(fillWidth - 4, 0), max(0, width - 8)))
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            viewModel.setVolume(value.location.x / width)
                        }
                )
                .onHover { hovering in
                    chromeController.setWindowDragBlocked(hovering && chromeController.controlsVisible, region: "volume")
                }
                .onChange(of: chromeController.controlsVisible) { _, visible in
                    if !visible {
                        chromeController.setWindowDragBlocked(false, region: "volume")
                    }
                }
            }
            .frame(width: 72, height: 18)
        }
    }

    // MARK: - Metadata Helpers

    private var currentEpisodeSubtitle: String? {
        if let episodeId = viewModel.currentEpisodeID {
            for group in viewModel.episodeGroups {
                if let ep = group.episodes.first(where: { $0.id == episodeId }) {
                    return "\(ep.episodeCode) · \(ep.displayTitle)"
                }
            }
        }
        if let season = item?.seasonNumber, let ep = item?.episodeNumber {
            let code = String(format: "S%02d E%02d", season, ep)
            if let epTitle = item?.episodeTitle, !epTitle.isEmpty {
                return "\(code) · \(epTitle)"
            }
            return code
        }
        return nil
    }

    private var qualitySpecLabel: String? {
        if let dr = item?.dynamicRange?.uppercased(), !dr.isEmpty {
            if let h = item?.videoHeight, h >= 2000 {
                return "4K \(dr)"
            }
            return dr
        }
        if let h = item?.videoHeight {
            if h >= 2000 { return "4K" }
            if h >= 1000 { return "1080p" }
        }
        return nil
    }
}

// MARK: - Isolated Timeline Subviews

private struct MacPlayerScrubberTimelineView: View {
    let viewModel: MacPlayerViewModel
    @ObservedObject var chromeController: MacPlayerChromeController
    @ObservedObject var timeline: MacPlayerTimelineState
    let controlsVisible: Bool
    @Binding var isHoveringTimeline: Bool
    @Binding var isDraggingTimeline: Bool

    @State private var dragFraction: Double = 0
    @State private var pendingSeekFraction: Double?
    @State private var settleSeekTask: Task<Void, Never>?
    @GestureState private var isGestureActive = false

    private var playedFraction: Double {
        let raw = isDraggingTimeline ? dragFraction : (pendingSeekFraction ?? timeline.progress)
        return min(max(raw, 0), 1)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let thumbX = width * playedFraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MacDesignTokens.Cinema.track)
                    .frame(height: 3.5)

                Capsule()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: max(0, width * max(0, timeline.cacheEnd - timeline.cacheStart)), height: 3.5)
                    .offset(x: width * timeline.cacheStart)

                Capsule()
                    .fill(MacDesignTokens.Cinema.amber)
                    .frame(width: max(0, thumbX), height: 3.5)

                MacPawDotIndicator(size: 10, useCinemaGlow: true)
                    .offset(x: min(max(thumbX - 5, 0), max(0, width - 10)))
            }
            .frame(height: 14)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    guard controlsVisible, timeline.duration > 0 else { return }
                    isHoveringTimeline = true
                    chromeController.setWindowDragBlocked(true, region: "timeline")
                    if !isDraggingTimeline {
                        viewModel.updateScrub(to: location.x / width)
                    }
                case .ended:
                    isHoveringTimeline = false
                    chromeController.setWindowDragBlocked(false, region: "timeline")
                    if !isDraggingTimeline {
                        viewModel.clearScrubPreview()
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isGestureActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        guard controlsVisible, timeline.duration > 0 else { return }
                        settleSeekTask?.cancel()
                        pendingSeekFraction = nil
                        let fraction = min(max(value.location.x / width, 0), 1)
                        dragFraction = fraction
                        isDraggingTimeline = true
                        chromeController.setWindowDragBlocked(true, region: "timelineDrag")
                        viewModel.updateScrub(to: fraction)
                    }
                    .onEnded { value in
                        chromeController.setWindowDragBlocked(false, region: "timelineDrag")
                        guard timeline.duration > 0 else {
                            isDraggingTimeline = false
                            viewModel.clearScrubPreview()
                            return
                        }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        dragFraction = fraction
                        pendingSeekFraction = fraction
                        isDraggingTimeline = false
                        viewModel.commitScrub(to: fraction)
                        settleSeekTask?.cancel()
                        settleSeekTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(450))
                            guard !Task.isCancelled else { return }
                            pendingSeekFraction = nil
                        }
                    }
            )
            .overlay(alignment: .topLeading) {
                if let previewTime = timeline.scrubPreviewTime,
                   timeline.duration > 0,
                   (isHoveringTimeline || isDraggingTimeline) {
                    let previewFraction = min(max(previewTime / timeline.duration, 0), 1)
                    let previewX = width * previewFraction
                    let cardWidth: CGFloat = 164
                    let clampedX = min(max(previewX - cardWidth / 2, 0), max(0, width - cardWidth))
                    scrubPreviewCard(time: previewTime, image: timeline.scrubPreviewImage)
                        .offset(x: clampedX, y: -124)
                }
            }
        }
        .frame(height: 14)
        .onChange(of: isGestureActive) { _, active in
            guard !active, isDraggingTimeline else { return }
            isDraggingTimeline = false
            chromeController.setWindowDragBlocked(false, region: "timelineDrag")
            if !isHoveringTimeline {
                viewModel.clearScrubPreview()
            }
        }
        .onChange(of: timeline.progress) { _, newProgress in
            guard let pendingSeekFraction else { return }
            if abs(newProgress - pendingSeekFraction) < 0.01 {
                settleSeekTask?.cancel()
                settleSeekTask = nil
                self.pendingSeekFraction = nil
            }
        }
        .onChange(of: controlsVisible) { _, visible in
            if !visible {
                settleSeekTask?.cancel()
                settleSeekTask = nil
                pendingSeekFraction = nil
                isHoveringTimeline = false
                isDraggingTimeline = false
                chromeController.setWindowDragBlocked(false, region: "timeline")
                chromeController.setWindowDragBlocked(false, region: "timelineDrag")
                viewModel.clearScrubPreview()
            }
        }
        .onDisappear {
            settleSeekTask?.cancel()
            settleSeekTask = nil
            pendingSeekFraction = nil
            isHoveringTimeline = false
            isDraggingTimeline = false
            chromeController.setWindowDragBlocked(false, region: "timeline")
            chromeController.setWindowDragBlocked(false, region: "timelineDrag")
            viewModel.clearScrubPreview()
        }
    }

    private func scrubPreviewCard(time: TimeInterval, image: NSImage?) -> some View {
        ZStack(alignment: .top) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(MacDesignTokens.Cinema.panelGlass)

                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                }

                LinearGradient(
                    colors: [Color.clear, MacDesignTokens.catSilhouette.opacity(0.9)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 42)

                Text(MacFormatters.playerTimestamp(time))
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(MacDesignTokens.Cinema.amber)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 2.5)
                    .background(MacDesignTokens.Cinema.panelGlass, in: Capsule())
                    .padding(.bottom, 8)
            }
            .frame(width: 164, height: 92)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(MacDesignTokens.Cinema.strokeAmber, lineWidth: 1.15)
            }
            .shadow(color: .black.opacity(0.75), radius: 18, y: 8)
            .padding(.top, 22)

            Image("MacScrubPreviewCat")
                .resizable()
                .scaledToFit()
                .frame(width: 48, height: 30)
                .offset(y: -4)
        }
        .allowsHitTesting(false)
    }
}

private struct MacPlayerTimeDisplayView: View {
    @ObservedObject var timeline: MacPlayerTimelineState

    var body: some View {
        Text("\(MacFormatters.playerTimestamp(timeline.currentTime))  /  \(MacFormatters.playerTimestamp(timeline.duration))")
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(MacDesignTokens.Cinema.textMuted)
    }
}

private struct MacPlayerSkipIntroButton: View {
    @ObservedObject var viewModel: MacPlayerViewModel
    @ObservedObject var timeline: MacPlayerTimelineState
    let isSuppressedByScrub: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let introWindow = viewModel.introWindow,
           !viewModel.isLiveStream,
           !isSuppressedByScrub,
           introWindow.contains(timeline.currentTime) {
            Button {
                viewModel.skipIntro()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.amber)

                    Text(L10n.tr("跳过片头"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.amber)
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(MacDesignTokens.Cinema.amberTint, in: Capsule())
                .background(MacDesignTokens.Cinema.panelGlass, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(MacDesignTokens.Cinema.strokeAmber, lineWidth: 0.95)
                }
                .shadow(color: .black.opacity(0.55), radius: 14, y: 6)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("\(L10n.tr("跳过片头")) (S)")
            .accessibilityLabel(L10n.tr("跳过片头"))
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

private struct MacPlayerChaptersPopover: View {
    @ObservedObject var viewModel: MacPlayerViewModel
    @ObservedObject var timeline: MacPlayerTimelineState
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("章节与片头"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.textMuted)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("关闭"))
            }

            if viewModel.chapters.isEmpty {
                Text(L10n.tr("暂无章节"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MacDesignTokens.Cinema.textDim)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 5) {
                        ForEach(viewModel.chapters) { chapter in
                            let isCurrent = timeline.currentTime >= chapter.startTime.seconds
                                && timeline.currentTime < chapter.endTime.seconds
                            Button {
                                viewModel.seekToChapter(chapter)
                                onDismiss()
                            } label: {
                                HStack(spacing: 9) {
                                    if isCurrent {
                                        MacPawDotIndicator(size: 9, useCinemaGlow: true)
                                    } else {
                                        Color.clear.frame(width: 9, height: 9)
                                    }
                                    Text(chapter.title)
                                        .font(.system(size: 12, weight: isCurrent ? .semibold : .medium))
                                        .foregroundStyle(isCurrent ? MacDesignTokens.Cinema.textIvory : MacDesignTokens.Cinema.textMuted)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(chapter.displayTime)
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(isCurrent ? MacDesignTokens.Cinema.amber : MacDesignTokens.Cinema.textDim)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    isCurrent ? MacDesignTokens.Cinema.amberTint : MacDesignTokens.Cinema.surfaceRow,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .overlay {
                                    if isCurrent {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(MacDesignTokens.Cinema.strokeAmber, lineWidth: 0.8)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

            Rectangle()
                .fill(MacDesignTokens.Cinema.strokeGlass)
                .frame(height: 0.75)

            HStack(spacing: 8) {
                Button {
                    viewModel.markIntroEnd()
                    onDismiss()
                } label: {
                    Text(L10n.tr("将当前时间设为片头结束"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.amber)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(MacDesignTokens.Cinema.amberTint, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(MacDesignTokens.Cinema.strokeAmber, lineWidth: 0.8)
                        }
                }
                .buttonStyle(.plain)

                if viewModel.hasManualIntroMark {
                    Button {
                        viewModel.clearManualIntroEnd()
                        onDismiss()
                    } label: {
                        Text(L10n.tr("清除"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MacDesignTokens.Cinema.textMuted)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(MacDesignTokens.Cinema.surfacePill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("清除片头标记"))
                }
            }
        }
        .padding(14)
        .frame(width: 288)
        .background(
            MacDesignTokens.Cinema.drawerGlass,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.75), radius: 22, y: 12)
    }
}

struct MacPlayerNoticeBanner: View {
    let notice: MacPlayerNotice
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MacDesignTokens.Cinema.amber)

            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MacDesignTokens.Cinema.textIvory)
                if let message = notice.message, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(MacDesignTokens.Cinema.textMuted)
                }
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MacDesignTokens.Cinema.textMuted)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("关闭"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(MacDesignTokens.Cinema.drawerGlass, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 0.9)
        }
        .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
    }
}

private struct MacAirPlayRouteButton: NSViewRepresentable {
    let player: AVPlayer?
    let onWillPresentRoutes: () -> Void
    let onDidEndPresentingRoutes: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onWillPresentRoutes: onWillPresentRoutes,
            onDidEndPresentingRoutes: onDidEndPresentingRoutes
        )
    }

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.isRoutePickerButtonBordered = false
        let ivory = NSColor(red: 244 / 255, green: 239 / 255, blue: 230 / 255, alpha: 1)
        let amber = NSColor(red: 255 / 255, green: 181 / 255, blue: 71 / 255, alpha: 1)
        picker.setRoutePickerButtonColor(ivory, for: .normal)
        picker.setRoutePickerButtonColor(ivory, for: .normalHighlighted)
        picker.setRoutePickerButtonColor(amber, for: .active)
        picker.setRoutePickerButtonColor(amber, for: .activeHighlighted)
        picker.player = player
        picker.delegate = context.coordinator
        return picker
    }

    func updateNSView(_ picker: AVRoutePickerView, context: Context) {
        context.coordinator.onWillPresentRoutes = onWillPresentRoutes
        context.coordinator.onDidEndPresentingRoutes = onDidEndPresentingRoutes
        if picker.player !== player {
            picker.player = player
        }
    }

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onWillPresentRoutes: () -> Void
        var onDidEndPresentingRoutes: () -> Void

        init(
            onWillPresentRoutes: @escaping () -> Void,
            onDidEndPresentingRoutes: @escaping () -> Void
        ) {
            self.onWillPresentRoutes = onWillPresentRoutes
            self.onDidEndPresentingRoutes = onDidEndPresentingRoutes
        }

        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            onWillPresentRoutes()
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            onDidEndPresentingRoutes()
        }
    }
}

private struct MacPlayerLoadingArc: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
            let turns = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Circle()
                .trim(from: 0.08, to: 0.38)
                .stroke(MacDesignTokens.Cinema.amber, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .frame(width: 22, height: 22)
                .rotationEffect(.degrees(reduceMotion ? -90 : turns * 360 - 90))
        }
        .accessibilityLabel(L10n.tr("正在加载"))
    }
}
