import SwiftUI
import AVFoundation
import AVKit
import SwiftData
import VanmoCore

private final class PlaybackStallTracker: ObservableObject {
    var lastAdvance = Date()
}

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel: PlayerViewModel
    @StateObject private var pictureInPicture = PlayerPictureInPictureController()
    @StateObject private var stallTracker = PlaybackStallTracker()
    @State private var activePopoverTab: PlayerPopoverTab?
    @State private var debugHoldLoading = false
    @State private var playbackStalled = false
    @State private var isClosingPlayer = false
    @State private var suppressEntranceAnimation = true
    private let isPromotedFromInline: Bool
    private let onClose: (() -> Void)?

    private var isPipActive: Bool {
        pictureInPicture.isActive || viewModel.isPictureInPictureActive
    }

    private var isPlaybackError: Bool {
        if case .error = viewModel.playbackState { return true }
        return false
    }

    init(item: MediaItem, onClose: (() -> Void)? = nil) {
        _viewModel = StateObject(wrappedValue: PlayerViewModel(item: item, mode: .fullScreen))
        self.isPromotedFromInline = false
        self.onClose = onClose
    }

    init(viewModel: PlayerViewModel, onClose: (() -> Void)? = nil) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.isPromotedFromInline = true
        self.onClose = onClose
    }

    var body: some View {
        playerSurface()
            .environment(\.colorScheme, .dark)
    }

    private func playerSurface() -> some View {
        ZStack {
            Color.black.ignoresSafeArea()

            videoLayer

            if let holdImage = viewModel.qualityHoldImage {
                QualityHoldFrame(image: holdImage, scaleMode: viewModel.config.scaleMode)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if !isPipActive {
                SubtitleOverlayView(
                    content: viewModel.currentSubtitleContent,
                    style: viewModel.subtitleStyle
                )
                .allowsHitTesting(false)
                .ignoresSafeArea()
            } else if !isPlaybackError {
                pictureInPicturePlaceholder
                    .allowsHitTesting(false)
            }

            if case .error(let message) = viewModel.playbackState {
                errorStateOverlay(message: message)
            }

            PlayerGestureOverlay(
                isLiveStream: viewModel.isLiveStream,
                isGestureEnabled: viewModel.notice == nil,
                allowsPlaybackGestures: !isPlaybackError,
                onSingleTap: {
                    if activePopoverTab != nil {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activePopoverTab = nil
                        }
                    } else {
                        viewModel.toggleControls()
                    }
                },
                onDoubleTap: {
                    if activePopoverTab != nil {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activePopoverTab = nil
                        }
                    } else {
                        viewModel.togglePlayPause()
                    }
                },
                onSeekChanged: { seconds in
                    viewModel.handleSeekGesture(seconds)
                },
                onSeekEnded: {
                    viewModel.commitSeekGesture()
                },
                onBrightnessChanged: { delta in
                    viewModel.handleBrightnessChange(delta)
                },
                onVolumeChanged: { delta in
                    viewModel.handleVolumeChange(delta)
                },
                onRateBoostChanged: { active in
                    viewModel.handleRateBoost(isActive: active)
                }
            )
            .ignoresSafeArea()

            if isPipActive, !isPlaybackError, activePopoverTab == nil, viewModel.notice == nil {
                pictureInPictureExitAction
            }

            if activePopoverTab != nil {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activePopoverTab = nil
                        }
                    }
            }

            if viewModel.controlsVisible {
                controlsOverlay()
            }

            feedbackOverlays
                .allowsHitTesting(false)

            if let notice = viewModel.notice {
                PlayerNoticeOverlay(notice: notice) {
                    viewModel.notice = nil
                }
                .zIndex(90)
            }

            if viewModel.isRateBoosting {
                rateBoostIndicator
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if showsLoadingChrome {
                ScreenEdgeLoadingLight()
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let tab = activePopoverTab, viewModel.controlsVisible {
                PlayerTracksPopover(
                    viewModel: viewModel,
                    selectedTab: Binding(
                        get: { tab },
                        set: { activePopoverTab = $0 }
                    ),
                    onClosePopover: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activePopoverTab = nil
                        }
                    },
                    onOpenSubtitleTools: { viewModel.showSubtitleSelector = true },
                    onOpenChapters: { viewModel.showChapterList = true },
                    onOpenEpisodes: { viewModel.showEpisodeSelector = true }
                )
                .padding(.top, 62)
                .padding(.trailing, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
            }
        }
        .statusBarHidden(true)
        .transaction { transaction in
            if suppressEntranceAnimation {
                transaction.disablesAnimations = true
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                suppressEntranceAnimation = false
            }
#if DEBUG
            if ProcessInfo.processInfo.environment["VANMO_DEBUG_HOLD_LOADING"] == "1" {
                debugHoldLoading = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    debugHoldLoading = false
                }
            }
#endif
        }
        .task {
            if isPromotedFromInline {
                await viewModel.onFullScreenPromotedAppear(modelContext: modelContext)
            } else {
                await viewModel.onAppear(modelContext: modelContext)
            }
        }
#if DEBUG
        .task { await runDebugPlayerScriptIfNeeded() }
