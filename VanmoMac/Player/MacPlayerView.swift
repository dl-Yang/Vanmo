import AppKit
import SwiftData
import SwiftUI
import VanmoCore

struct MacPlayerView: View {
    @EnvironmentObject private var appState: MacAppState
    @EnvironmentObject private var libraryViewModel: MacLibraryViewModel
    @EnvironmentObject private var connectionsViewModel: MacConnectionsViewModel
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel: MacPlayerViewModel
    @StateObject private var chromeController = MacPlayerChromeController()
    @FocusState private var isFocused: Bool
    @State private var debugHoldLoading = false
    @State private var playbackStalled = false
    @State private var lastPlaybackAdvance = Date()
    @State private var hasPlaybackAdvancedSinceLoad = false
    @State private var startupBaselineTime: TimeInterval?
    @State private var displayedLoadingChrome = true
    @State private var pendingLoadingChromeTarget: Bool?
    @State private var loadingChromeTask: Task<Void, Never>?
    @State private var activeDrawerTab: MacPlayerDrawerTab?

    private var rawWantsLoadingChrome: Bool {
        if debugHoldLoading { return true }
        switch viewModel.playbackState {
        case .idle, .loading, .buffering:
            return true
        case .playing:
            // 首帧渲染后若解码/缓冲管线尚未真正推进时钟，延续开场 loading，
            // 避免首帧出现瞬间先灭灯再因缓冲/卡顿反复闪烁。
            return !hasPlaybackAdvancedSinceLoad || playbackStalled
        case .paused, .ended, .error:
            return false
        }
    }

    private var showsLoadingChrome: Bool {
        displayedLoadingChrome
    }

    init(item: MediaItem, startPosition: TimeInterval, promotedViewModel: MacPlayerViewModel? = nil) {
        let vm = promotedViewModel ?? MacPlayerViewModel(item: item, startPosition: startPosition)
        _viewModel = StateObject(wrappedValue: vm)
        let alreadyPlaying = promotedViewModel != nil && vm.hasRenderedFrame && vm.playbackState == .playing
        _hasPlaybackAdvancedSinceLoad = State(initialValue: alreadyPlaying)
        _displayedLoadingChrome = State(initialValue: !alreadyPlaying)
    }

