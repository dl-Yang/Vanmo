import SwiftData
import SwiftUI
import VanmoCore

struct MacPlayerView: View {
    @EnvironmentObject private var appState: MacAppState
    @EnvironmentObject private var libraryViewModel: MacLibraryViewModel
    @EnvironmentObject private var connectionsViewModel: MacConnectionsViewModel
    @Environment(\.modelContext) private var modelContext
    @StateObject private var viewModel: MacPlayerViewModel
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

    init(item: MediaItem, startPosition: TimeInterval) {
        _viewModel = StateObject(wrappedValue: MacPlayerViewModel(item: item, startPosition: startPosition))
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
                viewModel.cleanup()
                appState.unregisterActivePlayer()
                reloadLibrary()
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
                // 进出 PiP 时视图层级在控制层与占位层间切换，恢复键盘焦点确保 P / Space 等快捷键持续响应。
                isFocused = true
            }
            .onKeyPress(.space) {
                viewModel.togglePlayPause()
                return .handled
            }
            .onKeyPress(.leftArrow) {
                viewModel.skip(by: -15)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                viewModel.skip(by: 15)
                return .handled
            }
            .onKeyPress(.upArrow) {
                viewModel.adjustVolume(by: 0.05)
                return .handled
            }
            .onKeyPress(.downArrow) {
                viewModel.adjustVolume(by: -0.05)
                return .handled
            }
            .onKeyPress("f") {
                viewModel.toggleFullScreen()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "pP")) { press in
                guard press.modifiers.isEmpty else { return .ignored }
                viewModel.togglePictureInPicture()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "sS")) { press in
                guard press.modifiers.isEmpty, viewModel.canSkipIntro else { return .ignored }
                viewModel.skipIntro()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "[")) { press in
                guard press.modifiers.isEmpty, viewModel.canGoPreviousEpisode else { return .ignored }
                Task { await viewModel.playPreviousEpisode() }
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "]")) { press in
                guard press.modifiers.isEmpty, viewModel.canGoNextEpisode else { return .ignored }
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
                viewModel.togglePlayPause()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerSkipBackward)) { _ in
                viewModel.skip(by: -15)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerSkipForward)) { _ in
                viewModel.skip(by: 15)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerVolumeUp)) { _ in
                viewModel.adjustVolume(by: 0.05)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerVolumeDown)) { _ in
                viewModel.adjustVolume(by: -0.05)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerToggleFullScreen)) { _ in
                viewModel.toggleFullScreen()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerTogglePictureInPicture)) { _ in
                viewModel.togglePictureInPicture()
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerPreviousEpisode)) { _ in
                Task { await viewModel.playPreviousEpisode() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerNextEpisode)) { _ in
                Task { await viewModel.playNextEpisode() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPlayerSkipIntro)) { _ in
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
                    item: viewModel.currentMediaItem,
                    title: viewModel.playerDisplayTitle,
                    showsLoadingChrome: showsLoadingChrome,
                    activeDrawerTab: $activeDrawerTab
                )
            } else {
                pictureInPicturePlaceholder
            }
        }
        .overlay {
            if showsLoadingChrome {
                ScreenEdgeLoadingLight()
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

private struct ScreenEdgeLoadingLight: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
            let phase = reduceMotion ? 0 : Self.phase(since: startDate, at: timeline.date)
            EdgeCometStroke(phase: phase, cornerRadius: 16)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func phase(since start: Date, at date: Date) -> CGFloat {
        let period: TimeInterval = 2
        return CGFloat(date.timeIntervalSince(start).truncatingRemainder(dividingBy: period) / period)
    }
}

private struct EdgeCometStroke: View {
    var phase: CGFloat
    var cornerRadius: CGFloat

    private let cometLength: CGFloat = 0.14
    private let coreWidth: CGFloat = 3.5
    private static let glowLayers: [(lineWidth: CGFloat, opacity: Double, blur: CGFloat)] = [
        (28, 0.3, 12),
        (13, 0.5, 4.5),
        (6.5, 0.85, 1.2)
    ]

    var body: some View {
        Canvas { context, size in
            let inset = coreWidth / 2 + 3
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
            guard rect.width > 4, rect.height > 4 else { return }
            let radius = min(cornerRadius, min(rect.width, rect.height) / 2)
            let path = Self.pathStartingAtTopLeft(Path(roundedRect: rect, cornerRadius: radius, style: .continuous))
            var comet = path.trimmedPath(from: phase, to: min(phase + cometLength, 1))
            if phase + cometLength > 1 {
                comet.addPath(path.trimmedPath(from: 0, to: phase + cometLength - 1))
            }
            for glow in Self.glowLayers {
                strokeComet(context: &context, comet: comet, lineWidth: glow.lineWidth, color: MacDesignTokens.glowAmber.opacity(glow.opacity), blur: glow.blur)
            }
            strokeComet(context: &context, comet: comet, lineWidth: coreWidth, color: MacDesignTokens.Cinema.textIvory, blur: 0)
        }
        .allowsHitTesting(false)
    }

    private static func pathStartingAtTopLeft(_ path: Path) -> Path {
        var origin: CGPoint?
        var segments: [Path.Element] = []
        path.forEach { element in
            switch element {
            case .move(let point):
                origin = point
            case .closeSubpath:
                if let origin { segments.append(.line(to: origin)) }
            default:
                segments.append(element)
            }
        }
        let bounds = path.boundingRect
        guard let pivot = segments.firstIndex(where: { element in
            guard case .line(let end) = element else { return false }
            return abs(end.x - bounds.minX) < 0.5 && end.y < bounds.midY
        }), case .line(let cornerStart) = segments[pivot] else { return path }

        var anchored = Path()
        anchored.move(to: cornerStart)
        for element in segments[(pivot + 1)...] + segments[...pivot] {
            switch element {
            case .line(let end):
                anchored.addLine(to: end)
            case .quadCurve(let end, let control):
                anchored.addQuadCurve(to: end, control: control)
            case .curve(let end, let control1, let control2):
                anchored.addCurve(to: end, control1: control1, control2: control2)
            case .move, .closeSubpath:
                break
            }
        }
        anchored.closeSubpath()
        return anchored
    }

    private func strokeComet(
        context: inout GraphicsContext,
        comet: Path,
        lineWidth: CGFloat,
        color: Color,
        blur: CGFloat
    ) {
        let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
        context.drawLayer { layer in
            if blur > 0 {
                layer.addFilter(.blur(radius: blur))
            }
            layer.stroke(comet, with: .color(color), style: style)
        }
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