#endif
        .onDisappear {
            let keepPlaybackActive = !isClosingPlayer
                && (
                    pictureInPicture.isActive
                    || viewModel.isPictureInPictureActive
                    || scenePhase == .background
                )
#if DEBUG
            let phaseName: String
            switch scenePhase {
            case .active: phaseName = "active"
            case .inactive: phaseName = "inactive"
            case .background: phaseName = "background"
            @unknown default: phaseName = "unknown"
            }
            VanmoLogger.player.info(
                "[Debug][PiP] playerDisappear scenePhase=\(phaseName, privacy: .public) keepPlayback=\(keepPlaybackActive, privacy: .public) closing=\(isClosingPlayer, privacy: .public)"
            )
#endif
            viewModel.onDisappear(keepingPlaybackActive: keepPlaybackActive)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            viewModel.handleScenePhase(phase)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            viewModel.handleMemoryWarning()
        }
        .sheet(isPresented: $viewModel.showAudioSelector) {
            AudioTrackSelectorView(viewModel: viewModel)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $viewModel.showSubtitleSelector) {
            SubtitleSelectorView(viewModel: viewModel)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $viewModel.showChapterList) {
            ChapterListView(viewModel: viewModel)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $viewModel.showEpisodeSelector) {
            EpisodeSelectorView(viewModel: viewModel)
                .presentationDetents([.medium, .large])
        }
        .onReceive(viewModel.timeline.$currentTime) { _ in
            stallTracker.lastAdvance = Date()
            if playbackStalled {
                playbackStalled = false
            }
        }
        .onChange(of: viewModel.playbackState) { _, state in
            stallTracker.lastAdvance = Date()
            if state != .playing, playbackStalled {
                playbackStalled = false
            }
        }
        .onReceive(viewModel.timeline.$seekPreviewActive) { active in
            if !active {
                stallTracker.lastAdvance = Date()
                if playbackStalled {
                    playbackStalled = false
                }
            }
        }
        .task(id: viewModel.playbackState) {
            guard viewModel.playbackState == .playing else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard viewModel.playbackState == .playing else { return }
                if Date().timeIntervalSince(stallTracker.lastAdvance) > 1.2, !playbackStalled {
                    playbackStalled = true
                }
            }
        }
        .onChange(of: viewModel.controlsVisible) { _, visible in
            if !visible {
                activePopoverTab = nil
            }
        }
        .onChange(of: activePopoverTab) { _, tab in
            viewModel.isPopoverPresented = (tab != nil)
        }
    }

    private func errorStateOverlay(message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(CatDesign.glowAmber)
            Text(L10n.tr("无法播放"))
                .font(.headline)
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(CatDesign.Cinema.textMuted)
        }
        .foregroundStyle(CatDesign.Cinema.textIvory)
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .background(CatDesign.Cinema.surfaceGlass, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(CatDesign.Cinema.strokeGlass, lineWidth: 1)
        )
    }

    // MARK: - Video Layer

    @ViewBuilder
    private var videoLayer: some View {
        if let player = viewModel.avPlayer {
            AVPlayerVideoLayer(
                player: player,
                scaleMode: viewModel.config.scaleMode,
                pictureInPicture: pictureInPicture
            )
                .ignoresSafeArea()
        } else if let vpEngine = viewModel.vplayerEngine {
            VPlayerVideoLayer(
                player: vpEngine.player,
                scaleMode: viewModel.config.scaleMode,
                renderRevision: viewModel.vplayerRenderRevision,
                surfaceSyncRevision: viewModel.vplayerSurfaceSyncRevision,
                isPictureInPictureActive: isPipActive
            )
                .ignoresSafeArea()
        }
    }

    private var pictureInPicturePlaceholder: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 12) {
                Image("CatLGPip")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 30)
                    .foregroundStyle(CatDesign.glowAmber)

                Text(L10n.tr("正在画中画中播放"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(CatDesign.Cinema.textIvory)
            }
            .offset(y: -20)
        }
    }

    private var pictureInPictureExitAction: some View {
        Button {
            if viewModel.avPlayer != nil {
                pictureInPicture.toggle()
            } else {
                viewModel.toggleVPlayerPictureInPicture()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "pip.exit")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CatDesign.glowAmber)

                Text(L10n.tr("退出画中画"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(CatDesign.Cinema.textIvory)
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
            .catLiquidGlass(
                in: Capsule(),
                tint: amberGlassTint,
                fallbackFill: CatDesign.Cinema.surfaceGlassElevated,
                stroke: amberGlassStroke,
                strokeWidth: 1
            )
            .contentShape(Capsule())
        }
        .buttonStyle(PlayerControlButtonStyle())
        .offset(y: 30)
        .accessibilityLabel(L10n.tr("退出画中画"))
    }

    // MARK: - Controls Overlay

    private var showsLoadingChrome: Bool {
        if debugHoldLoading { return true }
        switch viewModel.playbackState {
        case .playing:
            // The engine can report playing before its first frame is visible.
            // Keep the loading chrome until a frame is actually rendered so a
            // black startup never shows the pause pill.
            return !viewModel.hasRenderedFrame || playbackStalled
        case .paused:
            // An interactive scrub pauses the engine so the old picture is the
            // preview. If the scrub started during playback, show loading until
            // the target seek lands and playback resumes; an ordinary pause or
            // audio interruption keeps the play control.
            return viewModel.isScrubSeekInFlight
        default:
            return true
        }
    }

    private func controlsOverlay() -> some View {
        ZStack {
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color(red: 9 / 255, green: 10 / 255, blue: 12 / 255).opacity(0.45), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 64)

                Spacer()

                LinearGradient(
                    colors: [.clear, Color(red: 9 / 255, green: 10 / 255, blue: 12 / 255).opacity(0.60)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 98)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar

                Spacer(minLength: 0)

                bottomFloatingDeck
            }
            .padding(.horizontal, 12)
            .padding(.top, 14)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    // MARK: - Top Floating Liquid Glass Capsules (`732:1543`)

    private var cinemaGlassTint: Color {
        Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255).opacity(0.21)
    }

    private var cinemaGlassStroke: Color {
        Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.40)
    }

    private var amberGlassTint: Color {
        CatDesign.glowAmber.opacity(0.149)
    }

    private var amberGlassStroke: Color {
        CatDesign.glowAmber.opacity(0.60)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            topLeftTitlePill

            Spacer(minLength: 8)

            topRightActionGroup
        }
        .frame(height: 40)
    }

    private var topLeftTitlePill: some View {
        HStack(spacing: 8) {
            Button(action: closePlayer) {
                Image("CatLGBack")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(CatDesign.Cinema.textIvory)
                    .frame(width: 30, height: 30)
                    .background(CatDesign.Cinema.surfacePill, in: Circle())
                    .overlay(Circle().strokeBorder(cinemaGlassStroke, lineWidth: 0.75))
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(L10n.tr("关闭"))

            HStack(spacing: 8) {
                Text(viewModel.playerDisplayTitle)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(CatDesign.Cinema.textIvory)
                    .lineLimit(1)

                if let epBadge = viewModel.playerEpisodeBadge {
                    Text(epBadge)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CatDesign.glowAmber)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }

            if let techBadge = viewModel.playerTechnicalBadge {
                Text(techBadge)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(CatDesign.Cinema.textIvory)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.08),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.18),
                            lineWidth: 0.75
                        )
                    )
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .padding(.leading, 2)
        .padding(.trailing, 12)
        .frame(height: 40)
        .catLiquidGlass(
            in: Capsule(),
            tint: cinemaGlassTint,
            fallbackFill: CatDesign.Cinema.surfaceGlass,
            stroke: cinemaGlassStroke,
            strokeWidth: 1
        )
    }

    private var topRightActionGroup: some View {
        HStack(spacing: 8) {
            if pictureInPicture.isSupported && viewModel.canShowPictureInPictureButton {
                Button {
                    if viewModel.avPlayer != nil {
                        pictureInPicture.toggle()
                    } else {
                        viewModel.toggleVPlayerPictureInPicture()
                    }
                } label: {
                    Group {
                        if isPipActive {
                            Image(systemName: "pip.exit")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(CatDesign.glowAmber)
                        } else {
                            Image("CatLGPip")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 16, height: 16)
                        }
                    }
                    .frame(width: 40, height: 40)
                    .catLiquidGlass(
                        in: Circle(),
                        tint: isPipActive ? amberGlassTint : cinemaGlassTint,
                        fallbackFill: CatDesign.Cinema.surfaceGlass,
                        stroke: isPipActive ? amberGlassStroke : cinemaGlassStroke,
                        strokeWidth: 1
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(PlayerControlButtonStyle())
                .accessibilityLabel(isPipActive ? L10n.tr("退出画中画") : L10n.tr("进入画中画"))
            }

            AirPlayRouteButton()
                .frame(width: 40, height: 40)
                .catLiquidGlass(
                    in: Circle(),
                    tint: cinemaGlassTint,
                    fallbackFill: CatDesign.Cinema.surfaceGlass,
                    stroke: cinemaGlassStroke,
                    strokeWidth: 1
                )
                .contentShape(Circle())
                .accessibilityLabel(L10n.tr("投屏"))

            let isTracksActive = activePopoverTab != nil
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activePopoverTab = isTracksActive ? nil : .subtitles
                }
            } label: {
                Image("CatLGCatSliders")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .padding(.leading, 13)
                    .padding(.trailing, 14)
                    .frame(minWidth: 45)
                    .frame(height: 40)
                    .catLiquidGlass(
                        in: Capsule(),
                        tint: isTracksActive ? amberGlassTint : cinemaGlassTint,
                        fallbackFill: isTracksActive ? CatDesign.Cinema.surfaceGlassElevated : CatDesign.Cinema.surfaceGlass,
                        stroke: isTracksActive ? amberGlassStroke : cinemaGlassStroke,
                        strokeWidth: 1
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(L10n.tr("轨道设置"))
        }
    }

#if DEBUG
    private func runDebugPlayerScriptIfNeeded() async {
        guard let script = ProcessInfo.processInfo.environment["VANMO_DEBUG_PLAYER_SCRIPT"] else { return }
        let steps = script.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        while viewModel.playbackState != .playing || viewModel.duration <= 0 {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        for step in steps {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            let time = Int(viewModel.currentTime)
            VanmoLogger.player.info("[Debug][PlayerScript] step=\(step, privacy: .public) timeSec=\(time, privacy: .public)")
            if step == "pause" || step == "resume" {
                viewModel.togglePlayPause()
            } else if step == "close" {
                closePlayer()
                return
            } else if step.hasPrefix("seek:"), let progress = Double(step.dropFirst(5)) {
                viewModel.seek(to: viewModel.duration * min(max(progress, 0), 1))
            } else if step.hasPrefix("wait:"), let seconds = Double(step.dropFirst(5)) {
                try? await Task.sleep(for: .seconds(seconds))
            } else if step.hasPrefix("subtitle:") {
                let value = step.dropFirst("subtitle:".count)
                if value == "off" {
                    viewModel.selectSubtitleTrack(nil)
                } else if let index = Int(value) {
                    viewModel.selectSubtitleTrack(index)
                }
            } else if step == "log" {
                VanmoLogger.subtitle.info("[Debug][PlayerScript] subtitleTracks=\(viewModel.subtitleTracks.count, privacy: .public) subtitleActive=\(viewModel.currentSubtitleContent != nil, privacy: .public)")
            }
        }
    }
#endif

    private func closePlayer() {
        guard !isClosingPlayer else { return }
        isClosingPlayer = true
        pictureInPicture.prepareForDismissal()
        viewModel.closePlayback()
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    // MARK: - Bottom Split Liquid Glass Controls (`732:1571`)

    @ViewBuilder
    private var bottomFloatingDeck: some View {
        if viewModel.isLiveStream {
            HStack {
                liveBadge
                Spacer()
            }
        } else {
            VStack(spacing: 7) {
                PlayerProgressBarHost(
                    viewModel: viewModel,
                    timeline: viewModel.timeline
                )

                controlsRow
            }
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 8) {
            leftTransportIsland

            Spacer(minLength: 8)

            quickActionPills
        }
    }

    private var leftTransportIsland: some View {
        HStack(spacing: 12) {
            PlayerTimeDisplayView(timeline: viewModel.timeline)

            Rectangle()
                .fill(Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.16))
                .frame(width: 1, height: 16)

            transportButtons
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 44)
        .catLiquidGlass(
            in: Capsule(),
            tint: cinemaGlassTint,
            fallbackFill: CatDesign.Cinema.surfaceGlass,
            stroke: cinemaGlassStroke,
            strokeWidth: 1
        )
    }

    private var transportButtons: some View {
        HStack(spacing: 4) {
            Button { viewModel.skipBackward() } label: {
                Image("CatLGSkipBack15")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .frame(width: 34, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(L10n.tr("快退"))

            Button { viewModel.togglePlayPause() } label: {
                Group {
                    if showsLoadingChrome {
                        ProgressView()
                            .controlSize(.small)
                            .tint(CatDesign.glowAmber)
                    } else if viewModel.playbackState == .playing {
                        Image("CatPlayerPause")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(CatDesign.Cinema.textIvory)
                    }
                }
                .frame(width: 30, height: 30)
                .background(
                    Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.14),
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(
                        Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.25),
                        lineWidth: 0.75
                    )
                )
                .frame(width: 38, height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(
                showsLoadingChrome
                    ? L10n.tr("正在加载")
                    : (viewModel.playbackState == .playing ? L10n.tr("暂停") : L10n.tr("播放"))
            )

            Button { viewModel.skipForward() } label: {
                Image("CatLGSkipForward15")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .frame(width: 34, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(L10n.tr("快进"))

            Button {
                if viewModel.nextPlayableEpisode != nil {
                    Task { await viewModel.playNextEpisode() }
                } else if viewModel.canSelectEpisode {
                    viewModel.showEpisodeSelector = true
                }
            } label: {
                Image("CatNextEpisode")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .opacity(viewModel.canSelectEpisode ? 1 : 0.35)
                    .frame(width: 34, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .disabled(!viewModel.canSelectEpisode)
            .accessibilityLabel(L10n.tr("下一集"))
        }
    }

    private var quickActionPills: some View {
        HStack(spacing: 8) {
            PlayerSkipIntroButton(
                viewModel: viewModel,
                timeline: viewModel.timeline,
                amberGlassTint: amberGlassTint,
                amberGlassStroke: amberGlassStroke
            )

            let isSpeedActive = activePopoverTab == .speed
            Button {
                togglePopoverTab(.speed)
            } label: {
                Text(String(format: "%.2gx", viewModel.config.playbackRate))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isSpeedActive ? CatDesign.glowAmber : CatDesign.Cinema.textIvory)
                    .padding(.horizontal, 13)
                    .frame(minWidth: 44)
                    .frame(height: 44)
                    .catLiquidGlass(
                        in: Capsule(),
                        tint: isSpeedActive ? amberGlassTint : cinemaGlassTint,
                        fallbackFill: isSpeedActive ? CatDesign.Cinema.surfaceGlassElevated : CatDesign.Cinema.surfaceGlass,
                        stroke: isSpeedActive ? amberGlassStroke : cinemaGlassStroke,
                        strokeWidth: 1
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(L10n.tr("倍速"))
        }
    }

    private func togglePopoverTab(_ tab: PlayerPopoverTab) {
        withAnimation(.easeInOut(duration: 0.18)) {
            activePopoverTab = activePopoverTab == tab ? nil : tab
        }
    }

    private var liveBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
            Text("LIVE")
                .font(.caption.bold())
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.red.opacity(0.25), in: Capsule())
    }

    // MARK: - Feedback Overlays

    private var feedbackOverlays: some View {
        ZStack {
            if let brightness = viewModel.brightnessOverlay {
                VerticalGestureHUD(
                    assetIcon: "CatLGBrightnessHud",
                    systemIcon: nil,
                    value: Double(brightness),
                    label: "\(Int((brightness * 100).rounded()))%"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.leading, 12)
            }

            if let volume = viewModel.volumeOverlay {
                VerticalGestureHUD(
                    assetIcon: nil,
                    systemIcon: volume > 0 ? "speaker.wave.2.fill" : "speaker.slash.fill",
                    value: Double(volume),
                    label: "\(Int((volume * 100).rounded()))%"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, 12)
            }

            if let seekDelta = viewModel.seekOverlay {
                let isForward = seekDelta >= 0
                VStack(spacing: 4) {
                    Image(systemName: isForward ? "goforward" : "gobackward")
                        .font(.title2)
                        .foregroundStyle(CatDesign.glowAmber)
                    Text("\(isForward ? "+" : "")\(Int(seekDelta))s")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CatDesign.Cinema.textIvory)
                }
                .padding(16)
                .catLiquidGlass(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: cinemaGlassTint,
                    fallbackFill: CatDesign.Cinema.surfaceGlassElevated,
                    stroke: cinemaGlassStroke,
                    strokeWidth: 1
                )
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.brightnessOverlay)
        .animation(.easeInOut(duration: 0.2), value: viewModel.volumeOverlay)
        .animation(.easeInOut(duration: 0.2), value: viewModel.seekOverlay)
    }

    private var rateBoostIndicator: some View {
        HStack(spacing: 6) {
            Image(systemName: "forward.fill")
                .font(.subheadline)
                .foregroundStyle(CatDesign.glowAmber)
            Text(L10n.tr("%@x 倍速播放中", String(format: "%.1f", PlayerConfig.maximumRate)))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(CatDesign.Cinema.textIvory)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .catLiquidGlass(
            in: Capsule(),
            tint: cinemaGlassTint,
            fallbackFill: CatDesign.Cinema.surfaceGlassElevated,
            stroke: amberGlassStroke,
            strokeWidth: 1
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 44)
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.2), value: viewModel.isRateBoosting)
    }
}

private struct PlayerNoticeOverlay: View {
    let notice: PlayerNotice
    let dismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                Text(notice.title)
                    .font(.headline)

                Text(notice.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button(L10n.tr("知道了"), action: dismiss)
                    .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

// MARK: - Supporting Views

struct VerticalGestureHUD: View {
    let assetIcon: String?
    let systemIcon: String?
    let value: Double
    let label: String

    private var clampedValue: CGFloat {
        CGFloat(min(max(value, 0), 1))
    }

    var body: some View {
        VStack(spacing: 10) {
            Group {
                if let assetIcon {
                    Image(assetIcon)
                        .resizable()
                        .scaledToFit()
                } else if let systemIcon {
                    Image(systemName: systemIcon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CatDesign.glowAmber)
                }
            }
            .frame(width: 16, height: 16)

            ZStack(alignment: .bottom) {
                Capsule()
                    .fill(Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.18))
                    .frame(width: 6, height: 92)

                Capsule()
                    .fill(CatDesign.glowAmber)
                    .frame(width: 6, height: max(4, 92 * clampedValue))
            }

            Text(label)
                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(CatDesign.Cinema.textIvory)
                .lineLimit(1)
        }
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(width: 42)
        .catLiquidGlass(
            in: Capsule(),
            tint: Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255).opacity(0.21),
            fallbackFill: CatDesign.Cinema.surfaceGlassElevated,
            stroke: Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.40),
            strokeWidth: 1
        )
    }
}

// MARK: - AVPlayer Video Layer (AVFoundation Engine)

struct AVPlayerVideoLayer: UIViewRepresentable {
    let player: AVPlayer
    let scaleMode: VideoScaleMode
    var pictureInPicture: PlayerPictureInPictureController? = nil
    var isTransparentBackground: Bool = false

    func makeUIView(context: Context) -> PlayerUIView {
        PlayerUIView()
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.backgroundColor = isTransparentBackground ? .clear : .black
        uiView.isOpaque = !isTransparentBackground
        uiView.playerLayer.player = player
        uiView.playerLayer.videoGravity = scaleMode.avLayerVideoGravity
        pictureInPicture?.configure(with: uiView.playerLayer)
    }
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
        backgroundColor = .black
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class PlayerPictureInPictureController: NSObject, ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false

    private var controller: AVPictureInPictureController?
    private var observedLayer: AVPlayerLayer?

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func configure(with playerLayer: AVPlayerLayer) {
        guard isSupported else { return }
        guard observedLayer !== playerLayer else {
            refreshPossibleState()
            return
        }

        observedLayer = playerLayer
        controller = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(playerLayer: playerLayer)
        )
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        refreshPossibleState()
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        } else if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
        }
        refreshPossibleState()
    }

    func prepareForDismissal() {
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if controller?.isPictureInPictureActive == true {
            controller?.stopPictureInPicture()
        }
        isActive = false
    }

    /// `configure` 在 `updateUIView` 里调用。值没变也赋值会在视图更新中发布变化，引发反复重绘。
    private func refreshPossibleState() {
        let possible = controller?.isPictureInPicturePossible == true
        let active = controller?.isPictureInPictureActive == true
        if isPossible != possible {
            isPossible = possible
        }
        if isActive != active {
            isActive = active
        }
    }
}

extension PlayerPictureInPictureController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isActive = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        refreshPossibleState()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        VanmoLogger.player.error("[PiP] Failed to start: \(error.localizedDescription)")
        refreshPossibleState()
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isActive = false
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        refreshPossibleState()
    }
}