    var body: some View {
        configuredSurface
            .onReceive(viewModel.timeline.$currentTime) { newTime in
                lastPlaybackAdvance = Date()
                playbackStalled = false
                if viewModel.playbackState == .playing, !hasPlaybackAdvancedSinceLoad, newTime.isFinite {
                    if let baseline = startupBaselineTime {
                        if abs(newTime - baseline) >= 0.05 {
                            hasPlaybackAdvancedSinceLoad = true
                        }
                    } else {
                        startupBaselineTime = newTime
                    }
                }
                let canSkip = viewModel.canSkipIntro
                if appState.canSkipIntro != canSkip {
                    appState.syncPlayerSkipIntroState(canSkip)
                }
                reconcileLoadingChrome()
            }
            .onChange(of: viewModel.playbackState) { _, state in
                lastPlaybackAdvance = Date()
                switch state {
                case .idle, .loading:
                    hasPlaybackAdvancedSinceLoad = false
                    startupBaselineTime = nil
                    playbackStalled = false
                case .playing:
                    if !hasPlaybackAdvancedSinceLoad, startupBaselineTime == nil, viewModel.currentTime.isFinite {
                        startupBaselineTime = viewModel.currentTime
                    }
                default:
                    playbackStalled = false
                }
                chromeController.updatePlaybackState(state)
                reconcileLoadingChrome()
            }
            .onChange(of: viewModel.episodeGroups) { _, _ in
                appState.syncPlayerNavigationState(
                    canGoPrevious: viewModel.canGoPreviousEpisode,
                    canGoNext: viewModel.canGoNextEpisode
                )
            }
            .onChange(of: viewModel.currentEpisodeID) { _, _ in
                appState.syncPlayerNavigationState(
                    canGoPrevious: viewModel.canGoPreviousEpisode,
                    canGoNext: viewModel.canGoNextEpisode
                )
            }
            .onChange(of: viewModel.isLoadingEpisodes) { _, _ in
                appState.syncPlayerNavigationState(
                    canGoPrevious: viewModel.canGoPreviousEpisode,
                    canGoNext: viewModel.canGoNextEpisode
                )
            }
            .onChange(of: viewModel.isLoadingMoreEpisodes) { _, _ in
                appState.syncPlayerNavigationState(
                    canGoPrevious: viewModel.canGoPreviousEpisode,
                    canGoNext: viewModel.canGoNextEpisode
                )
            }
            .onChange(of: viewModel.introWindow) { _, _ in
                let canSkip = viewModel.canSkipIntro
                if appState.canSkipIntro != canSkip {
                    appState.syncPlayerSkipIntroState(canSkip)
                }
            }
            .onChange(of: debugHoldLoading) { _, _ in
                reconcileLoadingChrome()
            }
            .onChange(of: playbackStalled) { _, _ in
                reconcileLoadingChrome()
            }
            .task(id: viewModel.playbackState) {
                guard viewModel.playbackState == .playing else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard viewModel.playbackState == .playing else { return }
                    if hasPlaybackAdvancedSinceLoad,
                       Date().timeIntervalSince(lastPlaybackAdvance) > 1.2 {
                        playbackStalled = true
                    }
                }
            }
    }

    private func reconcileLoadingChrome() {
        let wants = rawWantsLoadingChrome
        if wants == displayedLoadingChrome {
            loadingChromeTask?.cancel()
            loadingChromeTask = nil
            pendingLoadingChromeTarget = nil
            return
        }

        if debugHoldLoading {
            setDisplayedLoadingChromeImmediately(true)
            return
        }
        switch viewModel.playbackState {
        case .idle, .loading:
            setDisplayedLoadingChromeImmediately(true)
            return
        case .paused, .ended, .error:
            setDisplayedLoadingChromeImmediately(false)
            return
        case .playing, .buffering:
            break
        }

        if pendingLoadingChromeTarget == wants, loadingChromeTask != nil {
            return
        }

        let delay: Duration = wants ? .milliseconds(350) : .milliseconds(250)
        loadingChromeTask?.cancel()
        pendingLoadingChromeTarget = wants
        loadingChromeTask = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            if rawWantsLoadingChrome == wants {
                displayedLoadingChrome = wants
            }
            pendingLoadingChromeTarget = nil
            loadingChromeTask = nil
        }
    }

    private func setDisplayedLoadingChromeImmediately(_ value: Bool) {
        loadingChromeTask?.cancel()
        loadingChromeTask = nil
        pendingLoadingChromeTarget = nil
        if displayedLoadingChrome != value {
            displayedLoadingChrome = value
        }
    }

    private var configuredSurface: some View {
        surfaceWithCommandListeners
            .task {
                await viewModel.onAppear(
                    modelContext: modelContext,
                    connectionsViewModel: connectionsViewModel
                )
            }
#if DEBUG
            .task {
                await runDebugPlayerScriptIfNeeded()
            }
#endif
            .onDisappear {
                loadingChromeTask?.cancel()
                loadingChromeTask = nil
                pendingLoadingChromeTarget = nil
                chromeController.cancelAndCleanup()
                viewModel.cleanup()
                appState.unregisterActivePlayer()
                reloadLibrary()
            }
            .onChange(of: viewModel.alertMessage) { _, message in
                chromeController.setHasAlert(message != nil)
            }
            .alert(L10n.tr("提示"), isPresented: alertBinding) {
                Button(L10n.tr("确定"), role: .cancel) {
                    viewModel.alertMessage = nil
                }
            } message: {
                if let message = viewModel.alertMessage {
                    Text(message)
                }
            }
    }

    private var surfaceWithShortcuts: some View {
        playbackSurface
            .background(.black)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onAppear {
                isFocused = true
                appState.registerActivePlayer(viewModel)
                chromeController.updatePlaybackState(viewModel.playbackState)
                chromeController.setPictureInPictureActive(viewModel.isPictureInPictureActive)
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
            .onChange(of: viewModel.isPlaying) { _, newValue in
                appState.syncPlayerPlayingState(newValue)
            }
            .onChange(of: viewModel.isPictureInPictureActive) { _, isActive in
                appState.syncPlayerPictureInPictureState(isActive)
                chromeController.setPictureInPictureActive(isActive)
                // 进出 PiP 时视图层级在控制层与占位层间切换，恢复键盘焦点确保 P / Space 等快捷键持续响应。
                isFocused = true
            }
            .onKeyPress(.space) {
                chromeController.revealControlsAndScheduleHide()
                viewModel.togglePlayPause()
                return .handled
            }
            .onKeyPress(.leftArrow) {
                chromeController.revealControlsAndScheduleHide()
                viewModel.skip(by: -15)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                chromeController.revealControlsAndScheduleHide()
                viewModel.skip(by: 15)
                return .handled
            }
            .onKeyPress(.upArrow) {
                chromeController.revealControlsAndScheduleHide()
                viewModel.adjustVolume(by: 0.05)
                return .handled
            }
            .onKeyPress(.downArrow) {
                chromeController.revealControlsAndScheduleHide()
                viewModel.adjustVolume(by: -0.05)
                return .handled
            }
            .onKeyPress("f") {
                chromeController.revealControlsAndScheduleHide()
                viewModel.toggleFullScreen()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "pP")) { press in
                guard press.modifiers.isEmpty else { return .ignored }
                chromeController.revealControlsAndScheduleHide()
                viewModel.togglePictureInPicture()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "sS")) { press in
                guard press.modifiers.isEmpty, viewModel.canSkipIntro else { return .ignored }
                chromeController.revealControlsAndScheduleHide()
                viewModel.skipIntro()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "[")) { press in
                guard press.modifiers.isEmpty, viewModel.canGoPreviousEpisode else { return .ignored }
                chromeController.revealControlsAndScheduleHide()
                Task { await viewModel.playPreviousEpisode() }
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "]")) { press in
                guard press.modifiers.isEmpty, viewModel.canGoNextEpisode else { return .ignored }
                chromeController.revealControlsAndScheduleHide()
                Task { await viewModel.playNextEpisode() }
                return .handled
            }
            .onKeyPress(.escape) {
                closePlayer()
                return .handled
            }
    }

    private var surfaceWithCommandListeners: some View {
        surfaceWithShortcuts
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerTogglePlayPause)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.togglePlayPause()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerSkipBackward)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.skip(by: -15)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerSkipForward)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.skip(by: 15)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerVolumeUp)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.adjustVolume(by: 0.05)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerVolumeDown)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.adjustVolume(by: -0.05)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerToggleFullScreen)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.toggleFullScreen()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerTogglePictureInPicture)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.togglePictureInPicture()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerPreviousEpisode)) { _ in
                chromeController.revealControlsAndScheduleHide()
                Task { await viewModel.playPreviousEpisode() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerNextEpisode)) { _ in
                chromeController.revealControlsAndScheduleHide()
                Task { await viewModel.playNextEpisode() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerSkipIntro)) { _ in
                chromeController.revealControlsAndScheduleHide()
                viewModel.skipIntro()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerClose)) { _ in
                closePlayer()
            }
    }

    private var playbackSurface: some View {
        ZStack {
            if let vplayer = viewModel.vplayerInstance {
                MacVPlayerView(
                    player: vplayer,
                    scaleMode: viewModel.config.scaleMode,
                    renderRevision: viewModel.vplayerRenderRevision,
                    surfaceSyncRevision: viewModel.vplayerSurfaceSyncRevision,
                    isPictureInPictureActive: viewModel.isPictureInPictureActive
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            } else {
                MacAVPlayerView(
                    player: viewModel.player,
                    videoGravity: viewModel.videoGravity,
                    configureRevision: viewModel.avPlayerSurfaceRevision,
                    pictureInPicture: viewModel.avPictureInPicture
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            }

            if let holdImage = viewModel.qualityHoldImage {
                MacQualityHoldFrame(image: holdImage, scaleMode: viewModel.config.scaleMode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if !viewModel.isPictureInPictureActive {
                MacSubtitleOverlayView(
                    content: viewModel.currentSubtitleContent,
                    style: viewModel.subtitleStyle
                )
                .ignoresSafeArea()

                Group {
                    LinearGradient(
                        stops: [
                            .init(color: MacDesignTokens.catSilhouette.opacity(0.60), location: 0),
                            .init(color: MacDesignTokens.catSilhouette.opacity(0), location: 0.25),
                            .init(color: MacDesignTokens.catSilhouette.opacity(0), location: 0.72),
                            .init(color: MacDesignTokens.catSilhouette.opacity(0.80), location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                    MacPlayerControlsOverlay(
                        viewModel: viewModel,
                        chromeController: chromeController,
                        item: viewModel.currentMediaItem,
                        title: viewModel.playerDisplayTitle,
                        showsLoadingChrome: showsLoadingChrome,
                        activeDrawerTab: $activeDrawerTab
                    )
                }
                .opacity(chromeController.controlsVisible ? 1 : 0)
                .allowsHitTesting(chromeController.controlsVisible)
                .accessibilityHidden(!chromeController.controlsVisible)
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: chromeController.controlsVisible ? 0.18 : 0.30),
                    value: chromeController.controlsVisible
                )

                if let notice = viewModel.playerNotice {
                    VStack {
                        MacPlayerNoticeBanner(notice: notice) {
                            viewModel.playerNotice = nil
                        }
                        .onHover { chromeController.setControlRegionHovered("notice", hovered: $0) }
                        .padding(.top, 68)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(true)
                }
            } else {
                pictureInPicturePlaceholder
            }
        }
        .onChange(of: viewModel.playerNotice == nil) { _, isNil in
            if isNil {
                chromeController.setControlRegionHovered("notice", hovered: false)
            }
        }
        .background {
            MacPlayerWindowMonitor(chromeController: chromeController)
                .allowsHitTesting(false)
        }
        .overlay {
            if showsLoadingChrome {
                ScreenEdgeLoadingLight(cornerRadius: chromeController.isWindowFullScreen ? 0 : 16)
                    .allowsHitTesting(false)
            }
        }
    }

    private var pictureInPicturePlaceholder: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 14) {
                Image(systemName: "pip.fill")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(MacDesignTokens.Cinema.amber)
                    .accessibilityHidden(true)

                Text(L10n.tr("正在画中画中播放"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MacDesignTokens.Cinema.textIvory)

                Button {
                    viewModel.stopPictureInPicture()
                } label: {
                    Text(L10n.tr("退出画中画"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MacDesignTokens.Cinema.amber)
                        .padding(.horizontal, 16)
                        .frame(height: 34)
                        .background(MacDesignTokens.Cinema.amberTint, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(MacDesignTokens.Cinema.strokeAmber, lineWidth: 0.9)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("退出画中画"))
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 20)
            .background(MacDesignTokens.Cinema.panelGlass, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(MacDesignTokens.Cinema.strokeGlass, lineWidth: 1)
            }
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { viewModel.alertMessage != nil },
            set: { isPresented in
                if !isPresented {
                    viewModel.alertMessage = nil
                }
            }
        )
    }

    private func closePlayer() {
        viewModel.cleanup()
        reloadLibrary()
        appState.closePlayer()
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
                NSApp.windows.first { $0.windowController is MacPlayerWindowController }?.performClose(nil)
                return
            } else if step.hasPrefix("seek:"), let progress = Double(step.dropFirst(5)) {
                viewModel.seek(to: progress)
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

    private func reloadLibrary() {
        libraryViewModel.reload(
            filter: appState.selectedFilter,
            section: appState.selectedSection
        )
    }
}

private struct MacQualityHoldFrame: View {
    let image: NSImage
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
            Image(nsImage: image).resizable().scaledToFit()
        case .fill:
            Image(nsImage: image).resizable().scaledToFill()
        case .stretch:
            Image(nsImage: image).resizable()
        }
    }
}

@MainActor
final class MacPlayerChromeController: ObservableObject {
    @Published private(set) var controlsVisible = true
    @Published private(set) var isWindowFullScreen = false
    @Published private(set) var isHostWindowKey = true
    @Published private(set) var isApplicationActive = true
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var isSystemMenuTracking = false
    @Published private(set) var isAirPlayRoutePickerOpen = false
    @Published private(set) var hasAlert = false
    @Published private(set) var isWindowDragBlocked = false

    private var playbackState: PlaybackState = .idle
    private var hoveredControlRegions: Set<String> = []
    private var windowDragBlockRegions: Set<String> = []
    private var isHoveringTimeline = false
    private var isDraggingTimeline = false
    private var isDrawerOrPopoverOpen = false
    private var hideControlsTask: Task<Void, Never>?

    var canAutoHide: Bool {
        playbackState == .playing
            && !isPictureInPictureActive
            && !hasAlert
            && hoveredControlRegions.isEmpty
            && !isHoveringTimeline
            && !isDraggingTimeline
            && !isDrawerOrPopoverOpen
            && !isSystemMenuTracking
            && !isAirPlayRoutePickerOpen
            && isHostWindowKey
            && isApplicationActive
    }

    var canToggleHideOnBackgroundClick: Bool {
        controlsVisible && canAutoHide
    }

    var shouldHideCursorAndWindowChrome: Bool {
        !controlsVisible
            && !isPictureInPictureActive
            && !hasAlert
            && !isSystemMenuTracking
            && !isAirPlayRoutePickerOpen
            && isHostWindowKey
            && isApplicationActive
    }

    func revealControlsAndScheduleHide() {
        if !controlsVisible {
            controlsVisible = true
        }
        reevaluateAutoHide()
    }

    func toggleControlsFromBackgroundClick() {
        if !controlsVisible {
            revealControlsAndScheduleHide()
        } else if canAutoHide {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            controlsVisible = false
        }
    }

    func updatePlaybackState(_ state: PlaybackState) {
        playbackState = state
        switch state {
        case .idle, .loading, .paused, .ended, .error:
            hideControlsTask?.cancel()
            hideControlsTask = nil
            if !controlsVisible {
                controlsVisible = true
            }
        case .buffering:
            hideControlsTask?.cancel()
            hideControlsTask = nil
        case .playing:
            reevaluateAutoHide()
        }
    }

    func setControlRegionHovered(_ region: String, hovered: Bool) {
        if hovered {
            hoveredControlRegions.insert(region)
        } else {
            hoveredControlRegions.remove(region)
        }
        reevaluateAutoHide()
    }

    func setWindowDragBlocked(_ blocked: Bool, region: String) {
        if blocked {
            windowDragBlockRegions.insert(region)
        } else {
            windowDragBlockRegions.remove(region)
        }
        let nowBlocked = !windowDragBlockRegions.isEmpty
        if isWindowDragBlocked != nowBlocked {
            isWindowDragBlocked = nowBlocked
        }
    }

    func setHoveringTimeline(_ hovering: Bool) {
        guard isHoveringTimeline != hovering else { return }
        isHoveringTimeline = hovering
        reevaluateAutoHide()
    }

    func setDraggingTimeline(_ dragging: Bool) {
        guard isDraggingTimeline != dragging else { return }
        isDraggingTimeline = dragging
        reevaluateAutoHide()
    }

    func setDrawerOrPopoverOpen(_ open: Bool) {
        guard isDrawerOrPopoverOpen != open else { return }
        isDrawerOrPopoverOpen = open
        reevaluateAutoHide()
    }

    func setSystemMenuTracking(_ tracking: Bool) {
        guard isSystemMenuTracking != tracking else { return }
        isSystemMenuTracking = tracking
        if tracking {
            revealControlsAndScheduleHide()
        } else {
            reevaluateAutoHide()
        }
    }

    func setAirPlayRoutePickerOpen(_ open: Bool) {
        guard isAirPlayRoutePickerOpen != open else { return }
        isAirPlayRoutePickerOpen = open
        if open {
            revealControlsAndScheduleHide()
        } else {
            reevaluateAutoHide()
        }
    }

    func setWindowFullScreen(_ fullScreen: Bool) {
        guard isWindowFullScreen != fullScreen else { return }
        isWindowFullScreen = fullScreen
    }

    func setHostWindowKey(_ key: Bool) {
        guard isHostWindowKey != key else { return }
        isHostWindowKey = key
        reevaluateAutoHide()
    }

    func setApplicationActive(_ active: Bool) {
        guard isApplicationActive != active else { return }
        isApplicationActive = active
        reevaluateAutoHide()
    }

    func setPictureInPictureActive(_ active: Bool) {
        guard isPictureInPictureActive != active else { return }
        isPictureInPictureActive = active
        if active {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            clearTransientInteractions()
            controlsVisible = true
        } else {
            reevaluateAutoHide()
        }
    }

    func setHasAlert(_ hasAlert: Bool) {
        guard self.hasAlert != hasAlert else { return }
        self.hasAlert = hasAlert
        if hasAlert {
            revealControlsAndScheduleHide()
        } else {
            reevaluateAutoHide()
        }
    }

    func clearTransientInteractions() {
        hoveredControlRegions.removeAll()
        windowDragBlockRegions.removeAll()
        if isWindowDragBlocked {
            isWindowDragBlocked = false
        }
        isHoveringTimeline = false
        isDraggingTimeline = false
        isDrawerOrPopoverOpen = false
        isAirPlayRoutePickerOpen = false
        reevaluateAutoHide()
    }

    func cancelAndCleanup() {
        hideControlsTask?.cancel()
        hideControlsTask = nil
        hoveredControlRegions.removeAll()
        windowDragBlockRegions.removeAll()
        isWindowDragBlocked = false
        isHoveringTimeline = false
        isDraggingTimeline = false
        isDrawerOrPopoverOpen = false
        isSystemMenuTracking = false
        isAirPlayRoutePickerOpen = false
        controlsVisible = true
    }

    private func reevaluateAutoHide() {
        if canAutoHide {
            scheduleHideControls()
        } else {
            hideControlsTask?.cancel()
            hideControlsTask = nil
        }
    }

    private func scheduleHideControls() {
        hideControlsTask?.cancel()
        hideControlsTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.canAutoHide else { return }
            self.controlsVisible = false
            self.hideControlsTask = nil
        }
    }
}

private struct MacPlayerWindowMonitor: NSViewRepresentable {
    @ObservedObject var chromeController: MacPlayerChromeController

    func makeCoordinator() -> Coordinator {
        Coordinator(chromeController: chromeController)
    }

    func makeNSView(context: Context) -> MonitorNSView {
        let view = MonitorNSView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: MonitorNSView, context: Context) {
        context.coordinator.syncChromeAppearance()
    }

    static func dismantleNSView(_ nsView: MonitorNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class MonitorNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// 线程安全的监听句柄容器：确保即使 `Coordinator` 未经 `dismantleNSView` 而释放，也能安全注销 `NSEvent` 与通知监听。
    private final class MonitorTokenStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var windowObservers: [NSObjectProtocol] = []
        private var globalObservers: [NSObjectProtocol] = []
        private var eventMonitor: Any?

        deinit {
            removeAll()
        }

        func setEventMonitor(_ monitor: Any?) {
            let previous: Any?
            lock.lock()
            previous = eventMonitor
            eventMonitor = monitor
            lock.unlock()
            if let previous {
                NSEvent.removeMonitor(previous)
            }
        }

        func hasEventMonitor() -> Bool {
            lock.lock()
            let has = eventMonitor != nil
            lock.unlock()
            return has
        }

        func setWindowObservers(_ observers: [NSObjectProtocol]) {
            let previous: [NSObjectProtocol]
            lock.lock()
            previous = windowObservers
            windowObservers = observers
            lock.unlock()
            for obs in previous {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func setGlobalObservers(_ observers: [NSObjectProtocol]) {
            let previous: [NSObjectProtocol]
            lock.lock()
            previous = globalObservers
            globalObservers = observers
            lock.unlock()
            for obs in previous {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func removeAll() {
            let monitor: Any?
            let wObs: [NSObjectProtocol]
            let gObs: [NSObjectProtocol]
            lock.lock()
            monitor = eventMonitor
            wObs = windowObservers
            gObs = globalObservers
            eventMonitor = nil
            windowObservers = []
            globalObservers = []
            lock.unlock()

            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            for obs in wObs {
                NotificationCenter.default.removeObserver(obs)
            }
            for obs in gObs {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    @MainActor
    final class Coordinator {
        private let chromeController: MacPlayerChromeController
        private let tokenStorage = MonitorTokenStorage()
        private weak var hostWindow: NSWindow?
        private var lastMouseLocationInWindow: NSPoint?
        private var mouseDownPoint: NSPoint?
        private var mouseDownWasHidden = false

        init(chromeController: MacPlayerChromeController) {
            self.chromeController = chromeController
            installGlobalObservers()
        }

        func attach(to window: NSWindow?) {
            if hostWindow === window {
                syncChromeAppearance()
                return
            }

            tokenStorage.setWindowObservers([])
            resetPendingMouseClick()
            hostWindow = window

            guard let window else {
                restoreCursorAndWindowButtons(on: nil)
                return
            }

            chromeController.setWindowFullScreen(window.styleMask.contains(.fullScreen))
            chromeController.setHostWindowKey(window.isKeyWindow)
            chromeController.setApplicationActive(NSApp.isActive)

            let nc = NotificationCenter.default
            let observers: [NSObjectProtocol] = [
                nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.chromeController.setWindowFullScreen(true)
                        self?.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.chromeController.setWindowFullScreen(true)
                        self?.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.chromeController.setWindowFullScreen(false)
                        self?.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.chromeController.setHostWindowKey(true)
                        self?.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.resetPendingMouseClick()
                        self?.chromeController.setHostWindowKey(false)
                        self?.syncChromeAppearance()
                    }
                }
            ]
            tokenStorage.setWindowObservers(observers)

            installEventMonitorIfNeeded()
            syncChromeAppearance()
        }

        func detach() {
            tokenStorage.removeAll()
            resetPendingMouseClick()
            restoreCursorAndWindowButtons(on: hostWindow)
            hostWindow?.isMovableByWindowBackground = true
            hostWindow = nil
        }

        func syncChromeAppearance() {
            if let window = hostWindow {
                let shouldAllowWindowDrag = !chromeController.isWindowDragBlocked
                if window.isMovableByWindowBackground != shouldAllowWindowDrag {
                    window.isMovableByWindowBackground = shouldAllowWindowDrag
                }
            }

            let hide = chromeController.shouldHideCursorAndWindowChrome
            if hide {
                NSCursor.setHiddenUntilMouseMoves(true)
                setWindowButtonsHidden(true, on: hostWindow)
            } else {
                NSCursor.setHiddenUntilMouseMoves(false)
                setWindowButtonsHidden(false, on: hostWindow)
            }
        }

        private func resetPendingMouseClick() {
            mouseDownPoint = nil
            mouseDownWasHidden = false
        }

        private func installGlobalObservers() {
            let nc = NotificationCenter.default
            let observers: [NSObjectProtocol] = [
                nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.chromeController.setApplicationActive(true)
                        self?.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.resetPendingMouseClick()
                        self?.chromeController.setApplicationActive(false)
                        self?.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.hostWindow?.isKeyWindow == true else { return }
                        self.resetPendingMouseClick()
                        self.chromeController.setSystemMenuTracking(true)
                        self.syncChromeAppearance()
                    }
                },
                nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.chromeController.setSystemMenuTracking(false)
                        self?.syncChromeAppearance()
                    }
                }
            ]
            tokenStorage.setGlobalObservers(observers)
        }

        private func installEventMonitorIfNeeded() {
            guard !tokenStorage.hasEventMonitor() else { return }
            let mask: NSEvent.EventTypeMask = [
                .mouseMoved,
                .leftMouseDragged,
                .rightMouseDragged,
                .scrollWheel,
                .leftMouseDown,
                .leftMouseUp
            ]
            let monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handleLocalEvent(event)
                return event
            }
            tokenStorage.setEventMonitor(monitor)
        }

        private func handleLocalEvent(_ event: NSEvent) {
            guard let window = hostWindow,
                  event.window === window,
                  NSApp.isActive,
                  window.isKeyWindow else {
                return
            }

            switch event.type {
            case .mouseMoved:
                let loc = event.locationInWindow
                // 若控制栏已隐藏（光标已随 NSCursor.setHiddenUntilMouseMoves 隐藏），任意移动直接同步唤醒控制栏，
                // 避免系统已恢复光标显示但控制栏仍滞后隐藏。
                if chromeController.controlsVisible,
                   let last = lastMouseLocationInWindow,
                   hypot(loc.x - last.x, loc.y - last.y) <= 1.5,
                   abs(event.deltaX) <= 0.5,
                   abs(event.deltaY) <= 0.5 {
                    return
                }
                lastMouseLocationInWindow = loc
                chromeController.revealControlsAndScheduleHide()
                syncChromeAppearance()

            case .leftMouseDragged, .rightMouseDragged, .scrollWheel:
                lastMouseLocationInWindow = event.locationInWindow
                chromeController.revealControlsAndScheduleHide()
                syncChromeAppearance()

            case .leftMouseDown:
                let loc = event.locationInWindow
                lastMouseLocationInWindow = loc
                mouseDownPoint = loc
                mouseDownWasHidden = !chromeController.controlsVisible
                chromeController.revealControlsAndScheduleHide()
                if mouseDownWasHidden {
                    syncChromeAppearance()
                }

            case .leftMouseUp:
                let loc = event.locationInWindow
                let wasHidden = mouseDownWasHidden
                let start = mouseDownPoint
                resetPendingMouseClick()

                guard !wasHidden,
                      event.clickCount == 1,
                      let start,
                      hypot(loc.x - start.x, loc.y - start.y) < 3,
                      !isInTrafficLightsArea(loc, window: window),
                      chromeController.canToggleHideOnBackgroundClick else {
                    return
                }
                chromeController.toggleControlsFromBackgroundClick()
                syncChromeAppearance()

            default:
                break
            }
        }

        private func isInTrafficLightsArea(_ point: NSPoint, window: NSWindow) -> Bool {
            let contentHeight = window.contentView?.bounds.height ?? window.frame.height
            return point.x < 96 && point.y > contentHeight - 48
        }

        private func setWindowButtonsHidden(_ hidden: Bool, on window: NSWindow?) {
            guard let window else { return }
            let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            if window.styleMask.contains(.fullScreen) {
                for type in buttons {
                    if let button = window.standardWindowButton(type) {
                        button.isHidden = false
                        button.alphaValue = 1
                    }
                }
                return
            }

            for type in buttons {
                guard let button = window.standardWindowButton(type) else { continue }
                if hidden {
                    if !button.isHidden {
                        NSAnimationContext.runAnimationGroup { context in
                            context.duration = 0.25
                            button.animator().alphaValue = 0
                        } completionHandler: { [weak self, weak button] in
                            MainActor.assumeIsolated {
                                guard let self, let button else { return }
                                if self.chromeController.shouldHideCursorAndWindowChrome {
                                    button.isHidden = true
                                }
                            }
                        }
                    }
                } else {
                    button.isHidden = false
                    if button.alphaValue < 1 {
                        NSAnimationContext.runAnimationGroup { context in
                            context.duration = 0.16
                            button.animator().alphaValue = 1
                        }
                    }
                }
            }
        }

        private func restoreCursorAndWindowButtons(on window: NSWindow?) {
            NSCursor.setHiddenUntilMouseMoves(false)
            setWindowButtonsHidden(false, on: window)
        }
    }
}

private struct ScreenEdgeLoadingLight: View {
    var cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
            let phase = reduceMotion ? 0 : Self.phase(since: startDate, at: timeline.date)
            EdgeLoadingGlowStroke(
                phase: phase,
                topCornerRadius: cornerRadius,
                bottomCornerRadius: cornerRadius
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func phase(since start: Date, at date: Date) -> CGFloat {
        let period: TimeInterval = 1.25
        let elapsed = max(0, date.timeIntervalSince(start))
        return CGFloat(elapsed.truncatingRemainder(dividingBy: period) / period)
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
        let amberSoft = MacDesignTokens.glowAmber.opacity(opacity * 0.65)
        let amber = MacDesignTokens.glowAmber.opacity(opacity)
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

#Preview {
    MacPlayerView(item: MacPlayerPreviewItem.make(), startPosition: 0)
        .environmentObject(MacAppState())
        .environmentObject(MacLibraryViewModel())
        .environmentObject(MacConnectionsViewModel())
        .frame(width: 1470, height: 836)
}

private enum MacPlayerPreviewItem {
    static func make() -> MediaItem {
        MediaItem(
            title: "Preview Title",
            fileURL: URL(fileURLWithPath: "/tmp/preview.mkv"),
            mediaType: .movie,
            fileSize: 0,
            duration: 7200
        )
    }
}