// MARK: - Quality Hold Frame

/// Lays out like the video layers: full-screen bounds, centered, same gravity.
private struct QualityHoldFrame: View {
    let image: UIImage
    let scaleMode: VideoScaleMode

    var body: some View {
        GeometryReader { proxy in
            frameImage
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
    }

    @ViewBuilder
    private var frameImage: some View {
        switch scaleMode {
        case .fit:
            Image(uiImage: image).resizable().scaledToFit()
        case .fill:
            Image(uiImage: image).resizable().scaledToFill()
        case .stretch:
            Image(uiImage: image).resizable()
        }
    }
}

extension VideoScaleMode {
    var avLayerVideoGravity: AVLayerVideoGravity {
        switch self {
        case .fit:
            return .resizeAspect
        case .fill:
            return .resizeAspectFill
        case .stretch:
            return .resize
        }
    }
}

// MARK: - Episode Selector View

struct EpisodeSelectorView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if viewModel.episodeGroups.count > 1 {
                    seasonPicker
                }

                List {
                    ForEach(viewModel.selectedSeasonEpisodes) { episode in
                        Button {
                            Task {
                                await viewModel.playEpisode(episode)
                                dismiss()
                            }
                        } label: {
                            episodeRow(episode)
                        }
                        .tint(.primary)
                    }
                }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(CatDesign.bgObsidian)
        }
        .padding(.top, 12)
        .background(CatDesign.bgObsidian)
        .navigationTitle(L10n.tr("选集"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(L10n.tr("完成")) { dismiss() }
                    .foregroundStyle(CatDesign.accentAmber)
            }
        }
        }
    }

    private var seasonPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.episodeGroups) { group in
                    Button {
                        withAnimation(.spring(response: 0.3)) {
                            viewModel.selectedEpisodeSeason = group.seasonNumber
                        }
                    } label: {
                        Text(LocalizedFormat.seasonLabel(group.seasonNumber))
                            .font(.subheadline)
                            .fontWeight(isSelectedSeason(group.seasonNumber) ? .semibold : .regular)
                            .foregroundStyle(isSelectedSeason(group.seasonNumber) ? Color.vanmoPrimary : .secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                isSelectedSeason(group.seasonNumber)
                                    ? Color.vanmoPrimary.opacity(0.16)
                                    : Color.vanmoSurface,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
        .scrollClipDisabled()
    }

    private func episodeRow(_ episode: PlayerEpisode) -> some View {
        HStack(spacing: 12) {
            VStack(spacing: 2) {
                Text(LocalizedFormat.compactEpisodeCode(episode.episodeNumber))
                    .font(.caption)
                    .fontWeight(.bold)
                Text(LocalizedFormat.compactSeasonCode(episode.seasonNumber))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(isCurrentEpisode(episode) ? Color.vanmoPrimary : .primary)
            .frame(width: 48, height: 48)
            .background(
                (isCurrentEpisode(episode) ? Color.vanmoPrimary.opacity(0.14) : Color.vanmoSurface),
                in: RoundedRectangle(cornerRadius: 12)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(episode.displayTitle)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text(episode.episodeCode)
                    if episode.duration > 0 {
                        Text(episode.duration.shortDuration)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if isCurrentEpisode(episode) {
                Image(systemName: "play.fill")
                    .font(.caption)
                    .foregroundStyle(Color.vanmoPrimary)
            }
        }
        .contentShape(Rectangle())
    }

    private func isSelectedSeason(_ season: Int) -> Bool {
        (viewModel.selectedEpisodeSeason ?? viewModel.episodeGroups.first?.seasonNumber) == season
    }

    private func isCurrentEpisode(_ episode: PlayerEpisode) -> Bool {
        viewModel.currentEpisodeID == episode.id
    }
}

// MARK: - Chapter List View

struct ChapterListView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @ObservedObject private var timeline: PlayerTimelineState
    @Environment(\.dismiss) private var dismiss

    init(viewModel: PlayerViewModel) {
        self.viewModel = viewModel
        _timeline = ObservedObject(wrappedValue: viewModel.timeline)
    }

    var body: some View {
        NavigationStack {
            List {
                if viewModel.chapters.isEmpty {
                    Text(L10n.tr("暂无章节"))
                        .foregroundStyle(.secondary)
                }
                ForEach(viewModel.chapters) { chapter in
                    Button {
                        viewModel.seekToChapter(chapter)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chapter.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Text(chapter.displayTime)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isCurrentChapter(chapter) {
                                Image(systemName: "play.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.vanmoPrimary)
                            }
                        }
                    }
                    .tint(.primary)
                }

                Button {
                    viewModel.markIntroEnd()
                    dismiss()
                } label: {
                    Text(L10n.tr("将当前时间设为片头结束"))
                        .foregroundStyle(CatDesign.accentAmber)
                }
            }
            .scrollContentBackground(.hidden)
            .background(CatDesign.bgObsidian)
            .navigationTitle(L10n.tr("章节与片头"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.tr("完成")) { dismiss() }
                        .foregroundStyle(CatDesign.accentAmber)
                }
            }
        }
    }

    private func isCurrentChapter(_ chapter: Chapter) -> Bool {
        let current = timeline.currentTime
        return current >= chapter.startTime.seconds && current < chapter.endTime.seconds
    }
}

// MARK: - Isolated Timeline Subviews & Gesture Overlay

private struct PlayerControlButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.75 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct PlayerProgressBarHost: View {
    @ObservedObject var viewModel: PlayerViewModel
    @ObservedObject var timeline: PlayerTimelineState

    var body: some View {
        PlayerProgressBar(
            progress: timeline.progress,
            cacheStart: timeline.cacheStart,
            cacheEnd: timeline.cacheEnd,
            isSeeking: $viewModel.isSeeking,
            onScrub: { fraction in
                viewModel.updateScrubTarget(fraction)
            },
            onSeek: { fraction in
                viewModel.commitScrub(toFraction: fraction)
            }
        )
    }
}

private struct PlayerTimeDisplayView: View {
    @ObservedObject var timeline: PlayerTimelineState

    var body: some View {
        Text("\(timeline.displayTime.formattedDuration) / \(timeline.duration.formattedDuration)")
            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            .foregroundStyle(Color(red: 244 / 255, green: 239 / 255, blue: 230 / 255).opacity(0.80))
            .lineLimit(1)
    }
}

private struct PlayerSkipIntroButton: View {
    @ObservedObject var viewModel: PlayerViewModel
    @ObservedObject var timeline: PlayerTimelineState
    let amberGlassTint: Color
    let amberGlassStroke: Color

    var body: some View {
        if let introWindow = viewModel.introWindow,
           !viewModel.isLiveStream,
           introWindow.contains(timeline.displayTime) {
            Button {
                viewModel.skipIntro()
            } label: {
                HStack(spacing: 6) {
                    Image("CatLeapingEar")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 18, height: 14)

                    Text(L10n.tr("跳过片头"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(CatDesign.glowAmber)
                }
                .padding(.leading, 13)
                .padding(.trailing, 14)
                .frame(height: 44)
                .catLiquidGlass(
                    in: Capsule(),
                    tint: amberGlassTint,
                    fallbackFill: CatDesign.glowAmber.opacity(0.15),
                    stroke: amberGlassStroke,
                    strokeWidth: 1
                )
                .contentShape(Capsule())
            }
            .buttonStyle(PlayerControlButtonStyle())
            .accessibilityLabel(L10n.tr("跳过片头"))
        }
    }
}

private struct PlayerGestureOverlay: UIViewRepresentable {
    let isLiveStream: Bool
    let isGestureEnabled: Bool
    let allowsPlaybackGestures: Bool
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onSeekChanged: (TimeInterval) -> Void
    let onSeekEnded: () -> Void
    let onBrightnessChanged: (Float) -> Void
    let onVolumeChanged: (Float) -> Void
    let onRateBoostChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isLiveStream: isLiveStream,
            isGestureEnabled: isGestureEnabled,
            allowsPlaybackGestures: allowsPlaybackGestures,
            onSingleTap: onSingleTap,
            onDoubleTap: onDoubleTap,
            onSeekChanged: onSeekChanged,
            onSeekEnded: onSeekEnded,
            onBrightnessChanged: onBrightnessChanged,
            onVolumeChanged: onVolumeChanged,
            onRateBoostChanged: onRateBoostChanged
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = false
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.update(
            isLiveStream: isLiveStream,
            isGestureEnabled: isGestureEnabled,
            allowsPlaybackGestures: allowsPlaybackGestures,
            onSingleTap: onSingleTap,
            onDoubleTap: onDoubleTap,
            onSeekChanged: onSeekChanged,
            onSeekEnded: onSeekEnded,
            onBrightnessChanged: onBrightnessChanged,
            onVolumeChanged: onVolumeChanged,
            onRateBoostChanged: onRateBoostChanged
        )
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.cancelActiveGesturesIfNeeded()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private enum PanAxis {
            case horizontal
            case vertical
        }

        private var isLiveStream: Bool
        private var isGestureEnabled: Bool
        private var allowsPlaybackGestures: Bool
        private var onSingleTap: () -> Void
        private var onDoubleTap: () -> Void
        private var onSeekChanged: (TimeInterval) -> Void
        private var onSeekEnded: () -> Void
        private var onBrightnessChanged: (Float) -> Void
        private var onVolumeChanged: (Float) -> Void
        private var onRateBoostChanged: (Bool) -> Void

        private var singleTapRecognizer: UITapGestureRecognizer?
        private var doubleTapRecognizer: UITapGestureRecognizer?
        private var panRecognizer: UIPanGestureRecognizer?
        private var longPressRecognizer: UILongPressGestureRecognizer?

        private var panAxis: PanAxis?
        private var panStartLocation: CGPoint = .zero
        private var lastVerticalTranslation: CGFloat = 0
        private var didStartHorizontalSeek = false
        private var isRateBoostActive = false

        init(
            isLiveStream: Bool,
            isGestureEnabled: Bool,
            allowsPlaybackGestures: Bool,
            onSingleTap: @escaping () -> Void,
            onDoubleTap: @escaping () -> Void,
            onSeekChanged: @escaping (TimeInterval) -> Void,
            onSeekEnded: @escaping () -> Void,
            onBrightnessChanged: @escaping (Float) -> Void,
            onVolumeChanged: @escaping (Float) -> Void,
            onRateBoostChanged: @escaping (Bool) -> Void
        ) {
            self.isLiveStream = isLiveStream
            self.isGestureEnabled = isGestureEnabled
            self.allowsPlaybackGestures = allowsPlaybackGestures
            self.onSingleTap = onSingleTap
            self.onDoubleTap = onDoubleTap
            self.onSeekChanged = onSeekChanged
            self.onSeekEnded = onSeekEnded
            self.onBrightnessChanged = onBrightnessChanged
            self.onVolumeChanged = onVolumeChanged
            self.onRateBoostChanged = onRateBoostChanged
        }

        func install(on view: UIView) {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.cancelsTouchesInView = false
            doubleTap.delegate = self

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.cancelsTouchesInView = false
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = self

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delegate = self

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.38
            longPress.cancelsTouchesInView = false
            longPress.delegate = self

            view.addGestureRecognizer(doubleTap)
            view.addGestureRecognizer(singleTap)
            view.addGestureRecognizer(pan)
            view.addGestureRecognizer(longPress)

            doubleTapRecognizer = doubleTap
            singleTapRecognizer = singleTap
            panRecognizer = pan
            longPressRecognizer = longPress
        }

        func update(
            isLiveStream: Bool,
            isGestureEnabled: Bool,
            allowsPlaybackGestures: Bool,
            onSingleTap: @escaping () -> Void,
            onDoubleTap: @escaping () -> Void,
            onSeekChanged: @escaping (TimeInterval) -> Void,
            onSeekEnded: @escaping () -> Void,
            onBrightnessChanged: @escaping (Float) -> Void,
            onVolumeChanged: @escaping (Float) -> Void,
            onRateBoostChanged: @escaping (Bool) -> Void
        ) {
            self.isLiveStream = isLiveStream
            self.isGestureEnabled = isGestureEnabled
            self.allowsPlaybackGestures = allowsPlaybackGestures
            self.onSingleTap = onSingleTap
            self.onDoubleTap = onDoubleTap
            self.onSeekChanged = onSeekChanged
            self.onSeekEnded = onSeekEnded
            self.onBrightnessChanged = onBrightnessChanged
            self.onVolumeChanged = onVolumeChanged
            self.onRateBoostChanged = onRateBoostChanged
            if !isGestureEnabled || !allowsPlaybackGestures {
                cancelActiveGesturesIfNeeded()
            }
        }

        func cancelActiveGesturesIfNeeded() {
            if isRateBoostActive {
                isRateBoostActive = false
                onRateBoostChanged(false)
            }
            if didStartHorizontalSeek {
                didStartHorizontalSeek = false
                onSeekEnded()
            }
            panAxis = nil
            lastVerticalTranslation = 0
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isGestureEnabled else { return false }
            if !allowsPlaybackGestures &&
                (gestureRecognizer === panRecognizer ||
                 gestureRecognizer === longPressRecognizer ||
                 gestureRecognizer === doubleTapRecognizer) {
                return false
            }
            if gestureRecognizer === panRecognizer,
               let lpState = longPressRecognizer?.state,
               lpState == .began || lpState == .changed {
                return false
            }
            if gestureRecognizer === longPressRecognizer,
               let panState = panRecognizer?.state,
               panState == .began || panState == .changed {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, isGestureEnabled else { return }
            onSingleTap()
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, isGestureEnabled else { return }
            onDoubleTap()
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            switch recognizer.state {
            case .began:
                panStartLocation = recognizer.location(in: view)
                panAxis = nil
                lastVerticalTranslation = 0
                didStartHorizontalSeek = false
            case .changed:
                let translation = recognizer.translation(in: view)
                if panAxis == nil {
                    guard abs(translation.x) >= 4 || abs(translation.y) >= 4 else { return }
                    panAxis = abs(translation.x) >= abs(translation.y) ? .horizontal : .vertical
                    lastVerticalTranslation = translation.y
                }
                switch panAxis {
                case .horizontal:
                    guard !isLiveStream else { return }
                    didStartHorizontalSeek = true
                    let seconds = Double(translation.x / view.bounds.width) * 120
                    onSeekChanged(seconds)
                case .vertical:
                    let incremental = translation.y - lastVerticalTranslation
                    lastVerticalTranslation = translation.y
                    let delta = -Float(incremental / view.bounds.height)
                    if panStartLocation.x < view.bounds.width / 2 {
                        onBrightnessChanged(delta)
                    } else {
                        onVolumeChanged(delta)
                    }
                case .none:
                    break
                }
            case .ended, .cancelled, .failed:
                if didStartHorizontalSeek {
                    didStartHorizontalSeek = false
                    onSeekEnded()
                }
                panAxis = nil
                lastVerticalTranslation = 0
            default:
                break
            }
        }

        @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard !isRateBoostActive else { return }
                isRateBoostActive = true
                onRateBoostChanged(true)
            case .ended, .cancelled, .failed:
                guard isRateBoostActive else { return }
                isRateBoostActive = false
                onRateBoostChanged(false)
            default:
                break
            }
        }
    }
}

private struct ItemEdgeLoadingLight: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate = Date()

    var cornerRadius: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
            let phase = reduceMotion ? 0 : Self.phase(since: startDate, at: timeline.date)
            EdgeLoadingGlowStroke(
                phase: phase,
                topCornerRadius: cornerRadius,
                bottomCornerRadius: cornerRadius
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func phase(since start: Date, at date: Date) -> CGFloat {
        let period: TimeInterval = 1.25
        let elapsed = max(0, date.timeIntervalSince(start))
        return CGFloat(elapsed.truncatingRemainder(dividingBy: period) / period)
    }
}

private struct ScreenEdgeLoadingLight: View {
    var body: some View {
        ItemEdgeLoadingLight(cornerRadius: Self.cornerRadius)
            .ignoresSafeArea()
    }

    private static var cornerRadius: CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad ? 18 : 55
    }
}

private struct EdgeLoadingGlowStroke: View {
    var phase: CGFloat
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat

    private static let coreWidth: CGFloat = 1.0
    private static let inset: CGFloat = coreWidth / 2 + 2.5
    private static let whitePeakLocation: CGFloat = 0.32
    private static let initialAngleOffsetRadians: Double = (225.0 - Double(whitePeakLocation) * 360.0) * .pi / 180.0

    private struct StrokeLayer {
        let style: StrokeStyle
        let gradient: Gradient
        let blur: CGFloat

        init(lineWidth: CGFloat, opacity: Double, blur: CGFloat) {
            self.style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            self.gradient = EdgeLoadingGlowStroke.makeGradient(opacity: opacity)
            self.blur = blur
        }
    }

    /// Outermost first, so each brighter layer draws over the narrower bloom beneath it.
    private static let strokeLayers: [StrokeLayer] = [
        StrokeLayer(lineWidth: 4.2, opacity: 0.24, blur: 2.0),
        StrokeLayer(lineWidth: 2.0, opacity: 0.48, blur: 0),
        StrokeLayer(lineWidth: coreWidth, opacity: 1.0, blur: 0)
    ]

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: Self.inset, dy: Self.inset)
            guard rect.width > 4, rect.height > 4 else { return }
            let maxRadius = min(rect.width, rect.height) / 2
            let topR = min(max(0, topCornerRadius - Self.inset), maxRadius)
            let botR = min(max(0, bottomCornerRadius - Self.inset), maxRadius)
            let radii = RectangleCornerRadii(
                topLeading: topR,
                bottomLeading: botR,
                bottomTrailing: botR,
                topTrailing: topR
            )
            let path = Path(roundedRect: rect, cornerRadii: radii, style: .continuous)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            // Anchor the white peak near the top-left corner at phase == 0 and sweep clockwise along the full perimeter.
            let angle = Angle(radians: Double(phase) * 2 * .pi + Self.initialAngleOffsetRadians)

            for layerConfig in Self.strokeLayers {
                let shading = GraphicsContext.Shading.conicGradient(
                    layerConfig.gradient,
                    center: center,
                    angle: angle
                )
                if layerConfig.blur > 0 {
                    context.drawLayer { layer in
                        layer.addFilter(.blur(radius: layerConfig.blur))
                        layer.stroke(path, with: shading, style: layerConfig.style)
                    }
                } else {
                    context.stroke(path, with: shading, style: layerConfig.style)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private static func makeGradient(opacity: Double) -> Gradient {
        let amberSoft = CatDesign.glowAmber.opacity(opacity * 0.65)
        let amber = CatDesign.glowAmber.opacity(opacity)
        let white = Color.white.opacity(opacity)
        let peakLead = whitePeakLocation - 0.04
        let peakTrail = whitePeakLocation + 0.04
        return Gradient(stops: [
            .init(color: amberSoft, location: 0.0),
            .init(color: amber, location: 0.14),
            .init(color: white, location: peakLead),
            .init(color: white, location: peakTrail),
            .init(color: amber, location: 0.50),
            .init(color: amberSoft, location: 0.75),
            .init(color: amberSoft, location: 1.0)
        ])
    }
}

#Preview("Screen Edge Loading Light") {
    ZStack {
        Color.black.ignoresSafeArea()
        ScreenEdgeLoadingLight()
    }
}
