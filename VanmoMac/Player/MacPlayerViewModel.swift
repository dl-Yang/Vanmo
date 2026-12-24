import AVFoundation
import AVKit
import AppKit
import Combine
import CoreImage
import Foundation
import SwiftData
import VanmoCore
import VPlayer

@MainActor
final class MacPlayerTimelineState: ObservableObject {
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var cacheStart: Double = 0
    @Published var cacheEnd: Double = 0
    @Published var scrubPreviewTime: TimeInterval?
    @Published var scrubPreviewImage: NSImage?

    var displayTime: TimeInterval {
        scrubPreviewTime ?? currentTime
    }

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    var remainingTime: TimeInterval {
        max(duration - currentTime, 0)
    }
}

struct MacPlayerNotice: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String?
}

enum MacPlaybackPresentationMode {
    case fullScreen
    case inlinePreview
}

@MainActor
final class MacPlayerViewModel: ObservableObject {
    let timeline = MacPlayerTimelineState()

    @Published private(set) var isPlaying = false
    @Published private(set) var isMuted: Bool
    @Published private(set) var hasRenderedFrame = false
    @Published var volume: Double = 0.7
    @Published private(set) var playbackState: PlaybackState = .idle
    @Published private(set) var audioTracks: [AudioTrackInfo] = []
    @Published private(set) var subtitleTracks: [SubtitleTrackInfo] = []
    @Published private(set) var chapters: [Chapter] = []
    @Published private(set) var introWindow: IntroSkipWindow?
    @Published private(set) var currentSubtitleContent: MacSubtitleContent?
    @Published private(set) var vplayerRenderRevision: UInt64 = 0
    @Published private(set) var vplayerSurfaceSyncRevision: UInt64 = 0
    @Published private(set) var avPlayerSurfaceRevision: UInt64 = 0
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var isPictureInPicturePossible = false
    @Published private(set) var episodeGroups: [MacPlayerEpisodeSeason] = []
    @Published private(set) var currentEpisodeID: String?
    @Published private(set) var isLoadingEpisodes = false
    @Published private(set) var isLoadingMoreEpisodes = false
    @Published var config = PlayerConfig()
    @Published var subtitleStyle = MacSubtitleStylePreferences.load() {
        didSet {
            guard !isApplyingExternalSubtitleStyle else { return }
            MacSubtitleStylePreferences.save(subtitleStyle)
            lastObservedSubtitleDefaults = .capture()
        }
    }
    @Published private(set) var onlineSubtitleResults: [OnlineSubtitleResult] = []
    @Published private(set) var isSearchingOnlineSubtitles = false
    @Published private(set) var isDownloadingOnlineSubtitle = false
    @Published private(set) var downloadingOnlineSubtitleID: String?
    @Published private(set) var onlineSubtitleStatusMessage: String?
    @Published var selectedEpisodeSeason: Int?
    @Published var alertMessage: String?
    @Published var playerNotice: MacPlayerNotice?
    @Published private(set) var activeEngineKind: MacPlayerEngineKind = .avFoundation
    @Published private(set) var videoQuality = PlaybackPreferences.videoQuality
    @Published private(set) var qualityHoldImage: NSImage?
    @Published private(set) var supportsVideoAirPlay = false

    let player: AVPlayer
    let avPictureInPicture = MacAVPictureInPictureController()

    private(set) var currentTime: TimeInterval {
        get { timeline.currentTime }
        set { timeline.currentTime = newValue }
    }
    private(set) var duration: TimeInterval {
        get { timeline.duration }
        set { timeline.duration = newValue }
    }
    private(set) var cacheStart: Double {
        get { timeline.cacheStart }
        set { timeline.cacheStart = newValue }
    }
    private(set) var cacheEnd: Double {
        get { timeline.cacheEnd }
        set { timeline.cacheEnd = newValue }
    }
    private(set) var scrubPreviewTime: TimeInterval? {
        get { timeline.scrubPreviewTime }
        set { timeline.scrubPreviewTime = newValue }
    }
    private(set) var scrubPreviewImage: NSImage? {
        get { timeline.scrubPreviewImage }
        set { timeline.scrubPreviewImage = newValue }
    }

    private var item: MediaItem
    private let initialStartPosition: TimeInterval
    private(set) var presentationMode: MacPlaybackPresentationMode
    private var lastActiveVolume: Double = 0.7
    private var hasStartedLoadPipeline = false
    private var didCompleteFullScreenSetup = false
    private var modelContext: ModelContext?
    private var timeObserver: Any?
    private var cancellables = Set<AnyCancellable>()
    private var itemCancellables = Set<AnyCancellable>()
    private var vpCancellables = Set<AnyCancellable>()
    private var prefetchRegistration: PrefetchRegistration?
    private var showsFullLocalCache = false
    private var lastPrefetchNoteTime: TimeInterval = -.infinity
    /// 引擎 seek 到续播点之前会先报 0。此期间向前填充用这个时间。
    private var pendingPrefetchStart: TimeInterval?
    private var scrubPreviewTask: Task<Void, Never>?
    private let scrubPreviewLane = MacScrubPreviewLane()
    private var playbackLoadURL: URL?
    private var playbackLoadHeaders: [String: String] = [:]
    private var directPlaybackURL: URL?
    private var activePlaybackURL: URL?
    private var didCleanup = false
    private var didSaveProgress = false
    private var hasPreparedPlayback = false
    private var playbackSession: EmbyPlaybackSession?
    private var didReportWatchedToServer = false
    private var legibleOutput: AVPlayerItemLegibleOutput?
    private let legibleHandler = MacLegibleOutputHandler()
    private var frameOutput: AVPlayerItemVideoOutput?
    private var lastFrameBuffer: CVPixelBuffer?
    private var avHasRenderedFrame = false
    private var hlsRewriteLoader: MacEmbyHlsResourceLoader?
    private let externalSubtitleManager = SubtitleManager()
    private var subtitleDiscoveryTask: Task<Void, Never>?
    private var externalSubtitleCueTask: Task<Void, Never>?
    private var introMarkerTask: Task<Void, Never>?
    private var noticeDismissTask: Task<Void, Never>?
    private var serverIntroWindow: IntroSkipWindow?
    private var mediaGeneration: UInt64 = 0
    private struct SubtitleStyleDefaultsSnapshot: Equatable {
        let fontSize: Double?
        let textColorHex: String?
        let backgroundColorHex: String?
        let positionRaw: String?
        let outlineWeightRaw: String?

        static func capture(from defaults: UserDefaults = .standard) -> Self {
            Self(
                fontSize: defaults.object(forKey: MacSubtitleStylePreferences.fontSizeKey) as? Double,
                textColorHex: defaults.string(forKey: MacSubtitleStylePreferences.textColorKey),
                backgroundColorHex: defaults.string(forKey: MacSubtitleStylePreferences.backgroundColorKey),
                positionRaw: defaults.string(forKey: MacSubtitleStylePreferences.positionKey),
                outlineWeightRaw: defaults.string(forKey: MacSubtitleStylePreferences.outlineWeightKey)
            )
        }
    }

    private var subtitleSelectionGeneration: UInt64 = 0
    private var isApplyingExternalSubtitleStyle = false
    private var lastObservedSubtitleDefaults = SubtitleStyleDefaultsSnapshot.capture()
    private var seekRequestGeneration: UInt64 = 0
    /// 与 `seekRequestGeneration` 对齐后才采纳引擎时间，避免被取消的 seek 把旧时间写回去。
    private var clockGateGeneration: UInt64 = 0
    private var vplayerEngine: MacVPlayerEngine?
    private var activeExternalSubtitleID: Int?
    private var activeEngineExternalSubtitleID: Int?
    private var embeddedSubtitleActive = false
    private var externalSubtitleTracks: [SubtitleTrackInfo] = []
    private var discChapters: [Chapter] = []
    private var discSegments: [MacVPlayerSegmentInput] = []
    private var playbackTimeOrigin: TimeInterval = 0
    private var qualityClockMode: QualityClockMode = .direct
    private var qualityClockCorrectUntil: CFAbsoluteTime = 0
    private var qualityClockFrozenAt: TimeInterval?
    private var qualityReloadID: UInt64 = 0
    private var programDuration: TimeInterval = 0
    private var clearQualityHoldOnFrame = false
    private var qualityHoldOpenedAt: CFAbsoluteTime?
    private var qualityReloadEngineEffect: QualityReloadEngineEffect = .none
    private var qualitySwitchTask: Task<Void, Never>?
    private var episodeLoadTask: Task<Void, Never>?
    private var episodeLoadGeneration: UInt64 = 0
    private let playerEpisodePageSize = 20
    private var remoteSeasonInfosByNumber: [Int: SeasonInfo] = [:]
    private var remoteSeasonPaging: [Int: SeasonPagingState] = [:]
    private var seasonLoadTokens: [Int: UUID] = [:]
    private var cachedLocalEpisodesForMerge: [MacPlayerEpisode] = []
    private var headerProviderCache: (@Sendable () async -> [String: String])?

    private struct SeasonPagingState {
        var nextStartIndex: Int = 0
        var totalCount: Int = 0
        var hasMore: Bool = false
        var isLoading: Bool = false
        var didLoadInitialPage: Bool = false
    }
    private let nowPlaying = MacNowPlayingController()
    private var lastNowPlayingPublish: CFAbsoluteTime = 0
    private var nowPlayingHeldElapsed: TimeInterval?
    private var nowPlayingHoldUntil: CFAbsoluteTime = 0
    private weak var connectionsViewModel: MacConnectionsViewModel?

#if DEBUG
    private var avPerformanceLoadStartedAt: CFAbsoluteTime?
    private var avPerformanceBufferingStartedAt: CFAbsoluteTime?
    private var avPerformanceBufferingCount = 0
    private var avPerformanceLastSampleAt: CFAbsoluteTime = 0
    private var avPerformanceFirstObservedTime: Double?
    private var avPerformanceDidLogFirstFrame = false
#endif

    private enum QualityClockMode {
        case direct
        case pending
        case relative
        case absolute
    }

    private enum QualityReloadEngineEffect {
        case none
        case paused
        case replaced
    }

    private static let externalSubtitleIDOffset = 10_000
    private static let qualityHoldTimeout: CFAbsoluteTime = 3
    private static let frameContext = CIContext()
    private static let frameMaxPixelWidth: CGFloat = 1920

    var usesVPlayer: Bool { activeEngineKind == .vplayer }
    var isInlinePreview: Bool { presentationMode == .inlinePreview }
    var itemForPresentation: MediaItem { item }
    var vplayerInstance: VPlayer? { usesVPlayer ? vplayerEngine?.player : nil }
    var currentMediaItem: MediaItem { item }
    var isLiveStream: Bool { item.isLiveStream }

    var isPictureInPictureSupported: Bool {
        if usesVPlayer {
            return vplayerEngine?.isPictureInPictureSupported ?? AVPictureInPictureController.isPictureInPictureSupported()
        }
        return avPictureInPicture.isSupported
    }

    var canTogglePictureInPicture: Bool {
        isPictureInPictureActive || isPictureInPicturePossible
    }

    var canSelectEpisode: Bool {
        !episodeGroups.isEmpty || isLoadingEpisodes
    }

    var selectedSeasonEpisodes: [MacPlayerEpisode] {
        let season = selectedEpisodeSeason ?? episodeGroups.first?.seasonNumber
        return episodeGroups.first { $0.seasonNumber == season }?.episodes ?? []
    }

    var hasMoreEpisodesInSelectedSeason: Bool {
        let season = selectedEpisodeSeason ?? episodeGroups.first?.seasonNumber
        guard let season, let paging = remoteSeasonPaging[season] else { return false }
        return paging.didLoadInitialPage && paging.hasMore
    }

    var selectedSeasonTotalCount: Int {
        let season = selectedEpisodeSeason ?? episodeGroups.first?.seasonNumber
        guard let season else { return 0 }
        let remoteTotal = remoteSeasonPaging[season]?.totalCount ?? 0
        return max(remoteTotal, selectedSeasonEpisodes.count)
    }

    var availableVideoQualities: [PlaybackVideoQuality] {
        PlaybackVideoQuality.allCases.filter { quality in
            quality == .original || quality.isAvailable(sourceHeight: item.videoHeight)
        }
    }

    var previousPlayableEpisode: MacPlayerEpisode? {
        guard let current = currentEpisode else { return nil }
        if remoteSeriesID != nil,
           let seasonGroup = episodeGroups.first(where: { $0.seasonNumber == current.seasonNumber }) {
            let sorted = seasonGroup.episodes.sorted(by: episodeSortPredicate)
            if let idx = sorted.firstIndex(where: { $0.id == current.id }), idx > 0 {
                return sorted[idx - 1]
            }
            // 本季第一集：若上一季尚未加载完整，禁止跨过未加载集数跳到局部缓存集
            if let sIdx = episodeGroups.firstIndex(where: { $0.seasonNumber == current.seasonNumber }), sIdx > 0 {
                let prevSeason = episodeGroups[sIdx - 1]
                let prevPaging = remoteSeasonPaging[prevSeason.seasonNumber]
                if prevPaging?.didLoadInitialPage != true || prevPaging?.hasMore == true {
                    return nil
                }
            }
        }
        return previousEpisode(before: current)
    }

    var nextPlayableEpisode: MacPlayerEpisode? {
        guard let current = currentEpisode else { return nil }
        if remoteSeriesID != nil,
           let seasonGroup = episodeGroups.first(where: { $0.seasonNumber == current.seasonNumber }) {
            let sorted = seasonGroup.episodes.sorted(by: episodeSortPredicate)
            if let idx = sorted.firstIndex(where: { $0.id == current.id }), idx + 1 < sorted.count {
                return sorted[idx + 1]
            }
            // 本季已加载列表的最后一集：若本季仍有后续分页，等待翻页而不是跳到下一季
            if remoteSeasonPaging[current.seasonNumber]?.hasMore == true {
                return nil
            }
            if let sIdx = episodeGroups.firstIndex(where: { $0.seasonNumber == current.seasonNumber }),
               sIdx + 1 < episodeGroups.count {
                let nextSeason = episodeGroups[sIdx + 1]
                if remoteSeasonPaging[nextSeason.seasonNumber]?.didLoadInitialPage != true {
                    return nil
                }
            }
        }
        return nextEpisode(after: current)
    }

    var canGoPreviousEpisode: Bool {
        if previousPlayableEpisode != nil { return true }
        guard let current = currentEpisode,
              remoteSeriesID != nil,
              let seasonIdx = episodeGroups.firstIndex(where: { $0.seasonNumber == current.seasonNumber }),
              seasonIdx > 0 else {
            return false
        }
        let prevSeason = episodeGroups[seasonIdx - 1]
        return !prevSeason.episodes.isEmpty
            || remoteSeasonPaging[prevSeason.seasonNumber]?.didLoadInitialPage == false
    }

    var canGoNextEpisode: Bool {
        if nextPlayableEpisode != nil { return true }
        guard let current = currentEpisode, remoteSeriesID != nil else { return false }
        if remoteSeasonPaging[current.seasonNumber]?.hasMore == true {
            return true
        }
        guard let seasonIdx = episodeGroups.firstIndex(where: { $0.seasonNumber == current.seasonNumber }),
              seasonIdx + 1 < episodeGroups.count else {
            return false
        }
        let nextSeason = episodeGroups[seasonIdx + 1]
        return !nextSeason.episodes.isEmpty
            || remoteSeasonPaging[nextSeason.seasonNumber]?.didLoadInitialPage == false
    }

    var canSkipIntro: Bool {
        guard let introWindow, !isLiveStream else { return false }
        return introWindow.contains(timeline.currentTime)
    }

    var hasManualIntroMark: Bool {
        IntroSkipStore.manualEnd(for: IntroSkipStore.mediaKey(for: item)) != nil
    }

    var playerDisplayTitle: String {
        item.mediaType == .tvEpisode ? (item.showTitle ?? item.title) : item.displayTitle
    }

    var playerTechnicalBadge: String? {
        let tags = MediaCapabilityTags.displayTags(
            contentRating: nil,
            width: item.videoWidth,
            height: item.videoHeight,
            dynamicRange: item.dynamicRange,
            audioTracks: audioTracks,
            fileName: [item.originalFileName, item.title, item.fileURL.lastPathComponent]
                .compactMap { $0 }
                .joined(separator: " ")
        )
        let filtered = tags.filter { !$0.isEmpty }
        guard !filtered.isEmpty else { return nil }
        return filtered.prefix(2).joined(separator: " · ")
    }

    private var engineHasRenderedVideoFrame: Bool {
        if usesVPlayer {
            return vplayerEngine?.hasRenderedVideoFrame ?? false
        }
        return avHasRenderedFrame || lastFrameBuffer != nil
    }

    init(item: MediaItem, startPosition: TimeInterval = 0, mode: MacPlaybackPresentationMode = .fullScreen) {
        self.item = item
        self.initialStartPosition = startPosition
        self.presentationMode = mode
        self.isMuted = (mode == .inlinePreview)
        self.volume = mode == .inlinePreview ? 0 : 0.7
        self.player = AVPlayer()
        let savedRate = UserDefaults.standard.object(forKey: "playback.defaultRate") as? Double ?? 1.0
        config.playbackRate = PlayerConfig.clampedRate(Float(savedRate))
        if mode == .inlinePreview {
            config.scaleMode = .fill
        }
        player.volume = Float(volume)
        legibleHandler.onSubtitle = { [weak self] text in
            Task { @MainActor in
                guard let self, self.embeddedSubtitleActive, self.activeExternalSubtitleID == nil else { return }
                self.currentSubtitleContent = text.map { MacSubtitleContent(text: $0) }
            }
        }
        setupPlaybackObservers()
        setupAVPictureInPictureObservers()
    }

    func onAppear(modelContext: ModelContext, connectionsViewModel: MacConnectionsViewModel) async {
        self.modelContext = modelContext
        self.connectionsViewModel = connectionsViewModel
        if isInlinePreview {
            promoteToFullScreen()
        } else if hasPreparedPlayback, !didCompleteFullScreenSetup {
            completeFullScreenPromotionIfNeeded()
        }
        if !hasStartedLoadPipeline {
            hasStartedLoadPipeline = true
            do {
                try await loadAndPlayCurrentItem()
            } catch is CancellationError {
                return
            } catch let error as MacPlayerPlaybackError {
                guard !didCleanup else { return }
                alertMessage = error.localizedDescription
                playbackState = .error(error.localizedDescription)
                return
            } catch {
                guard !didCleanup else { return }
                VanmoLogger.player.error("[MacPlayerVM] load failed: \(error.localizedDescription)")
                if activeEngineKind == .vplayer {
                    alertMessage = MacPlayerPlaybackError.ffmpegLoadFailed(error.localizedDescription).localizedDescription
                }
                playbackState = .error(error.localizedDescription)
                return
            }
        }
        await loadEpisodesIfNeeded(modelContext: modelContext)
    }

    func startInlinePreview(modelContext: ModelContext, connectionsViewModel: MacConnectionsViewModel) async {
        self.modelContext = modelContext
        self.connectionsViewModel = connectionsViewModel
        hasStartedLoadPipeline = true
        do {
            try await loadAndPlayCurrentItem()
        } catch is CancellationError {
            return
        } catch let error as MacPlayerPlaybackError {
            guard !didCleanup else { return }
            if isInlinePreview {
                VanmoLogger.player.info("[MacPlayerVM] inline preview failed silently: \(error.localizedDescription)")
                stopActiveEngines()
            } else {
                alertMessage = error.localizedDescription
            }
            playbackState = .error(error.localizedDescription)
        } catch {
            guard !didCleanup else { return }
            if isInlinePreview {
                VanmoLogger.player.info("[MacPlayerVM] inline preview failed silently: \(error.localizedDescription)")
                stopActiveEngines()
            } else {
                VanmoLogger.player.error("[MacPlayerVM] promoted load failed: \(error.localizedDescription)")
                if activeEngineKind == .vplayer {
                    alertMessage = MacPlayerPlaybackError.ffmpegLoadFailed(error.localizedDescription).localizedDescription
                }
            }
            playbackState = .error(error.localizedDescription)
        }
    }

    func stopInlinePreview() {
        cleanup()
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        if muted {
            if volume > 0.01 {
                lastActiveVolume = volume
            }
            isMuted = true
            setVolume(0)
        } else {
            isMuted = false
            setVolume(max(lastActiveVolume, 0.2))
        }
    }

    func promoteToFullScreen() {
        guard isInlinePreview else { return }
        var loaded = MacSubtitleStylePreferences.load()
        loaded.verticalPadding = subtitleStyle.verticalPadding
        isApplyingExternalSubtitleStyle = true
        subtitleStyle = loaded
        isApplyingExternalSubtitleStyle = false
        lastObservedSubtitleDefaults = .capture()
        presentationMode = .fullScreen
        setScaleMode(.fit)
        setMuted(false)
        vplayerEngine?.setPictureInPictureAllowed(true)
        if !usesVPlayer {
            avPlayerSurfaceRevision &+= 1
        }
        if hasPreparedPlayback, !didCompleteFullScreenSetup {
            completeFullScreenPromotionIfNeeded()
        }
    }

    private func completeFullScreenPromotionIfNeeded() {
        guard !isInlinePreview, hasPreparedPlayback, !didCompleteFullScreenSetup else { return }
        didCompleteFullScreenSetup = true
        let generation = mediaGeneration
        startNowPlaying()
        preparePlaybackSession()
        playbackSession?.playbackURLDidChange(activePlaybackURL)
        let reportPosition = currentTime
        Task {
            guard generation == mediaGeneration else { return }
            await playbackSession?.started(position: reportPosition)
        }
        if let originalURL = directPlaybackURL {
            scheduleExternalSubtitleDiscovery(
                for: originalURL,
                embeddedTracks: subtitleTracks.filter(\.isEmbedded),
                generation: generation
            )
        }
    }

    func cleanup() {
        guard !didCleanup else { return }
        didCleanup = true
#if DEBUG
        let hasPrefetch = prefetchRegistration != nil
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=cleanup platform=macos engine=\(self.usesVPlayer ? "vplayer" : "av", privacy: .public) prefetch=\(hasPrefetch, privacy: .public)")
#endif
        subtitleDiscoveryTask?.cancel()
        subtitleDiscoveryTask = nil
        externalSubtitleCueTask?.cancel()
        externalSubtitleCueTask = nil
        introMarkerTask?.cancel()
        introMarkerTask = nil
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        qualitySwitchTask?.cancel()
        qualitySwitchTask = nil
        episodeLoadTask?.cancel()
        episodeLoadTask = nil
        episodeLoadGeneration &+= 1
        qualityReloadID &+= 1
        mediaGeneration &+= 1
        seekRequestGeneration &+= 1

        scrubPreviewTask?.cancel()
        scrubPreviewTask = nil
        scrubPreviewLane.close()
        saveProgress()
        let stopPosition = currentTime
        let session = playbackSession
        playbackSession = nil
        Task {
            await session?.stopped(position: stopPosition)
        }
        stopActiveEngines()
        nowPlaying.stop()

        if let registration = prefetchRegistration {
            prefetchRegistration = nil
            let token = registration.token
            Task {
                await PrefetchProxy.shared.unregister(token: token)
            }
        }

        Task {
            await externalSubtitleManager.clear()
        }
    }

    /// 兜底：若播放窗口以任何方式被销毁而 `cleanup()` 未被调用，
    /// 释放时立即停止 AVPlayer；VPlayer 引擎由其自身 `deinit` 兜底释放。
    deinit {
        if !didCleanup {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    var progress: Double {
        timeline.progress
    }

    var remainingTime: TimeInterval {
        timeline.remainingTime
    }

    func togglePlayPause() {
        if usesVPlayer {
            toggleVPlayerPlayPause()
            return
        }

        switch playbackState {
        case .playing:
            player.pause()
            playbackState = .paused
            isPlaying = false
            publishNowPlaying(force: true)
            Task {
                await playbackSession?.progress(
                    position: currentTime,
                    isPaused: true,
                    event: .pause
                )
            }
        case .paused, .ended:
            if isAtEnd {
                replayFromBeginning()
            } else {
                player.rate = config.playbackRate
                playbackState = .playing
                isPlaying = true
                publishNowPlaying(force: true)
                Task {
                    await playbackSession?.progress(
                        position: currentTime,
                        isPaused: false,
                        event: .unpause
                    )
                }
            }
        default:
            if isAtEnd {
                replayFromBeginning()
            }
        }
    }

    func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    func togglePictureInPicture() {
        if usesVPlayer {
            _ = vplayerEngine?.togglePictureInPicture()
        } else {
            _ = avPictureInPicture.toggle()
        }
    }

    func stopPictureInPicture() {
        if usesVPlayer {
            vplayerEngine?.stopPictureInPicture()
        } else {
            avPictureInPicture.stop()
        }
    }

    func adjustVolume(by delta: Double) {
        setVolume(volume + delta)
    }

    private var isAtEnd: Bool {
        playbackState == .ended || (duration > 0 && currentTime >= max(duration - 0.5, 0))
    }

    private func replayFromBeginning() {
        if usesVPlayer {
            seekRequestGeneration &+= 1
            let generation = mediaGeneration
            let seekGeneration = seekRequestGeneration
            Task { [weak self] in
                guard let self else { return }
                await self.vplayerEngine?.seek(to: .zero)
                guard !Task.isCancelled,
                      self.mediaGeneration == generation,
                      self.seekRequestGeneration == seekGeneration else { return }
                self.vplayerEngine?.playbackRate = self.config.playbackRate
                self.vplayerEngine?.play()
                self.currentTime = 0
                self.clockGateGeneration = seekGeneration
                self.playbackState = .playing
                self.isPlaying = true
                self.publishNowPlaying(force: true)
                await self.playbackSession?.progress(
                    position: 0,
                    isPaused: false,
                    event: .unpause,
                    force: true
                )
            }
            return
        }

        player.pause()
        player.seek(to: .zero) { [weak self] finished in
            guard let self, finished else { return }
            Task { @MainActor in
                self.currentTime = 0
                self.player.rate = self.config.playbackRate
                self.playbackState = .playing
                self.isPlaying = true
                self.publishNowPlaying(force: true)
                await self.playbackSession?.progress(
                    position: 0,
                    isPaused: false,
                    event: .unpause,
                    force: true
                )
            }
        }
    }

    func seek(to progress: Double) {
        let clamped = min(max(progress, 0), 1)
        let targetDuration = programDuration > 0 ? programDuration : duration
        seek(toSeconds: targetDuration * clamped)
    }

    func updateScrub(to progress: Double) {
        let clamped = min(max(progress, 0), 1)
        let targetDuration = programDuration > 0 ? programDuration : duration
        let time = targetDuration * clamped
        scrubPreviewTime = time
        requestScrubPreview(at: time)
    }

    func commitScrub(to progress: Double) {
        scrubPreviewTask?.cancel()
        scrubPreviewTime = nil
        scrubPreviewImage = nil
        seek(to: progress)
        let targetDuration = programDuration > 0 ? programDuration : duration
        notePrefetchPlayheadIfNeeded(time: targetDuration * min(max(progress, 0), 1), force: true)
    }

    func clearScrubPreview() {
        scrubPreviewTask?.cancel()
        scrubPreviewTime = nil
        scrubPreviewImage = nil
    }

    func skip(by seconds: TimeInterval) {
        seek(toSeconds: currentTime + seconds)
    }

    func setVolume(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        volume = clamped
        if clamped > 0.01 {
            lastActiveVolume = clamped
            if isMuted {
                isMuted = false
            }
        }
        if usesVPlayer {
            vplayerEngine?.setVolume(Float(clamped))
        } else {
            player.volume = Float(clamped)
        }
    }

    func setRate(_ rate: Float) {
        let clamped = PlayerConfig.clampedRate(rate)
        config.playbackRate = clamped
        if usesVPlayer {
            vplayerEngine?.playbackRate = clamped
            if playbackState == .playing {
                vplayerEngine?.play()
            }
        } else if playbackState == .playing {
            player.rate = clamped
        }
        publishNowPlaying(force: true)
    }

    func cycleScaleMode() {
        let modes = VideoScaleMode.allCases
        let index = modes.firstIndex(of: config.scaleMode) ?? 0
        setScaleMode(modes[(index + 1) % modes.count])
    }

    func setScaleMode(_ mode: VideoScaleMode) {
        config.scaleMode = mode
        if usesVPlayer {
            vplayerEngine?.setScaleMode(mode)
        }
    }

    func selectAudioTrack(_ index: Int) {
        config.selectedAudioTrack = index
        Task { await applyAudioTrackSelection(index) }
    }

    func setSubtitleDelay(_ delay: TimeInterval) {
        let clamped = min(10, max(-10, delay))
        config.subtitleDelay = clamped
        let time = currentTime
        Task {
            await externalSubtitleManager.setDelay(clamped)
            if usesVPlayer {
                vplayerEngine?.setSubtitleDelay(clamped)
            }
            updateExternalSubtitle(at: time)
        }
    }

    func selectSubtitleTrack(_ index: Int?) {
        let generation = mediaGeneration
        subtitleSelectionGeneration &+= 1
        let selectionGeneration = subtitleSelectionGeneration
        Task { [weak self] in
            guard let self else { return }
            let applied = await self.applySubtitleSelection(
                index,
                generation: generation,
                selectionGeneration: selectionGeneration
            )
            guard applied,
                  self.isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return }
            self.config.selectedSubtitleTrack = index
            self.persistSubtitlePreference(for: index)
        }
    }

    func searchOnlineSubtitles() {
        guard !isSearchingOnlineSubtitles else { return }
        isSearchingOnlineSubtitles = true
        onlineSubtitleStatusMessage = nil

        Task { [weak self] in
            guard let self else { return }
            do {
                let results = try await OnlineSubtitleService.shared.search(for: self.item)
                self.onlineSubtitleResults = results
                self.onlineSubtitleStatusMessage = results.isEmpty ? L10n.tr("未找到匹配的在线字幕") : nil
                self.isSearchingOnlineSubtitles = false
            } catch {
                self.onlineSubtitleResults = []
                self.onlineSubtitleStatusMessage = error.localizedDescription
                self.isSearchingOnlineSubtitles = false
            }
        }
    }

    func downloadOnlineSubtitle(_ result: OnlineSubtitleResult) {
        guard !isDownloadingOnlineSubtitle else { return }
        isDownloadingOnlineSubtitle = true
        downloadingOnlineSubtitleID = result.id
        onlineSubtitleStatusMessage = nil

        Task { [weak self] in
            guard let self else { return }
            do {
                let localURL = try await OnlineSubtitleService.shared.download(result, for: self.item)
                let trackID = self.nextExternalSubtitleID()
                let track = SubtitleTrackInfo(
                    id: trackID,
                    language: result.language,
                    title: "在线 · \(result.provider) · \(result.title)",
                    isEmbedded: false,
                    fileURL: localURL
                )
                self.externalSubtitleTracks.append(track)
                self.subtitleTracks.append(track)
                self.isDownloadingOnlineSubtitle = false
                self.downloadingOnlineSubtitleID = nil
                self.onlineSubtitleStatusMessage = "已加载在线字幕：\(result.title)"
                self.selectSubtitleTrack(trackID)
            } catch {
                self.isDownloadingOnlineSubtitle = false
                self.downloadingOnlineSubtitleID = nil
                self.onlineSubtitleStatusMessage = error.localizedDescription
                self.alertMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Skip Intro & Chapters

    func skipIntro() {
        guard let introWindow else { return }
        seek(toSeconds: introWindow.end)
    }

    func markIntroEnd() {
        let end = max(currentTime, 1)
        let key = IntroSkipStore.mediaKey(for: item)
        IntroSkipStore.save(manualEnd: end, for: key)
        refreshIntroWindow(serverWindow: serverIntroWindow)
        showNotice(title: L10n.tr("已标记片头结束"), message: MacFormatters.playerTimestamp(end))
    }

    func clearManualIntroEnd() {
        let key = IntroSkipStore.mediaKey(for: item)
        IntroSkipStore.remove(for: key)
        refreshIntroWindow(serverWindow: serverIntroWindow)
        showNotice(title: L10n.tr("已清除片头标记"), message: nil)
    }

    func seekToChapter(_ chapter: Chapter) {
        seek(toSeconds: chapter.startTime.seconds)
    }

    func notifyAirPlayRoutesOpeningIfNeeded() {
        guard !supportsVideoAirPlay, !isLiveStream else { return }
        showNotice(
            title: L10n.tr("当前格式不支持视频投屏"),
            message: L10n.tr("仅支持音频输出或系统屏幕镜像")
        )
    }

    func showNotice(title: String, message: String?) {
        playerNotice = MacPlayerNotice(title: title, message: message)
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled, let self else { return }
            self.playerNotice = nil
        }
    }

    // MARK: - Quality Switching

    func setVideoQuality(_ quality: PlaybackVideoQuality) {
        let resolved = PlaybackVideoQuality.resolved(requested: quality, sourceHeight: item.videoHeight)
#if DEBUG
        let sourceHeight = item.videoHeight ?? 0
        VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualitySelect requested=\(quality.rawValue, privacy: .public) resolved=\(resolved.rawValue, privacy: .public) current=\(self.videoQuality.rawValue, privacy: .public) sourceHeight=\(sourceHeight, privacy: .public)")
#endif
        guard resolved != videoQuality || quality != PlaybackPreferences.videoQuality else {
#if DEBUG
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualitySkip reason=unchanged")
#endif
            return
        }
        videoQuality = resolved
        let generation = mediaGeneration
        qualityReloadID &+= 1
        let reloadID = qualityReloadID
        qualitySwitchTask?.cancel()
        qualitySwitchTask = Task { [weak self] in
            guard let self, !Task.isCancelled, reloadID == self.qualityReloadID else { return }
            let opened = await self.applyVideoQualitySelection(resolved, generation: generation, reloadID: reloadID)
            guard !Task.isCancelled, reloadID == self.qualityReloadID else { return }
            if opened {
                PlaybackPreferences.videoQuality = resolved
                self.syncDisplayedVideoQuality(requested: resolved)
            } else {
                await self.recoverAbandonedQualityReload(generation: generation, reloadID: reloadID)
                self.syncDisplayedVideoQuality(requested: PlaybackPreferences.videoQuality)
            }
        }
    }

    // MARK: - Episodes

    func playPreviousEpisode() async {
        if let previous = previousPlayableEpisode {
            await playEpisode(previous)
            return
        }
        guard let current = currentEpisode,
              remoteSeriesID != nil,
              let seasonIdx = episodeGroups.firstIndex(where: { $0.seasonNumber == current.seasonNumber }),
              seasonIdx > 0 else {
            return
        }
        let prevSeason = episodeGroups[seasonIdx - 1].seasonNumber
        let generation = episodeLoadGeneration
        if remoteSeasonPaging[prevSeason]?.didLoadInitialPage != true {
            guard await loadSeasonEpisodes(season: prevSeason, reset: true, generation: generation) else {
                if let fallbackPrev = previousEpisode(before: current) {
                    await playEpisode(fallbackPrev)
                }
                return
            }
        }
        var pagesRemaining = 25
        while remoteSeasonPaging[prevSeason]?.hasMore == true, pagesRemaining > 0, !didCleanup {
            let advanced = await loadSeasonEpisodes(season: prevSeason, reset: false, generation: generation)
            if !advanced { break }
            pagesRemaining -= 1
        }
        if let previous = previousPlayableEpisode ?? previousEpisode(before: current) {
            await playEpisode(previous)
        }
    }

    func playNextEpisode() async {
        if let next = nextPlayableEpisode {
            await playEpisode(next)
            return
        }
        guard let current = currentEpisode, remoteSeriesID != nil else { return }
        let generation = episodeLoadGeneration
        if remoteSeasonPaging[current.seasonNumber]?.hasMore == true {
            _ = await loadSeasonEpisodes(season: current.seasonNumber, reset: false, generation: generation)
            if let next = nextPlayableEpisode {
                await playEpisode(next)
                return
            }
        }
        if let seasonIdx = episodeGroups.firstIndex(where: { $0.seasonNumber == current.seasonNumber }),
           seasonIdx + 1 < episodeGroups.count {
            let nextSeason = episodeGroups[seasonIdx + 1].seasonNumber
            if remoteSeasonPaging[nextSeason]?.didLoadInitialPage != true {
                _ = await loadSeasonEpisodes(season: nextSeason, reset: true, generation: generation)
            }
            if let next = nextPlayableEpisode ?? nextEpisode(after: current) {
                await playEpisode(next)
            }
        }
    }

    func selectEpisodeSeason(_ season: Int) {
        selectedEpisodeSeason = season
        guard remoteSeriesID != nil else {
            isLoadingEpisodes = false
            isLoadingMoreEpisodes = false
            return
        }
        if remoteSeasonPaging[season]?.didLoadInitialPage == true {
            isLoadingEpisodes = false
            isLoadingMoreEpisodes = remoteSeasonPaging[season]?.isLoading ?? false
            return
        }
        episodeLoadTask?.cancel()
        seasonLoadTokens.removeAll()
        if var stale = remoteSeasonPaging[season] {
            stale.isLoading = false
            remoteSeasonPaging[season] = stale
        }
        isLoadingEpisodes = true
        isLoadingMoreEpisodes = false

        let generation = episodeLoadGeneration
        let shouldEnsureCurrent = (item.seasonNumber == season)
        episodeLoadTask = Task { [weak self] in
            await self?.loadSeasonEpisodes(
                season: season,
                reset: true,
                ensureCurrentItemVisible: shouldEnsureCurrent,
                generation: generation
            )
        }
    }

    func loadMoreEpisodesInSelectedSeason() async {
        guard let season = selectedEpisodeSeason ?? episodeGroups.first?.seasonNumber,
              remoteSeriesID != nil,
              !isLoadingEpisodes,
              let paging = remoteSeasonPaging[season],
              paging.didLoadInitialPage,
              paging.hasMore,
              !paging.isLoading else {
            return
        }
        _ = await loadSeasonEpisodes(season: season, reset: false, generation: episodeLoadGeneration)
    }

    func playEpisode(_ episode: MacPlayerEpisode) async {
        guard !didCleanup else { return }
        guard episode.id != currentEpisodeID else {
            return
        }

        saveProgress()
        didSaveProgress = false

        currentEpisodeID = episode.id
        selectedEpisodeSeason = episode.seasonNumber
        if let mediaItem = episode.mediaItem {
            item = mediaItem
        } else {
            item = makeMediaItem(from: episode)
        }
        didReportWatchedToServer = false

        mediaGeneration &+= 1
        let switchGeneration = mediaGeneration

        let stopPosition = currentTime
        let previousSession = playbackSession
        playbackSession = nil
        await previousSession?.stopped(position: stopPosition)
        guard !didCleanup, mediaGeneration == switchGeneration else { return }

        await unregisterPrefetchIfNeeded()
        guard !didCleanup, mediaGeneration == switchGeneration else { return }
        stopActiveEngines()

        do {
            try await loadAndPlayCurrentItem()
        } catch is CancellationError {
            return
        } catch let error as MacPlayerPlaybackError {
            VanmoLogger.player.error("[MacPlayerVM] episode switch failed: \(error.localizedDescription)")
            alertMessage = error.localizedDescription
            playbackState = .error(error.localizedDescription)
            nowPlaying.updateMetadata(title: playerDisplayTitle, subtitle: nowPlayingSubtitle, isLive: item.isLiveStream)
            publishNowPlaying(force: true)
        } catch {
            VanmoLogger.player.error("[MacPlayerVM] episode switch failed: \(error.localizedDescription)")
            if activeEngineKind == .vplayer {
                alertMessage = MacPlayerPlaybackError.ffmpegLoadFailed(error.localizedDescription).localizedDescription
            }
            playbackState = .error(error.localizedDescription)
            nowPlaying.updateMetadata(title: playerDisplayTitle, subtitle: nowPlayingSubtitle, isLive: item.isLiveStream)
            publishNowPlaying(force: true)
        }
    }

    // MARK: - Load & Play

    private func loadAndPlayCurrentItem() async throws {
        try throwIfInactive()
        subtitleDiscoveryTask?.cancel()
        subtitleDiscoveryTask = nil
        externalSubtitleCueTask?.cancel()
        externalSubtitleCueTask = nil
        introMarkerTask?.cancel()
        introMarkerTask = nil
        qualitySwitchTask?.cancel()
        qualitySwitchTask = nil
        qualityReloadID &+= 1
        let loadReloadID = qualityReloadID
        mediaGeneration &+= 1
        seekRequestGeneration &+= 1
        clockGateGeneration = seekRequestGeneration
        let generation = mediaGeneration
        resetPlaybackMetadata()
        stopActiveEngines()
        playbackState = .loading

        await unregisterPrefetchIfNeeded()
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        let resolvedURL = try await resolveSourcePlaybackURLIfNeeded(item.fileURL)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        let originalURL = try await resolveCloudDriveStreamURLIfNeeded(resolvedURL)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        discSegments = try await resolveLocalBDMVSegmentsIfNeeded(for: originalURL)
        let playbackURL = discSegments.first?.url ?? originalURL
        directPlaybackURL = playbackURL

        let resolvedQuality = PlaybackVideoQuality.resolved(
            requested: PlaybackPreferences.videoQuality,
            sourceHeight: item.videoHeight
        )
        videoQuality = resolvedQuality

        let resumeStartPosition = resolvedStartPosition()
        let qualified = await resolvedPlaybackURL(
            direct: playbackURL,
            quality: videoQuality,
            startTime: resumeStartPosition
        )
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        beginQualityClock(origin: qualified.timeOrigin)
        if item.duration > 1 {
            programDuration = item.duration
            duration = item.duration
        }

        let headerProvider = cloudDriveStreamingHeaderProvider()
        headerProviderCache = headerProvider

        let loadPlan = try await prepareLoadTarget(for: qualified.url, headerProvider: headerProvider, generation: generation)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        let loadURL = loadPlan.loadURL
        let loadHeaders = loadPlan.headers
        let startPosition: CMTime? = playbackTimeOrigin > 0 || resumeStartPosition <= 0
            ? nil
            : CMTime(seconds: resumeStartPosition, preferredTimescale: 600)
        let primeTime = playbackTimeOrigin > 1 ? playbackTimeOrigin : (startPosition?.seconds ?? 0)
        _ = await HlsTranscodePrimer.prime(playlistURL: loadURL, startTime: primeTime)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        playbackLoadURL = loadURL
        playbackLoadHeaders = loadHeaders

#if DEBUG
        let openSummary = PlaybackQualityStream.debugSummary(of: loadURL)
        VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityOpen quality=\(self.videoQuality.rawValue, privacy: .public) \(openSummary, privacy: .public)")
#endif

        var openedURL = loadURL
        var failedTranscodeURL: URL?
        do {
            try await openEngine(
                url: loadURL,
                headers: loadHeaders,
                startPosition: startPosition,
                generation: generation
            )
        } catch {
            guard generation == mediaGeneration else { return }
            if error is CancellationError { throw error }
            guard loadURL != playbackURL, Self.isTranscodePlaylist(loadURL) else { throw error }
            failedTranscodeURL = loadURL
            VanmoLogger.player.error("[MacPlayerVM] transcode open failed, falling back to direct url=\(playbackURL.safePlaybackLogDescription, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
#if DEBUG
            let nsError = error as NSError
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityResult result=fallbackDirect domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) path=\(playbackURL.safePlaybackLogDescription, privacy: .public)")
#endif
            playbackTimeOrigin = 0
            qualityClockMode = .direct
            let fallbackStart: CMTime? = resumeStartPosition > 0
                ? CMTime(seconds: resumeStartPosition, preferredTimescale: 600)
                : nil
            let fallbackPlan = try await prepareLoadTarget(for: playbackURL, headerProvider: headerProvider, generation: generation)
            try throwIfInactive()
            guard generation == mediaGeneration else { return }
            playbackLoadURL = fallbackPlan.loadURL
            playbackLoadHeaders = fallbackPlan.headers
            try await openEngine(
                url: fallbackPlan.loadURL,
                headers: fallbackPlan.headers,
                startPosition: fallbackStart,
                generation: generation
            )
            openedURL = fallbackPlan.loadURL
        }

        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        hasPreparedPlayback = true
        if playbackTimeOrigin == 0 {
            let engineSeconds = currentEngineSeconds()
            if engineSeconds.isFinite, engineSeconds > 0.1 {
                currentTime = engineSeconds
            } else if let startSeconds = startPosition?.seconds, startSeconds.isFinite, startSeconds > 0.1 {
                currentTime = startSeconds
            }
        }
        activePlaybackURL = openedURL
        supportsVideoAirPlay = !usesVPlayer && Self.supportsVideoAirPlay(for: openedURL)
        if qualityReloadID == loadReloadID {
            syncDisplayedVideoQuality(requested: resolvedQuality)
        }
        armQualityClockCorrection()

        audioTracks = await currentEngineAudioTracks()
        let embeddedTracks = await currentEngineSubtitleTracks()
        guard generation == mediaGeneration else { return }
        subtitleTracks = embeddedTracks
        if !isInlinePreview {
            await applyPreferredSubtitleIfNeeded(generation: generation)
            guard generation == mediaGeneration else { return }
        }

        startCurrentEnginePlayback()
        notePrefetchPlayheadIfNeeded(time: currentTime, force: true)
        loadChapters()

        if !isInlinePreview {
            didCompleteFullScreenSetup = true
            preparePlaybackSession()
            if let failedTranscodeURL {
                playbackSession?.trackUnsettledTranscode(failedTranscodeURL)
            }
            playbackSession?.playbackURLDidChange(activePlaybackURL)
            let reportPosition = currentTime > 0.1 ? currentTime : (startPosition?.seconds ?? 0)
            Task {
                guard generation == mediaGeneration else { return }
                await playbackSession?.started(position: reportPosition)
            }

            startNowPlaying()
            scheduleExternalSubtitleDiscovery(
                for: originalURL,
                embeddedTracks: embeddedTracks,
                generation: generation
            )
        }
    }

    private struct PreparedLoadTarget {
        let loadURL: URL
        let headers: [String: String]
    }

    private func prepareLoadTarget(
        for targetURL: URL,
        headerProvider: (@Sendable () async -> [String: String])?,
        generation: UInt64
    ) async throws -> PreparedLoadTarget {
        showsFullLocalCache = false
        await unregisterPrefetchIfNeeded()
        guard generation == mediaGeneration else { throw CancellationError() }

        if !discSegments.isEmpty || targetURL.isFileURL || Self.shouldBypassPrefetch(for: targetURL) {
            if !discSegments.isEmpty || targetURL.isFileURL {
                showsFullLocalCache = true
                cacheStart = 0
                cacheEnd = 1
            }
            if PrefetchConfig.isMediaServerPlaylist(targetURL) {
                VanmoLogger.player.info("[MacPlayerVM] media-server playlist, skip prefetch")
#if DEBUG
                VanmoLogger.prefetch.info("[Debug][Prefetch] event=skip reason=mediaServerPlaylist")
#endif
            }
            return PreparedLoadTarget(loadURL: targetURL, headers: [:])
        }

        if usesOfficialDownloadLink() {
            let headers = try await requireOfficialDownloadHeaders(headerProvider)
            guard generation == mediaGeneration else { throw CancellationError() }
            VanmoLogger.player.info("[MacPlayerVM] official download link, skip prefetch")
            return PreparedLoadTarget(loadURL: targetURL, headers: headers)
        }

        if let registration = await PrefetchProxy.shared.register(
            originalURL: targetURL,
            headerProvider: headerProvider
        ) {
            try throwIfInactive()
            guard generation == mediaGeneration else {
                await PrefetchProxy.shared.unregister(token: registration.token)
                throw CancellationError()
            }
            prefetchRegistration = registration
            VanmoLogger.player.info("[MacPlayerVM] using prefetch proxy for remote URL")
#if DEBUG
            Self.logMediaServerPrefetchRegistration(targetURL)
#endif
            return PreparedLoadTarget(loadURL: registration.url, headers: [:])
        }

        let headers = await headerProvider?() ?? [:]
        return PreparedLoadTarget(loadURL: targetURL, headers: headers)
    }

    private func openEngine(
        url: URL,
        headers: [String: String],
        startPosition: CMTime?,
        generation: UInt64
    ) async throws {
        let targetKind: MacPlayerEngineKind = !discSegments.isEmpty
            ? .vplayer
            : MacPlayerEngineFactory.engineKind(for: url)
        switch targetKind {
        case .unsupportedDisc:
            throw MacPlayerPlaybackError.unsupportedDiscFormat
        case .vplayer:
            try await loadWithVPlayer(loadURL: url, headers: headers, startPosition: startPosition, generation: generation)
        case .avFoundation:
            try await loadWithAVPlayer(loadURL: url, headers: headers, startPosition: startPosition, generation: generation)
        }
    }

    private func loadWithAVPlayer(
        loadURL: URL,
        headers: [String: String],
        startPosition: CMTime?,
        generation: UInt64
    ) async throws {
        if usesVPlayer {
            vpCancellables.removeAll()
            vplayerEngine?.stopPictureInPicture()
            vplayerEngine?.stop()
            vplayerEngine = nil
        }
        scrubPreviewLane.close()
        activeEngineKind = .avFoundation
        avPlayerSurfaceRevision &+= 1
        avHasRenderedFrame = false
        isPictureInPictureActive = avPictureInPicture.isActive
        isPictureInPicturePossible = avPictureInPicture.isPossible
#if DEBUG
        avPerformanceLoadStartedAt = CFAbsoluteTimeGetCurrent()
        avPerformanceBufferingStartedAt = nil
        avPerformanceBufferingCount = 0
        avPerformanceLastSampleAt = 0
        avPerformanceFirstObservedTime = nil
        avPerformanceDidLogFirstFrame = false
#endif

        let (cleanURL, playerItem) = makeAVPlayerItem(url: loadURL, headers: headers)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        attachLegibleOutput(to: playerItem)
        attachFrameOutput(to: playerItem)

        let allowExternal = Self.supportsVideoAirPlay(for: cleanURL)
        player.allowsExternalPlayback = allowExternal
        if Self.isTranscodedPlaylist(cleanURL) {
            player.automaticallyWaitsToMinimizeStalling = true
        }
        player.volume = Float(volume)
        player.replaceCurrentItem(with: playerItem)
        playbackState = .loading

        if let startPosition, startPosition.seconds > 0.1 {
            pendingPrefetchStart = startPosition.seconds
            await player.seek(to: startPosition, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            pendingPrefetchStart = nil
        }

        try await waitForAVItemReady(playerItem)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        let assetDuration = try? await playerItem.asset.load(.duration)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        if let assetDuration, assetDuration.isNumeric, assetDuration.seconds > 0 {
            if playbackTimeOrigin <= 0 || programDuration <= assetDuration.seconds + 5 {
                duration = assetDuration.seconds
                if assetDuration.seconds > programDuration {
                    programDuration = assetDuration.seconds
                }
            }
        } else if item.duration > 0, duration <= 0 {
            duration = item.duration
        }

        setupItemObservers(for: playerItem)
        hasPreparedPlayback = true
    }

    private func loadWithVPlayer(
        loadURL: URL,
        headers: [String: String],
        startPosition: CMTime?,
        generation: UInt64
    ) async throws {
        if !usesVPlayer {
            if let timeObserver {
                player.removeTimeObserver(timeObserver)
                self.timeObserver = nil
            }
            avPictureInPicture.tearDown()
            player.pause()
            player.replaceCurrentItem(with: nil)
            legibleOutput = nil
            frameOutput = nil
            lastFrameBuffer = nil
            hlsRewriteLoader = nil
            itemCancellables.removeAll()
        }
        activeEngineKind = .vplayer
        isPictureInPictureActive = false
        isPictureInPicturePossible = false

        let engine = vplayerEngine ?? MacVPlayerEngine(pictureInPictureAllowed: !isInlinePreview)
        if vplayerEngine == nil {
            vplayerEngine = engine
            setupVPlayerObservers(for: engine)
        }
        let seekSeconds = startPosition?.seconds ?? 0
        pendingPrefetchStart = seekSeconds > 1 ? seekSeconds : nil
        engine.setVolume(Float(volume))
        engine.setScaleMode(config.scaleMode)

        playbackState = .loading

        do {
            if !discSegments.isEmpty {
                try await engine.load(
                    segments: discSegments,
                    startPosition: startPosition,
                    preserveLoadingStateUntilPlay: true
                )
            } else {
                try await engine.load(
                    url: loadURL,
                    headers: headers,
                    startPosition: startPosition,
                    isLiveStream: item.isLiveStream,
                    disablePersistentConnection: usesOfficialDownloadLink(),
                    preserveLoadingStateUntilPlay: true
                )
            }
        } catch {
            guard generation == mediaGeneration else { return }
            if error is CancellationError { throw error }
            throw MacPlayerPlaybackError.ffmpegLoadFailed(error.localizedDescription)
        }

        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        hasPreparedPlayback = true
        if engine.duration.seconds > 0 {
            duration = engine.duration.seconds
            if engine.duration.seconds > programDuration {
                programDuration = engine.duration.seconds
            }
        } else if item.duration > 0, duration <= 0 {
            duration = item.duration
        }
    }

    private func currentEngineSeconds() -> TimeInterval {
        if usesVPlayer {
            return vplayerEngine?.player.currentTime ?? 0
        }
        return player.currentTime().seconds
    }

    private func currentEngineAudioTracks() async -> [AudioTrackInfo] {
        if usesVPlayer {
            return await vplayerEngine?.availableAudioTracks() ?? []
        }
        guard let playerItem = player.currentItem else { return [] }
        return await availableAudioTracks(for: playerItem)
    }

    private func currentEngineSubtitleTracks() async -> [SubtitleTrackInfo] {
        if usesVPlayer {
            return await vplayerEngine?.availableSubtitleTracks() ?? []
        }
        guard let playerItem = player.currentItem else { return [] }
        return await availableSubtitleTracks(for: playerItem)
    }

    private func startCurrentEnginePlayback() {
        if usesVPlayer {
            vplayerEngine?.playbackRate = config.playbackRate
            vplayerEngine?.play()
        } else {
            player.rate = config.playbackRate
        }
        isPlaying = config.playbackRate > 0
        if config.playbackRate > 0 {
            playbackState = .playing
        }
    }

    private func pauseCurrentEngine() {
        if usesVPlayer {
            vplayerEngine?.pause()
        } else {
            player.pause()
        }
        isPlaying = false
        playbackState = .paused
    }

    private func resolveLocalBDMVSegmentsIfNeeded(for url: URL) async throws -> [MacVPlayerSegmentInput] {
        discChapters = []
        guard MediaFormatProbe.isDiscImage(url) else { return [] }
        guard url.isFileURL, url.pathExtension.lowercased() != "iso" else {
            throw MacPlayerPlaybackError.unsupportedDiscFormat
        }
        if url.pathExtension.lowercased() == "m2ts" {
            return []
        }
        let parser = BDMVPlaylistParser()
        let structure = try await parser.parseStructure(at: url)
        guard let playlist = structure.mainPlaylist, !playlist.segments.isEmpty else {
            throw MacPlayerPlaybackError.fileNotAccessible(L10n.tr("原盘解析失败：未找到可播放的原盘片段"))
        }
        discChapters = Self.chapters(from: playlist)
        let standardized = url.standardizedFileURL
        let components = standardized.pathComponents
        let bdmvRoot: URL?
        if let index = components.lastIndex(where: { $0.uppercased() == "BDMV" }) {
            bdmvRoot = URL(fileURLWithPath: NSString.path(withComponents: Array(components[0...index])), isDirectory: true)
        } else {
            bdmvRoot = standardized.lastPathComponent.uppercased() == "BDMV" ? standardized : nil
        }
        guard let root = bdmvRoot else {
            throw MacPlayerPlaybackError.fileNotAccessible(L10n.tr("原盘解析失败：无法定位 BDMV 根目录"))
        }
        let bdmvParent = root.deletingLastPathComponent()
        return playlist.segments.map { segment in
            MacVPlayerSegmentInput(
                url: bdmvParent.appendingPathComponent(segment.relativePath),
                duration: segment.duration > 0 ? segment.duration : nil
            )
        }
    }

    private static func chapters(from playlist: DiscPlaylist) -> [Chapter] {
        let sorted = playlist.chapters.sorted { $0.startTime < $1.startTime }
        guard !sorted.isEmpty else { return [] }
        return sorted.enumerated().map { offset, chapter in
            let end: TimeInterval = if offset + 1 < sorted.count {
                sorted[offset + 1].startTime
            } else {
                playlist.duration
            }
            return Chapter(
                id: chapter.index,
                title: L10n.tr("章节 %d", offset + 1),
                startTime: CMTime(seconds: chapter.startTime, preferredTimescale: 600),
                endTime: CMTime(seconds: max(end, chapter.startTime), preferredTimescale: 600)
            )
        }
    }

    private func scheduleExternalSubtitleDiscovery(
        for videoURL: URL,
        embeddedTracks: [SubtitleTrackInfo],
        generation: UInt64
    ) {
        subtitleDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            let tracks = await discoverExternalSubtitleTracks(for: videoURL)
            guard !Task.isCancelled, generation == mediaGeneration else { return }
            externalSubtitleTracks = tracks
            subtitleTracks = subtitleTracks.filter(\.isEmbedded) + tracks
            await applyPreferredSubtitleIfNeeded(generation: generation)
            guard !Task.isCancelled, generation == mediaGeneration else { return }
            VanmoLogger.subtitle.info(
                "[MacPlayerVM] asynchronous external subtitle discovery completed count=\(tracks.count)"
            )
        }
    }

    private func resolvedStartPosition() -> TimeInterval {
        PlaybackProgressPersistence.resolveStartPosition(
            for: item,
            explicitStart: currentEpisodeID == nil ? initialStartPosition : 0,
            in: modelContext
        )
    }

    private func stopActiveEngines() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        legibleOutput = nil
        frameOutput = nil
        lastFrameBuffer = nil
        avHasRenderedFrame = false
        hlsRewriteLoader = nil
        itemCancellables.removeAll()
        vpCancellables.removeAll()
        scrubPreviewLane.close()
        avPictureInPicture.tearDown()
        vplayerEngine?.stopPictureInPicture()
        vplayerEngine?.stop()
        vplayerEngine = nil
        isPictureInPictureActive = false
        isPictureInPicturePossible = false
    }

    private func toggleVPlayerPlayPause() {
        guard let vplayerEngine else { return }
        switch playbackState {
        case .playing:
            vplayerEngine.pause()
            playbackState = .paused
            isPlaying = false
            publishNowPlaying(force: true)
            Task {
                await playbackSession?.progress(
                    position: currentTime,
                    isPaused: true,
                    event: .pause
                )
            }
        case .paused, .ended:
            if isAtEnd {
                replayFromBeginning()
            } else {
                vplayerEngine.playbackRate = config.playbackRate
                vplayerEngine.play()
                playbackState = .playing
                isPlaying = true
                publishNowPlaying(force: true)
                Task {
                    await playbackSession?.progress(
                        position: currentTime,
                        isPaused: false,
                        event: .unpause
                    )
                }
            }
        default:
            if isAtEnd {
                replayFromBeginning()
            }
        }
    }

    private func setupVPlayerObservers(for engine: MacVPlayerEngine) {
        vpCancellables.removeAll()

        engine.statePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                playbackState = state
                switch state {
                case .playing:
                    isPlaying = true
                    if engine.hasRenderedVideoFrame {
                        hasRenderedFrame = true
                    }
                case .paused, .ended, .error:
                    isPlaying = false
                case .buffering:
                    break
                default:
                    break
                }
                publishNowPlaying(force: true)
                if case .ended = state {
                    handlePlaybackEnded()
                }
            }
            .store(in: &vpCancellables)

        engine.currentTimePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] time in
                guard let self else { return }
                let raw = time.seconds
                guard raw.isFinite, !raw.isNaN else { return }
                if self.clockGateGeneration != self.seekRequestGeneration {
                    guard abs(raw + self.playbackTimeOrigin - self.currentTime) < 1.5 else { return }
                    self.clockGateGeneration = self.seekRequestGeneration
                }
                if let frozen = self.qualityClockFrozenAt {
                    self.currentTime = frozen
                    return
                }
                self.reconcileQualityClock(engineTime: raw)
                let absolute = raw + self.playbackTimeOrigin
                self.currentTime = absolute
                self.clearQualityHoldIfReady(engineTime: raw)
                self.updateExternalSubtitle(at: absolute)
                if let held = self.nowPlayingHeldElapsed, abs(absolute - held) < 1.5 {
                    self.nowPlayingHeldElapsed = nil
                }
                self.publishNowPlaying(force: false)
                self.reportPlaybackTimeUpdate(at: absolute)
                self.notePrefetchPlayheadIfNeeded(time: absolute)
            }
            .store(in: &vpCancellables)

        engine.durationPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] time in
                guard let self, time.seconds.isFinite, time.seconds > 0 else { return }
                if self.playbackTimeOrigin > 0, self.programDuration > time.seconds + 5 {
                    return
                }
                self.duration = time.seconds
                if time.seconds > self.programDuration {
                    self.programDuration = time.seconds
                }
                self.publishNowPlaying(force: true)
                self.notePrefetchPlayheadIfNeeded(time: self.currentTime, force: true)
            }
            .store(in: &vpCancellables)

        engine.bufferProgressPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] progress in
                guard let self, self.prefetchRegistration == nil, !self.showsFullLocalCache else { return }
                let start = self.duration > 0 ? min(max(self.currentTime / self.duration, 0), 1) : 0
                self.cacheStart = start
                self.cacheEnd = max(start, min(1, progress))
            }
            .store(in: &vpCancellables)

        engine.subtitleContentPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] content in
                guard let self, embeddedSubtitleActive, activeExternalSubtitleID == nil else { return }
                currentSubtitleContent = content
            }
            .store(in: &vpCancellables)

        engine.renderRevisionPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] revision in
                self?.vplayerRenderRevision = revision
            }
            .store(in: &vpCancellables)

        engine.surfaceSyncPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] revision in
                guard let self else { return }
                self.vplayerSurfaceSyncRevision = revision
                if self.vplayerEngine?.hasRenderedVideoFrame == true {
                    self.hasRenderedFrame = true
                }
            }
            .store(in: &vpCancellables)

        engine.pictureInPictureActivePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] isActive in
                self?.isPictureInPictureActive = isActive
            }
            .store(in: &vpCancellables)

        engine.pictureInPicturePossiblePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] isPossible in
                self?.isPictureInPicturePossible = isPossible
            }
            .store(in: &vpCancellables)
    }

    private func setupAVPictureInPictureObservers() {
        avPictureInPicture.$isActive
            .receive(on: RunLoop.main)
            .sink { [weak self] isActive in
                guard let self, !self.usesVPlayer else { return }
                self.isPictureInPictureActive = isActive
            }
            .store(in: &cancellables)

        avPictureInPicture.$isPossible
            .receive(on: RunLoop.main)
            .sink { [weak self] isPossible in
                guard let self, !self.usesVPlayer else { return }
                self.isPictureInPicturePossible = isPossible
            }
            .store(in: &cancellables)
    }

    private func clearQualityHoldIfReady(engineTime: TimeInterval) {
        guard clearQualityHoldOnFrame, engineTime > 0.2, let openedAt = qualityHoldOpenedAt else { return }
        let rendered = engineHasRenderedVideoFrame
        let timedOut = CFAbsoluteTimeGetCurrent() - openedAt > Self.qualityHoldTimeout
        if rendered || timedOut {
            qualityHoldImage = nil
            clearQualityHoldOnFrame = false
            qualityHoldOpenedAt = nil
#if DEBUG
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityHoldCleared engineTime=\(engineTime, privacy: .public) rendered=\(rendered, privacy: .public)")
#endif
        }
    }

    private func notePrefetchPlayheadIfNeeded(time: TimeInterval, force: Bool = false) {
        guard let token = prefetchRegistration?.token, duration > 1 else { return }
        let resolved = PrefetchResumePlayhead.resolve(reported: time, pendingStart: pendingPrefetchStart)
        pendingPrefetchStart = resolved.pendingStart
        let playhead = resolved.time
        if !force, abs(playhead - lastPrefetchNoteTime) < 1 { return }
        lastPrefetchNoteTime = playhead
#if DEBUG
        if abs(playhead - time) > 0.001 {
            VanmoLogger.prefetch.info(
                "[Debug][Prefetch] event=resumePlayhead time=\(playhead, privacy: .public) reported=\(time, privacy: .public)"
            )
        }
#endif
        let fraction = min(max(playhead / duration, 0), 1)
        let mediaDuration = duration
        Task {
            await PrefetchProxy.shared.notePlayhead(
                token: token,
                fraction: fraction,
                duration: mediaDuration
            )
            let span = await PrefetchProxy.shared.cacheSpan(for: token)
            guard self.prefetchRegistration?.token == token else { return }
            self.cacheStart = span.startFraction
            self.cacheEnd = span.endFraction
        }
    }

    private func requestScrubPreview(at time: TimeInterval) {
        scrubPreviewTask?.cancel()
        guard let url = playbackLoadURL else { return }
        if usesVPlayer {
            guard discSegments.isEmpty else { return }
            scrubPreviewLane.onFrame = { [weak self] image in
                self?.scrubPreviewImage = image
            }
            scrubPreviewLane.request(at: time, url: url, headers: playbackLoadHeaders)
            return
        }
        let targetTime = max(0, time - playbackTimeOrigin)
        scrubPreviewTask = Task { [weak self] in
            let image = await Self.previewImage(at: targetTime, url: url)
            guard !Task.isCancelled else { return }
            self?.scrubPreviewImage = image
        }
    }

    private static func previewImage(at time: TimeInterval, url: URL) async -> NSImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let requested = CMTime(seconds: max(0, time), preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: requested).image else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private func resetPlaybackMetadata() {
        hasPreparedPlayback = false
        hasRenderedFrame = false
        didCompleteFullScreenSetup = false
        currentTime = 0
        duration = 0
        playbackTimeOrigin = 0
        qualityClockMode = .direct
        qualityClockCorrectUntil = 0
        qualityClockFrozenAt = nil
        programDuration = 0
        qualityHoldImage = nil
        clearQualityHoldOnFrame = false
        qualityHoldOpenedAt = nil
        qualityReloadEngineEffect = .none
        supportsVideoAirPlay = false
        cacheStart = 0
        cacheEnd = 0
        showsFullLocalCache = false
        lastPrefetchNoteTime = -.infinity
        pendingPrefetchStart = nil
        scrubPreviewTime = nil
        scrubPreviewImage = nil
        playbackLoadURL = nil
        playbackLoadHeaders = [:]
        directPlaybackURL = nil
        activePlaybackURL = nil
        audioTracks = []
        subtitleTracks = []
        chapters = []
        introWindow = nil
        serverIntroWindow = nil
        currentSubtitleContent = nil
        activeExternalSubtitleID = nil
        activeEngineExternalSubtitleID = nil
        subtitleSelectionGeneration &+= 1
        embeddedSubtitleActive = false
        discChapters = []
        discSegments = []
        externalSubtitleTracks = []
        onlineSubtitleResults = []
        onlineSubtitleStatusMessage = nil
        Task {
            await externalSubtitleManager.clear()
        }
    }

    // MARK: - AVPlayer Item Helpers & Frame Capture

    private func makeAVPlayerItem(url: URL, headers: [String: String]) -> (URL, AVPlayerItem) {
        let (cleanURL, baseOptions) = Self.assetURL(from: url, extraHeaders: headers)
        let wrappedURL = Self.wrappedPlaylistURL(cleanURL)
        let asset = AVURLAsset(url: wrappedURL, options: baseOptions)
        if wrappedURL.scheme == "vanmo-hls" {
            let loader = MacEmbyHlsResourceLoader()
            hlsRewriteLoader = loader
            asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        } else {
            hlsRewriteLoader = nil
        }
        let playerItem = AVPlayerItem(asset: asset)
        if !Self.isTranscodedPlaylist(cleanURL) {
            Self.assignVideoQuality(videoQuality, to: playerItem)
        }
        playerItem.appliesPerFrameHDRDisplayMetadata = !Self.isTranscodedPlaylist(cleanURL)
        return (cleanURL, playerItem)
    }

    private static func wrappedPlaylistURL(_ url: URL) -> URL {
        guard isTranscodedPlaylist(url) else { return url }
        var components = URLComponents()
        components.scheme = "vanmo-hls"
        components.host = "playlist"
        components.path = "/master.m3u8"
        var items = [URLQueryItem(name: "src", value: url.absoluteString)]
        let start = MacEmbyHlsResourceLoader.startTime(in: url)
        if start > 1 {
            items.append(URLQueryItem(name: "start", value: String(format: "%.3f", start)))
        }
        components.queryItems = items
        return components.url ?? url
    }

    private static func assetURL(from url: URL, extraHeaders: [String: String]) -> (URL, [String: Any]?) {
        var headers = extraHeaders
        var cleanURL = url
        if let user = url.user, !user.isEmpty {
            let password = url.password ?? ""
            let credential = "\(user):\(password)"
            let base64 = Data(credential.utf8).base64EncodedString()
            if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.user = nil
                components.password = nil
                cleanURL = components.url ?? url
            }
            headers["Authorization"] = "Basic \(base64)"
        }
        if headers.isEmpty || cleanURL.isFileURL {
            return (cleanURL, nil)
        }
        return (cleanURL, ["AVURLAssetHTTPHeaderFieldsKey": headers])
    }

    private static func isTranscodedPlaylist(_ url: URL?) -> Bool {
        guard let query = url?.query?.lowercased() else { return false }
        return query.contains("segmentcontainer") || query.contains("maxheight")
    }

    private static func isTranscodePlaylist(_ url: URL) -> Bool {
        url.path.lowercased().contains(".m3u8")
    }

    private static func assignVideoQuality(_ quality: PlaybackVideoQuality, to item: AVPlayerItem) {
        item.preferredMaximumResolution = quality.preferredMaximumResolution ?? .zero
        item.preferredPeakBitRate = quality.preferredPeakBitRate ?? 0
    }

    static func supportsVideoAirPlay(for url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return false }
        let ext = url.pathExtension.lowercased()
        if ["mp4", "m4v", "mov", "m3u8", "m3u"].contains(ext) {
            return true
        }
        return url.path.lowercased().contains(".m3u8")
    }

    private func attachLegibleOutput(to playerItem: AVPlayerItem) {
        legibleOutput = nil
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(legibleHandler, queue: .main)
        output.suppressesPlayerRendering = true
        playerItem.add(output)
        legibleOutput = output
    }

    private func attachFrameOutput(to playerItem: AVPlayerItem) {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        playerItem.add(output)
        frameOutput = output
        lastFrameBuffer = nil
        avHasRenderedFrame = false
    }

    private func refreshLastAVFrame() {
        guard let frameOutput, let playerItem = player.currentItem else { return }
        let time = playerItem.currentTime()
        guard frameOutput.hasNewPixelBuffer(forItemTime: time),
              let buffer = frameOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else {
            return
        }
        lastFrameBuffer = buffer
        avHasRenderedFrame = true
        hasRenderedFrame = true
    }

    private func currentAVFrameImage() -> NSImage? {
        refreshLastAVFrame()
        guard let buffer = lastFrameBuffer else { return nil }
        let source = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, Self.frameMaxPixelWidth / max(source.extent.width, 1))
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = Self.frameContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private func waitForAVItemReady(_ item: AVPlayerItem) async throws {
        switch item.status {
        case .readyToPlay:
            return
        case .failed:
            throw MacPlayerPlaybackError.ffmpegLoadFailed(item.error?.localizedDescription ?? L10n.tr("加载失败"))
        default:
            break
        }

        let gate = MacAVReadyContinuationGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                gate.arm(continuation)
                let cancellable = item.publisher(for: \.status)
                    .receive(on: DispatchQueue.main)
                    .sink { status in
                        switch status {
                        case .readyToPlay:
                            DispatchQueue.main.async {
                                gate.resume()
                            }
                        case .failed:
                            let message = item.error?.localizedDescription ?? L10n.tr("加载失败")
                            DispatchQueue.main.async {
                                gate.fail(MacPlayerPlaybackError.ffmpegLoadFailed(message))
                            }
                        default:
                            break
                        }
                    }
                gate.retain(cancellable)
            }
        } onCancel: {
            gate.fail(CancellationError())
        }
    }

    private func throwIfInactive() throws {
        try Task.checkCancellation()
        guard !didCleanup else { throw CancellationError() }
    }

    private func setupPlaybackObservers() {
        player.publisher(for: \.timeControlStatus)
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, !self.usesVPlayer, self.hasPreparedPlayback else { return }
                switch status {
                case .playing:
                    self.isPlaying = true
                    if self.playbackState != .ended {
                        self.playbackState = .playing
                    }
                    self.publishNowPlaying(force: true)
#if DEBUG
                    if let startedAt = self.avPerformanceBufferingStartedAt {
                        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                        self.avPerformanceBufferingStartedAt = nil
                        VanmoLogger.player.info("[Debug][PlaybackPerf] event=bufferingEnd platform=macos engine=av elapsedMs=\(elapsedMs, privacy: .public)")
                    }
#endif
                case .paused:
                    self.isPlaying = false
                    if self.playbackState != .ended {
                        self.playbackState = .paused
                    }
                    self.publishNowPlaying(force: true)
                case .waitingToPlayAtSpecifiedRate:
                    self.playbackState = .buffering
                    self.publishNowPlaying(force: true)
#if DEBUG
                    guard self.avPerformanceBufferingStartedAt == nil else { break }
                    self.avPerformanceBufferingStartedAt = CFAbsoluteTimeGetCurrent()
                    self.avPerformanceBufferingCount += 1
                    let bufferingCount = self.avPerformanceBufferingCount
                    VanmoLogger.player.info("[Debug][PlaybackPerf] event=bufferingStart platform=macos engine=av count=\(bufferingCount, privacy: .public)")
#endif
                @unknown default:
                    break
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let snapshot = SubtitleStyleDefaultsSnapshot.capture()
                guard snapshot != self.lastObservedSubtitleDefaults else { return }
                self.lastObservedSubtitleDefaults = snapshot
                var loaded = MacSubtitleStylePreferences.load()
                loaded.verticalPadding = self.subtitleStyle.verticalPadding
                guard loaded != self.subtitleStyle else { return }
                self.isApplyingExternalSubtitleStyle = true
                defer { self.isApplyingExternalSubtitleStyle = false }
                self.subtitleStyle = loaded
            }
            .store(in: &cancellables)
    }

    private func setupItemObservers(for playerItem: AVPlayerItem) {
        itemCancellables.removeAll()

        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: playerItem)
            .sink { [weak self] _ in
                self?.handlePlaybackEnded()
            }
            .store(in: &itemCancellables)

        playerItem.publisher(for: \.status)
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self else { return }
                if status == .readyToPlay {
                    self.refreshLastAVFrame()
#if DEBUG
                    if let startedAt = self.avPerformanceLoadStartedAt {
                        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                        VanmoLogger.player.info("[Debug][PlaybackPerf] event=ready platform=macos engine=av elapsedMs=\(elapsedMs, privacy: .public)")
                    }
#endif
                } else if status == .failed {
                    let message = playerItem.error?.localizedDescription ?? L10n.tr("加载失败")
                    self.playbackState = .error(message)
                    self.isPlaying = false
                    self.publishNowPlaying(force: true)
                }
            }
            .store(in: &itemCancellables)

        playerItem.publisher(for: \.loadedTimeRanges)
            .receive(on: RunLoop.main)
            .sink { [weak self] ranges in
                guard let self, self.duration > 0 else { return }
                guard self.prefetchRegistration == nil, !self.showsFullLocalCache else { return }
                let playhead = max(0, self.currentTime - self.playbackTimeOrigin)
                let match = ranges.first { range in
                    let value = range.timeRangeValue
                    let start = value.start.seconds
                    let end = start + value.duration.seconds
                    return playhead >= start - 0.25 && playhead <= end + 0.25
                }?.timeRangeValue ?? ranges.first?.timeRangeValue
                guard let first = match else { return }
                let start = (first.start.seconds + self.playbackTimeOrigin) / self.duration
                let end = (first.start.seconds + first.duration.seconds + self.playbackTimeOrigin) / self.duration
                self.cacheStart = min(max(start, 0), 1)
                self.cacheEnd = min(max(end, 0), 1)
            }
            .store(in: &itemCancellables)

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let raw = time.seconds
                guard raw.isFinite, !raw.isNaN else { return }
                self.refreshLastAVFrame()
                if !self.avHasRenderedFrame,
                   self.player.currentItem?.status == .readyToPlay,
                   self.playbackState == .playing,
                   raw > 0.02 {
                    self.avHasRenderedFrame = true
                    self.hasRenderedFrame = true
                }
                if self.clockGateGeneration != self.seekRequestGeneration {
                    guard abs(raw + self.playbackTimeOrigin - self.currentTime) < 1.5 else { return }
                    self.clockGateGeneration = self.seekRequestGeneration
                }
                if let frozen = self.qualityClockFrozenAt {
                    self.currentTime = frozen
                    return
                }
                self.reconcileQualityClock(engineTime: raw)
                let absolute = raw + self.playbackTimeOrigin
                self.currentTime = absolute
                if self.duration <= 0,
                   let itemDuration = self.player.currentItem?.duration.seconds,
                   itemDuration.isFinite, itemDuration > 0 {
                    self.duration = itemDuration
                    if itemDuration > self.programDuration {
                        self.programDuration = itemDuration
                    }
                }
                self.clearQualityHoldIfReady(engineTime: raw)
                self.updateExternalSubtitle(at: absolute)
                if let held = self.nowPlayingHeldElapsed, abs(absolute - held) < 1.5 {
                    self.nowPlayingHeldElapsed = nil
                }
                self.publishNowPlaying(force: false)
                self.reportPlaybackTimeUpdate(at: absolute)
                self.notePrefetchPlayheadIfNeeded(time: absolute)
#if DEBUG
                self.logAVPerformanceSampleIfNeeded(time: raw)
#endif
            }
        }
    }

#if DEBUG
    private func logAVPerformanceSampleIfNeeded(time: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        if !avPerformanceDidLogFirstFrame, time.isFinite {
            if let firstTime = avPerformanceFirstObservedTime {
                if time - firstTime > 0.1, player.timeControlStatus == .playing {
                    avPerformanceDidLogFirstFrame = true
                    let elapsedMs = avPerformanceLoadStartedAt.map { Int((now - $0) * 1_000) } ?? -1
                    VanmoLogger.player.info("[Debug][PlaybackPerf] event=firstFrame platform=macos engine=av elapsedMs=\(elapsedMs, privacy: .public)")
                }
            } else {
                avPerformanceFirstObservedTime = time
            }
        }
        guard now - avPerformanceLastSampleAt >= 5 else { return }
        avPerformanceLastSampleAt = now
        let bufferingCount = avPerformanceBufferingCount
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=sample platform=macos engine=av bufferingCount=\(bufferingCount, privacy: .public)")
    }
#endif

    private func handlePlaybackEnded() {
        playbackState = .ended
        isPlaying = false
        guard !isInlinePreview else { return }
        publishNowPlaying(force: true)
        saveProgress()

        Task {
            await playbackSession?.progress(
                position: currentTime,
                isPaused: true,
                event: .pause,
                force: true
            )
        }

        let autoPlayNext = UserDefaults.standard.object(forKey: "playback.autoPlay") as? Bool ?? true
        guard autoPlayNext, canGoNextEpisode else { return }

        Task {
            await playNextEpisode()
        }
    }

    private var currentEpisode: MacPlayerEpisode? {
        episodeGroups
            .flatMap(\.episodes)
            .first { $0.id == currentEpisodeID }
    }

    private func previousEpisode(before current: MacPlayerEpisode?) -> MacPlayerEpisode? {
        guard let current else { return nil }
        let all = episodeGroups.flatMap(\.episodes).sorted(by: episodeSortPredicate)
        guard let index = all.firstIndex(where: { $0.id == current.id }), index > 0 else {
            return nil
        }
        return all[index - 1]
    }

    private func nextEpisode(after current: MacPlayerEpisode?) -> MacPlayerEpisode? {
        guard let current else { return nil }
        let all = episodeGroups.flatMap(\.episodes).sorted(by: episodeSortPredicate)
        guard let index = all.firstIndex(where: { $0.id == current.id }), index + 1 < all.count else {
            return nil
        }
        return all[index + 1]
    }

    private func seek(toSeconds seconds: TimeInterval) {
        let limit = programDuration > 0 ? programDuration : duration
        let clamped = min(max(seconds, 0), max(limit, 0))
        seekRequestGeneration &+= 1
        let seekGeneration = seekRequestGeneration
        let itemGeneration = mediaGeneration
        nowPlayingHeldElapsed = clamped
        nowPlayingHoldUntil = CFAbsoluteTimeGetCurrent() + 3
        publishNowPlaying(force: true)

        if shouldReopenTranscode(at: clamped) {
            let resumePlayback = playbackState == .playing || playbackState == .buffering
            qualityClockFrozenAt = clamped
            currentTime = clamped
            qualityReloadID &+= 1
            let reloadID = qualityReloadID
            qualitySwitchTask?.cancel()
            qualitySwitchTask = Task { [weak self] in
                guard let self, !Task.isCancelled, reloadID == self.qualityReloadID else { return }
                let opened = await self.reopenTranscodedPlayback(
                    at: clamped,
                    generation: itemGeneration,
                    reloadID: reloadID
                )
                guard self.seekRequestGeneration == seekGeneration,
                      self.mediaGeneration == itemGeneration else { return }
                if !opened {
                    await self.recoverAbandonedQualityReload(
                        generation: itemGeneration,
                        reloadID: reloadID,
                        resumePlayback: resumePlayback
                    )
                } else if !resumePlayback {
                    self.pauseCurrentEngine()
                }
                if self.seekRequestGeneration == seekGeneration {
                    self.clockGateGeneration = seekGeneration
                }
            }
            return
        }

        let engineTime = max(0, clamped - playbackTimeOrigin)
        currentTime = clamped
        updateExternalSubtitle(at: clamped)

        if usesVPlayer {
            Task { [weak self] in
                guard let self else { return }
                await vplayerEngine?.seek(to: CMTime(seconds: engineTime, preferredTimescale: 600))
                guard seekRequestGeneration == seekGeneration,
                      mediaGeneration == itemGeneration else { return }
                clockGateGeneration = seekGeneration
                currentTime = clamped
                updateExternalSubtitle(at: clamped)
                publishNowPlaying(force: true)
                await playbackSession?.progress(
                    position: clamped,
                    isPaused: playbackState == .paused || playbackState == .ended,
                    event: .seek,
                    force: true
                )
            }
            return
        }

        player.seek(to: CMTime(seconds: engineTime, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.seekRequestGeneration == seekGeneration,
                      self.mediaGeneration == itemGeneration else { return }
                self.clockGateGeneration = seekGeneration
                self.publishNowPlaying(force: true)
                await self.playbackSession?.progress(
                    position: clamped,
                    isPaused: self.playbackState == .paused || self.playbackState == .ended,
                    event: .seek,
                    force: true
                )
            }
        }
    }

    // MARK: - Quality Reload & Clock Sync

    private func syncDisplayedVideoQuality(requested: PlaybackVideoQuality) {
        guard let openedURL = activePlaybackURL else {
            videoQuality = requested
            return
        }
        let shown = PlaybackVideoQuality.effective(requested: requested, openedURL: openedURL)
#if DEBUG
        if shown != requested {
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityDisplay requested=\(requested.rawValue, privacy: .public) shown=\(shown.rawValue, privacy: .public) reason=originalBitstream")
        }
#endif
        videoQuality = shown
    }

    private func resolvedPlaybackURL(
        direct: URL,
        quality: PlaybackVideoQuality,
        startTime: TimeInterval
    ) async -> (url: URL, timeOrigin: TimeInterval) {
        guard quality != .original,
              let connectionType = currentMediaServerType() else {
            return (direct, 0)
        }
        if !usesVPlayer, direct.path.lowercased().contains("m3u8") {
            return (direct, 0)
        }
        if connectionType == .emby || connectionType == .jellyfin, let itemID = item.serverId {
            if let transcoded = await EmbyTranscodeClient.transcodeURL(
                directURL: direct,
                itemID: itemID,
                quality: quality,
                startTime: startTime
            ) {
                return (transcoded, max(0, startTime))
            }
            return (direct, 0)
        }
        let transcoded = PlaybackQualityStream.playbackURL(
            directURL: direct,
            serverItemID: item.serverId,
            connectionType: connectionType,
            quality: quality,
            startTime: startTime
        )
        guard transcoded != direct else { return (direct, 0) }
        return (transcoded, max(0, startTime))
    }

    private func currentMediaServerType() -> ConnectionType? {
        try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext)?.type
    }

    private func applyVideoQualitySelection(
        _ quality: PlaybackVideoQuality,
        generation: UInt64,
        reloadID: UInt64
    ) async -> Bool {
        guard generation == mediaGeneration else { return false }
        if !usesVPlayer,
           directPlaybackURL?.path.lowercased().contains("m3u8") == true,
           let playerItem = player.currentItem {
            Self.assignVideoQuality(quality, to: playerItem)
            return true
        }
        guard let direct = directPlaybackURL, currentMediaServerType() != nil else {
#if DEBUG
            let hasDirect = directPlaybackURL != nil
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualitySkip reason=notServer hasDirect=\(hasDirect, privacy: .public)")
#endif
            return false
        }
        let position = currentTime
        let resolved = await resolvedPlaybackURL(direct: direct, quality: quality, startTime: position)
        let target = resolved.url
        guard quality == .original || Self.isTranscodePlaylist(target) else {
#if DEBUG
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualitySkip reason=noPlaylist quality=\(quality.rawValue, privacy: .public)")
#endif
            await resumeDetachedProxyIfNeeded()
            return false
        }
        let timeOrigin = resolved.timeOrigin
        let startPosition: CMTime? = timeOrigin > 0 || position <= 0
            ? nil
            : CMTime(seconds: position, preferredTimescale: 600)
        return await reloadPlaybackSource(
            url: target,
            startPosition: startPosition,
            timeOrigin: timeOrigin,
            generation: generation,
            reloadID: reloadID
        )
    }

    private func resumeDetachedProxyIfNeeded() async {
        guard let proxy = prefetchRegistration?.url, prefetchRegistration != nil else { return }
        guard playbackState != .playing else { return }
        let resumeTime = currentTime > 1 ? currentTime : pendingPrefetchStart
        let start = (resumeTime ?? 0) > 1
            ? CMTime(seconds: resumeTime ?? 0, preferredTimescale: 600)
            : nil
        do {
            try await openEngine(url: proxy, headers: [:], startPosition: start, generation: mediaGeneration)
            startCurrentEnginePlayback()
            qualityReloadEngineEffect = .none
        } catch {
            VanmoLogger.player.error("[MacPlayerVM] videoQuality resume proxy failed: \(error.localizedDescription)")
        }
    }

    private func shouldReopenTranscode(at time: TimeInterval) -> Bool {
        guard videoQuality != .original else { return false }
        guard let type = currentMediaServerType(), type == .emby || type == .jellyfin else { return false }
        guard activePlaybackURL?.path.lowercased().contains(".m3u8") == true else { return false }
        if playbackTimeOrigin > 0, time + 0.5 < playbackTimeOrigin { return true }
        return abs(time - currentTime) > 1
    }

    private func reopenTranscodedPlayback(
        at time: TimeInterval,
        generation: UInt64,
        reloadID: UInt64
    ) async -> Bool {
        guard generation == mediaGeneration,
              let direct = directPlaybackURL,
              currentMediaServerType() != nil else { return false }
        let resolved = await resolvedPlaybackURL(direct: direct, quality: videoQuality, startTime: time)
        let target = resolved.url
        let timeOrigin = resolved.timeOrigin
        let startPosition: CMTime? = timeOrigin > 0 || time <= 0
            ? nil
            : CMTime(seconds: time, preferredTimescale: 600)
        let opened = await reloadPlaybackSource(
            url: target,
            startPosition: startPosition,
            timeOrigin: timeOrigin,
            generation: generation,
            reloadID: reloadID,
            holdsFrame: false
        )
        if opened {
            syncDisplayedVideoQuality(requested: videoQuality)
        }
        return opened
    }

    private func reloadPlaybackSource(
        url: URL,
        startPosition: CMTime?,
        timeOrigin: TimeInterval,
        generation: UInt64,
        reloadID: UInt64? = nil,
        holdsFrame: Bool = true
    ) async -> Bool {
        guard generation == mediaGeneration else { return false }
        if let reloadID, reloadID != qualityReloadID || Task.isCancelled { return false }
        let previousURL = activePlaybackURL
        let previousOrigin = playbackTimeOrigin
        let previousWasProxy = previousURL.map { PrefetchConfig.isProxyURL($0) } ?? false

        if holdsFrame {
            let holdImage: NSImage? = usesVPlayer ? vplayerEngine?.currentThumbnail() : currentAVFrameImage()
            if let holdImage {
                qualityHoldImage = holdImage
                clearQualityHoldOnFrame = true
            }
#if DEBUG
            let holdSource = usesVPlayer ? "vplayer" : "av"
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityHoldFrame engine=\(holdSource, privacy: .public) captured=\(holdImage != nil, privacy: .public)")
#endif
        } else {
            qualityHoldImage = nil
            clearQualityHoldOnFrame = false
        }

        let frozen = timeOrigin > 0.5 ? timeOrigin : max(startPosition?.seconds ?? currentTime, 0)
        qualityClockFrozenAt = frozen
        currentTime = frozen
        pauseCurrentEngine()
        qualityReloadEngineEffect = .paused
        qualityHoldOpenedAt = nil
        if clearQualityHoldOnFrame {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard generation == mediaGeneration, !Task.isCancelled else { return false }
        if let reloadID, reloadID != qualityReloadID { return false }

        let mediaTime = timeOrigin > 1 ? timeOrigin : max(0, startPosition?.seconds ?? 0)
        let reportingSession = playbackSession
        var reportedURL = false
        defer {
            if !reportedURL { reportingSession?.trackUnsettledTranscode(url) }
        }

        do {
            qualityReloadEngineEffect = .replaced
            let detachProxy = prefetchRegistration != nil && url != prefetchRegistration?.url
            if detachProxy {
                stopActiveEngines()
            }
            if Self.isTranscodePlaylist(url) {
                _ = await HlsTranscodePrimer.prime(playlistURL: url, startTime: mediaTime)
            }
            try Task.checkCancellation()
            if detachProxy {
                await unregisterPrefetchIfNeeded()
            }
            let targetPlan: PreparedLoadTarget
            if PrefetchConfig.isProxyURL(url) {
                targetPlan = PreparedLoadTarget(loadURL: url, headers: [:])
            } else if shouldProxyPlayback(url) {
                targetPlan = try await prepareLoadTarget(for: url, headerProvider: headerProviderCache, generation: generation)
            } else {
                await unregisterPrefetchIfNeeded()
                let headers = usesOfficialDownloadLink() ? (await headerProviderCache?() ?? [:]) : [:]
                targetPlan = PreparedLoadTarget(loadURL: url, headers: headers)
            }
            if !Self.isTranscodePlaylist(targetPlan.loadURL) {
                _ = await HlsTranscodePrimer.prime(playlistURL: targetPlan.loadURL, startTime: mediaTime)
                try Task.checkCancellation()
            }
            playbackLoadURL = targetPlan.loadURL
            playbackLoadHeaders = targetPlan.headers
            try await openEngine(
                url: targetPlan.loadURL,
                headers: targetPlan.headers,
                startPosition: startPosition,
                generation: generation
            )
            guard generation == mediaGeneration, !Task.isCancelled else { return false }
            if let reloadID, reloadID != qualityReloadID { return false }

            qualityReloadEngineEffect = .none
            beginQualityClock(origin: timeOrigin)
            qualityClockFrozenAt = nil
            qualityHoldOpenedAt = CFAbsoluteTimeGetCurrent()
            activePlaybackURL = targetPlan.loadURL
            supportsVideoAirPlay = !usesVPlayer && Self.supportsVideoAirPlay(for: targetPlan.loadURL)
            playbackSession?.playbackURLDidChange(targetPlan.loadURL)
            reportedURL = true
            armQualityClockCorrection()
            startCurrentEnginePlayback()
            publishNowPlaying(force: true)
#if DEBUG
            let summary = PlaybackQualityStream.debugSummary(of: targetPlan.loadURL)
            VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityResult result=opened \(summary, privacy: .public)")
#endif
            await reattachTracksAfterReload(
                generation: generation,
                reloadID: reloadID,
                sameStreamLayout: !holdsFrame
            )
            return true
        } catch {
            if error is CancellationError, !Task.isCancelled { return false }
            let stale = Task.isCancelled
                || generation != mediaGeneration
                || (reloadID.map { $0 != qualityReloadID } ?? false)
            if stale {
                let superseded = reloadID.map { $0 != qualityReloadID } ?? false
                if !superseded, generation == mediaGeneration {
                    await resumeDetachedProxyIfNeeded()
                }
                return false
            }
            clearQualityHold()
            playbackTimeOrigin = previousOrigin
            qualityClockMode = previousOrigin > 0.5 ? .pending : .direct
            VanmoLogger.player.error("[MacPlayerVM] videoQuality reload failed: \(error.localizedDescription)")
            guard let previousURL, previousURL != url else { return false }
            reportingSession?.trackUnsettledTranscode(url)
            reportedURL = true
            let restoreTarget = previousWasProxy && prefetchRegistration == nil
                ? (directPlaybackURL ?? previousURL)
                : previousURL
            await restorePlayback(
                restoreTarget,
                origin: previousOrigin,
                generation: generation,
                reloadID: reloadID
            )
            return false
        }
    }

    private func shouldProxyPlayback(_ url: URL) -> Bool {
        if url.isFileURL || Self.shouldBypassPrefetch(for: url) || usesOfficialDownloadLink() {
            return false
        }
        switch url.scheme?.lowercased() {
        case "http", "https", "smb", "ftp", "sftp":
            return true
        default:
            return false
        }
    }

    private func clearQualityHold() {
        qualityHoldImage = nil
        clearQualityHoldOnFrame = false
        qualityHoldOpenedAt = nil
        qualityClockFrozenAt = nil
        qualityReloadEngineEffect = .none
    }

    private func restorePlayback(
        _ previousURL: URL,
        origin previousOrigin: TimeInterval,
        generation: UInt64,
        reloadID: UInt64?
    ) async {
        let restoreURL = PrefetchConfig.isProxyURL(previousURL) && prefetchRegistration == nil
            ? (directPlaybackURL ?? previousURL)
            : previousURL
        let restoreStart: CMTime? = previousOrigin > 0
            ? nil
            : CMTime(seconds: max(0, currentTime), preferredTimescale: 600)
        let restoreTime = previousOrigin > 1 ? previousOrigin : max(0, currentTime)
        do {
            qualityReloadEngineEffect = .replaced
            if Self.isTranscodePlaylist(restoreURL) {
                _ = await HlsTranscodePrimer.prime(playlistURL: restoreURL, startTime: restoreTime)
            }
            let plan: PreparedLoadTarget
            if PrefetchConfig.isProxyURL(restoreURL) {
                plan = PreparedLoadTarget(loadURL: restoreURL, headers: [:])
            } else if shouldProxyPlayback(restoreURL) {
                plan = try await prepareLoadTarget(for: restoreURL, headerProvider: headerProviderCache, generation: generation)
            } else {
                plan = PreparedLoadTarget(loadURL: restoreURL, headers: [:])
            }
            playbackLoadURL = plan.loadURL
            playbackLoadHeaders = plan.headers
            try await openEngine(
                url: plan.loadURL,
                headers: plan.headers,
                startPosition: restoreStart,
                generation: generation
            )
            qualityReloadEngineEffect = .none
            activePlaybackURL = plan.loadURL
            supportsVideoAirPlay = !usesVPlayer && Self.supportsVideoAirPlay(for: plan.loadURL)
            playbackSession?.playbackURLDidChange(plan.loadURL)
            armQualityClockCorrection()
            startCurrentEnginePlayback()
            publishNowPlaying(force: true)
            await reattachTracksAfterReload(
                generation: generation,
                reloadID: reloadID,
                sameStreamLayout: true
            )
        } catch {
            if !Task.isCancelled, reloadID.map({ $0 == qualityReloadID }) ?? true {
                qualityReloadEngineEffect = .none
            }
            VanmoLogger.player.error("[MacPlayerVM] videoQuality restore failed: \(error.localizedDescription)")
        }
    }

    private func recoverAbandonedQualityReload(
        generation: UInt64,
        reloadID: UInt64,
        resumePlayback: Bool = true
    ) async {
        guard generation == mediaGeneration, reloadID == qualityReloadID, !Task.isCancelled else { return }
        let effect = qualityReloadEngineEffect
        guard effect != .none || qualityClockFrozenAt != nil else { return }
        clearQualityHold()
        switch effect {
        case .none:
            break
        case .paused:
            if resumePlayback {
                startCurrentEnginePlayback()
            }
        case .replaced:
            guard playbackState != .playing, let activePlaybackURL else { return }
            qualityClockMode = playbackTimeOrigin > 0.5 ? .pending : .direct
            await restorePlayback(
                activePlaybackURL,
                origin: playbackTimeOrigin,
                generation: generation,
                reloadID: reloadID
            )
            if !resumePlayback {
                pauseCurrentEngine()
            }
        }
    }

    private func reattachTracksAfterReload(
        generation: UInt64,
        reloadID: UInt64?,
        sameStreamLayout: Bool
    ) async {
        func isCurrent() -> Bool {
            generation == mediaGeneration
                && !Task.isCancelled
                && (reloadID.map { $0 == qualityReloadID } ?? true)
        }
        let audio = await currentEngineAudioTracks()
        let embedded = await currentEngineSubtitleTracks()
        guard isCurrent() else { return }
        let previousAudio = config.selectedAudioTrack
        let previousEmbedded = config.selectedSubtitleTrack.flatMap {
            $0 < Self.externalSubtitleIDOffset ? $0 : nil
        }
        audioTracks = audio
        subtitleTracks = embedded + externalSubtitleTracks
        config.selectedAudioTrack = 0
        if previousEmbedded != nil { config.selectedSubtitleTrack = nil }

        if sameStreamLayout {
            if previousAudio != 0, audio.contains(where: { $0.id == previousAudio }) {
                config.selectedAudioTrack = previousAudio
                await applyAudioTrackSelection(previousAudio)
                guard isCurrent() else { return }
            }
            if let previousEmbedded, embedded.contains(where: { $0.id == previousEmbedded }) {
                config.selectedSubtitleTrack = previousEmbedded
                _ = await applySubtitleSelection(previousEmbedded, generation: generation)
            }
            return
        }
        if let activeExternalID = activeExternalSubtitleID {
            if usesVPlayer {
                _ = await applySubtitleSelection(activeExternalID, generation: generation)
            }
            return
        }
        await applyPreferredSubtitleIfNeeded(generation: generation)
    }

    private func beginQualityClock(origin: TimeInterval) {
        playbackTimeOrigin = origin
        qualityClockMode = origin > 0.5 ? .pending : .direct
        qualityClockCorrectUntil = 0
    }

    private func armQualityClockCorrection() {
        guard qualityClockMode == .pending || qualityClockMode == .relative else { return }
        qualityClockCorrectUntil = CFAbsoluteTimeGetCurrent() + 12
    }

    private func reconcileQualityClock(engineTime: TimeInterval) {
        guard qualityClockMode == .pending || qualityClockMode == .relative else { return }
        guard engineTime >= 0.25 else { return }
        let origin = playbackTimeOrigin
        guard origin > 0.5 else {
            qualityClockMode = .direct
            return
        }
        let looksAbsolute = abs(engineTime - origin) < 15
        if qualityClockMode == .pending {
            if looksAbsolute {
                adoptAbsoluteQualityClock(engineTime: engineTime, origin: origin)
            } else {
                qualityClockMode = .relative
#if DEBUG
                VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityClock mode=relative engineTime=\(engineTime, privacy: .public) origin=\(origin, privacy: .public)")
#endif
            }
            return
        }
        if looksAbsolute, CFAbsoluteTimeGetCurrent() < qualityClockCorrectUntil {
            adoptAbsoluteQualityClock(engineTime: engineTime, origin: origin)
        }
    }

    private func adoptAbsoluteQualityClock(engineTime: TimeInterval, origin: TimeInterval) {
        playbackTimeOrigin = 0
        qualityClockMode = .absolute
#if DEBUG
        VanmoLogger.player.info("[Debug][Player] platform=macos event=videoQualityClock mode=absolute engineTime=\(engineTime, privacy: .public) droppedOrigin=\(origin, privacy: .public)")
#endif
    }

    // MARK: - Now Playing

    private func startNowPlaying() {
        guard !isInlinePreview else { return }
        nowPlaying.onPlay = { [weak self] in
            guard let self, self.playbackState != .playing else { return }
            self.togglePlayPause()
        }
        nowPlaying.onPause = { [weak self] in
            guard let self, self.playbackState == .playing else { return }
            self.togglePlayPause()
        }
        nowPlaying.onTogglePlayPause = { [weak self] in
            self?.togglePlayPause()
        }
        nowPlaying.onSkip = { [weak self] interval in
            self?.skip(by: interval)
        }
        nowPlaying.onSeek = { [weak self] position in
            self?.seek(toSeconds: position)
        }
        nowPlaying.onPreviousTrack = { [weak self] in
            guard let self else { return }
            Task { await self.playPreviousEpisode() }
        }
        nowPlaying.onNextTrack = { [weak self] in
            guard let self else { return }
            Task { await self.playNextEpisode() }
        }

        let subtitle = nowPlayingSubtitle
        nowPlaying.start(
            title: playerDisplayTitle,
            subtitle: subtitle,
            isLive: item.isLiveStream,
            canGoPrevious: canGoPreviousEpisode,
            canGoNext: canGoNextEpisode
        )
        nowPlaying.setArtwork(from: item.posterURL ?? item.seriesPosterURL ?? item.backdropURL)
        publishNowPlaying(force: true)
    }

    private var nowPlayingSubtitle: String? {
        if let season = item.seasonNumber, let ep = item.episodeNumber {
            let code = LocalizedFormat.episodeCode(season: season, episode: ep)
            if let epTitle = item.episodeTitle, !epTitle.isEmpty {
                return "\(code) · \(epTitle)"
            }
            return code
        }
        return nil
    }

    private func publishNowPlaying(force: Bool) {
        guard !isInlinePreview else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if !force, now - lastNowPlayingPublish < 1 { return }
        lastNowPlayingPublish = now
        let playing = playbackState == .playing
        let rate: Float = playing ? config.playbackRate : 0
        let shownDuration = programDuration > 0 ? programDuration : duration
        let elapsed: TimeInterval
        if let held = nowPlayingHeldElapsed, now < nowPlayingHoldUntil {
            elapsed = held
        } else {
            nowPlayingHeldElapsed = nil
            elapsed = currentTime
        }
        nowPlaying.update(elapsed: elapsed, duration: shownDuration, rate: rate, isPlaying: playing)
    }

    // MARK: - Chapters & Intro Markers

    private func loadChapters() {
        if !discChapters.isEmpty {
            chapters = discChapters
        } else if let vplayerEngine {
            chapters = vplayerEngine.availableChapters
        } else {
            chapters = []
        }
        refreshIntroWindow(serverWindow: nil)
        loadIntroMarkersIfNeeded()
    }

    private func refreshIntroWindow(serverWindow: IntroSkipWindow?) {
        self.serverIntroWindow = serverWindow
        let key = IntroSkipStore.mediaKey(for: item)
        introWindow = IntroSkipResolver.window(
            chapters: chapters,
            serverWindow: serverWindow,
            manualEnd: IntroSkipStore.manualEnd(for: key)
        )
    }

    private func loadIntroMarkersIfNeeded() {
        introMarkerTask?.cancel()
        guard let serverId = item.serverId else { return }
        let generation = mediaGeneration
        introMarkerTask = Task { [weak self] in
            guard let self else { return }
            let window = await self.fetchServerIntroWindow(serverId: serverId)
            guard !Task.isCancelled, generation == self.mediaGeneration else { return }
            self.refreshIntroWindow(serverWindow: window)
        }
    }

    private func fetchServerIntroWindow(serverId: String) async -> IntroSkipWindow? {
        guard let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext) else {
            return nil
        }
        do {
            switch snapshot.type {
            case .emby, .jellyfin:
                return try await EmbyIntroMarkerFetcher.fetchWindow(itemId: serverId, connection: snapshot)
            case .plex:
                return try await PlexIntroMarkerFetcher.fetchWindow(ratingKey: serverId, connection: snapshot)
            default:
                return nil
            }
        } catch {
            VanmoLogger.player.info("[MacPlayerVM] intro marker fetch failed")
            return nil
        }
    }

    // MARK: - Tracks

    private func availableAudioTracks(for playerItem: AVPlayerItem) async -> [AudioTrackInfo] {
        guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .audible) else {
            return []
        }
        return group.options.enumerated().map { index, option in
            AudioTrackInfo(
                id: index,
                language: option.locale?.language.languageCode?.identifier,
                title: option.displayName,
                codec: nil,
                channels: nil
            )
        }
    }

    private func availableSubtitleTracks(for playerItem: AVPlayerItem) async -> [SubtitleTrackInfo] {
        guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible) else {
            return []
        }
        return group.options.enumerated().map { index, option in
            SubtitleTrackInfo(
                id: index,
                language: option.locale?.language.languageCode?.identifier,
                title: option.displayName,
                isEmbedded: true,
                fileURL: nil
            )
        }
    }

    private func applyAudioTrackSelection(_ index: Int) async {
        if usesVPlayer {
            await vplayerEngine?.selectAudioTrack(index: index)
            return
        }
        guard let playerItem = player.currentItem,
              let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .audible) else { return }
        let options = group.options
        guard index < options.count else { return }
        playerItem.select(options[index], in: group)
    }

    private func applySubtitleSelection(
        _ index: Int?,
        generation: UInt64? = nil,
        selectionGeneration: UInt64? = nil
    ) async -> Bool {
        guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
        embeddedSubtitleActive = false
        currentSubtitleContent = nil

        guard let index else {
            activeExternalSubtitleID = nil
            activeEngineExternalSubtitleID = nil
            await externalSubtitleManager.clear()
            guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
            if usesVPlayer {
                vplayerEngine?.clearExternalSubtitle()
                await vplayerEngine?.selectSubtitleTrack(index: nil)
            } else {
                await selectEmbeddedSubtitleTrack(nil)
            }
            return true
        }

        guard let track = subtitleTracks.first(where: { $0.id == index }) else { return false }

        if let fileURL = track.fileURL, !track.isEmbedded {
            if usesVPlayer, let vplayerEngine {
                await vplayerEngine.selectSubtitleTrack(index: nil)
                await externalSubtitleManager.clear()
                guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
                activeExternalSubtitleID = nil
                activeEngineExternalSubtitleID = track.id
                embeddedSubtitleActive = true
                do {
                    try await vplayerEngine.selectExternalSubtitle(url: fileURL, delay: config.subtitleDelay)
                    guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else {
                        vplayerEngine.clearExternalSubtitle()
                        return false
                    }
                    return true
                } catch {
                    guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
                    embeddedSubtitleActive = false
                    activeExternalSubtitleID = nil
                    activeEngineExternalSubtitleID = nil
                    config.selectedSubtitleTrack = nil
                    onlineSubtitleStatusMessage = error.localizedDescription
                    alertMessage = error.localizedDescription
                    return false
                }
            }
            await selectEmbeddedSubtitleTrack(nil)
            guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
            switch SubtitleFormat.detect(from: fileURL) {
            case .srt, .vtt:
                do {
                    try await externalSubtitleManager.load(from: fileURL)
                    guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else {
                        await externalSubtitleManager.clear()
                        return false
                    }
                    await externalSubtitleManager.setDelay(config.subtitleDelay)
                    guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else {
                        await externalSubtitleManager.clear()
                        return false
                    }
                    activeExternalSubtitleID = track.id
                    activeEngineExternalSubtitleID = nil
                    updateExternalSubtitle(at: currentTime)
                    return true
                } catch {
                    guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
                    activeExternalSubtitleID = nil
                    activeEngineExternalSubtitleID = nil
                    config.selectedSubtitleTrack = nil
                    onlineSubtitleStatusMessage = error.localizedDescription
                    alertMessage = error.localizedDescription
                    return false
                }
            case .ass:
                let message = L10n.tr("Mac 播放器暂不支持 ASS 外挂字幕")
                activeExternalSubtitleID = nil
                activeEngineExternalSubtitleID = nil
                config.selectedSubtitleTrack = nil
                onlineSubtitleStatusMessage = message
                alertMessage = message
                return false
            case .unknown:
                let message = L10n.tr("不支持的字幕格式")
                activeExternalSubtitleID = nil
                activeEngineExternalSubtitleID = nil
                config.selectedSubtitleTrack = nil
                onlineSubtitleStatusMessage = message
                alertMessage = message
                return false
            }
        }

        activeExternalSubtitleID = nil
        activeEngineExternalSubtitleID = nil
        await externalSubtitleManager.clear()
        guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
        if usesVPlayer {
            vplayerEngine?.clearExternalSubtitle()
            embeddedSubtitleActive = true
            await vplayerEngine?.selectSubtitleTrack(index: index)
            guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
            return true
        }
        await selectEmbeddedSubtitleTrack(index)
        guard isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) else { return false }
        embeddedSubtitleActive = true
        return true
    }

    private func isCurrentMediaGeneration(_ generation: UInt64?) -> Bool {
        generation == nil || generation == mediaGeneration
    }

    private func isCurrentSubtitleSelection(_ selectionGeneration: UInt64?, mediaGeneration: UInt64?) -> Bool {
        isCurrentMediaGeneration(mediaGeneration)
            && (selectionGeneration == nil || selectionGeneration == self.subtitleSelectionGeneration)
    }

    private func selectEmbeddedSubtitleTrack(_ index: Int?) async {
        guard let playerItem = player.currentItem,
              let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible) else { return }
        if let index, index < group.options.count {
            playerItem.select(group.options[index], in: group)
        } else {
            playerItem.select(nil, in: group)
        }
    }

    private func updateExternalSubtitle(at time: TimeInterval) {
        guard let subtitleID = activeExternalSubtitleID else { return }
        let generation = mediaGeneration
        externalSubtitleCueTask?.cancel()
        externalSubtitleCueTask = Task { [weak self] in
            guard let self else { return }
            let cue = await externalSubtitleManager.cue(at: time)
            guard !Task.isCancelled,
                  mediaGeneration == generation,
                  activeExternalSubtitleID == subtitleID else { return }
            let content = cue.map { MacSubtitleContent(text: $0.text) }
            if content != currentSubtitleContent {
                currentSubtitleContent = content
            }
        }
    }

    private func nextExternalSubtitleID() -> Int {
        let maxExternalID = subtitleTracks
            .map(\.id)
            .filter { $0 >= Self.externalSubtitleIDOffset }
            .max()
        return (maxExternalID ?? (Self.externalSubtitleIDOffset - 1)) + 1
    }

    private func applyPreferredSubtitleIfNeeded(generation: UInt64? = nil) async {
        guard isCurrentMediaGeneration(generation), !subtitleTracks.isEmpty else { return }

        switch resolveSavedSubtitleSelection() {
        case .off:
            config.selectedSubtitleTrack = nil
            subtitleSelectionGeneration &+= 1
            let selectionGeneration = subtitleSelectionGeneration
            _ = await applySubtitleSelection(nil, generation: generation, selectionGeneration: selectionGeneration)
            return
        case .track(let savedIndex):
            subtitleSelectionGeneration &+= 1
            let selectionGeneration = subtitleSelectionGeneration
            if await applySubtitleSelection(savedIndex, generation: generation, selectionGeneration: selectionGeneration),
               isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) {
                config.selectedSubtitleTrack = savedIndex
            }
            return
        case .none:
            break
        }

        let subtitleAutoLoad = UserDefaults.standard.object(forKey: "subtitle.autoLoad") as? Bool ?? true
        if !subtitleAutoLoad {
            config.selectedSubtitleTrack = nil
            subtitleSelectionGeneration &+= 1
            let selectionGeneration = subtitleSelectionGeneration
            _ = await applySubtitleSelection(nil, generation: generation, selectionGeneration: selectionGeneration)
            return
        }

        let preferredLanguage = UserDefaults.standard.string(forKey: "subtitle.preferredLanguage") ?? "zh"
        guard let preferredIndex = preferredSubtitleIndex(for: preferredLanguage, tracks: subtitleTracks) else {
            return
        }

        subtitleSelectionGeneration &+= 1
        let selectionGeneration = subtitleSelectionGeneration
        if await applySubtitleSelection(preferredIndex, generation: generation, selectionGeneration: selectionGeneration),
           isCurrentSubtitleSelection(selectionGeneration, mediaGeneration: generation) {
            config.selectedSubtitleTrack = preferredIndex
        }
    }

    private enum SavedSubtitleSelection {
        case off
        case track(Int)
    }

    private func resolveSavedSubtitleSelection() -> SavedSubtitleSelection? {
        guard let preference = item.subtitlePreference else { return nil }
        if preference == "off" { return .off }

        if preference.hasPrefix("embedded:"),
           let index = Int(preference.dropFirst("embedded:".count)),
           subtitleTracks.contains(where: { $0.id == index && $0.isEmbedded }) {
            return .track(index)
        }

        if preference.hasPrefix("external:") {
            let fileName = String(preference.dropFirst("external:".count))
            if let track = subtitleTracks.first(where: { !$0.isEmbedded && $0.fileURL?.lastPathComponent == fileName }) {
                return .track(track.id)
            }
        }

        return nil
    }

    private func persistSubtitlePreference(for index: Int?) {
        let preference: String
        if let index {
            guard let track = subtitleTracks.first(where: { $0.id == index }) else { return }
            if track.isEmbedded {
                preference = "embedded:\(index)"
            } else if let fileName = track.fileURL?.lastPathComponent {
                preference = "external:\(fileName)"
            } else {
                return
            }
        } else {
            preference = "off"
        }

        PlaybackProgressPersistence.persistSubtitlePreference(
            preference,
            for: item,
            in: modelContext
        )
    }

    private func preferredSubtitleIndex(for preferredLanguage: String, tracks: [SubtitleTrackInfo]) -> Int? {
        let aliases = languageAliases(for: preferredLanguage)
        var bestIndex: Int?
        var bestScore = Int.min

        for track in tracks {
            let lang = normalizedLanguageCode(track.language)
            let title = normalizedLanguageCode(track.title)
            let score: Int
            if let lang, aliases.contains(lang) {
                score = 3
            } else if let title, aliases.contains(title) {
                score = 2
            } else if let lang, lang.starts(with: preferredLanguage) {
                score = 1
            } else {
                score = 0
            }

            if score > bestScore {
                bestScore = score
                bestIndex = track.id
            }
        }

        return bestScore > 0 ? bestIndex : nil
    }

    private func languageAliases(for preferredLanguage: String) -> Set<String> {
        switch preferredLanguage {
        case "zh":
            return ["zh", "zho", "chi", "chs", "cht", "cn", "chinese", L10n.tr("中文"), "简体", "繁体"]
        case "en":
            return ["en", "eng", "english", L10n.tr("英文")]
        case "ja":
            return ["ja", "jpn", "japanese", "日语", "日本語"]
        case "ko":
            return ["ko", "kor", "korean", "韩语", "한국어"]
        default:
            return [preferredLanguage]
        }
    }

    private func normalizedLanguageCode(_ value: String?) -> String? {
        guard let value else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func discoverExternalSubtitleTracks(for videoURL: URL) async -> [SubtitleTrackInfo] {
        let baseTracks: [SubtitleTrackInfo]
        if videoURL.isFileURL {
            baseTracks = Self.localExternalSubtitleTracks(for: videoURL)
        } else {
            baseTracks = await remoteExternalSubtitleTracks()
        }
        let onlineTracks = await cachedOnlineSubtitleTracks(startingID: Self.externalSubtitleIDOffset + baseTracks.count)
        return baseTracks + onlineTracks
    }

    private static func localExternalSubtitleTracks(for videoURL: URL) -> [SubtitleTrackInfo] {
        guard videoURL.isFileURL else { return [] }
        return SubtitleManager.findSubtitleFiles(for: videoURL)
            .filter { url in
                switch SubtitleFormat.detect(from: url) {
                case .srt, .vtt, .ass:
                    return true
                case .unknown:
                    return false
                }
            }
            .enumerated()
            .map { index, url in
                SubtitleTrackInfo(
                    id: externalSubtitleIDOffset + index,
                    language: languageCode(from: url),
                    title: url.deletingPathExtension().lastPathComponent,
                    isEmbedded: false,
                    fileURL: url
                )
            }
    }

    private static func languageCode(from subtitleURL: URL) -> String? {
        let nameParts = subtitleURL.deletingPathExtension().lastPathComponent
            .split(separator: ".")
            .map { String($0).lowercased() }
        return nameParts.last { part in
            ["zh", "chs", "cht", "en", "ja", "ko"].contains(part)
        }
    }

    private func cachedOnlineSubtitleTracks(startingID: Int) async -> [SubtitleTrackInfo] {
        do {
            let urls = try await OnlineSubtitleService.shared.cachedSubtitleURLs(for: item)
            return urls.enumerated().map { index, url in
                SubtitleTrackInfo(
                    id: startingID + index,
                    language: Self.languageCode(from: url),
                    title: Self.onlineSubtitleTitle(from: url),
                    isEmbedded: false,
                    fileURL: url
                )
            }
        } catch {
            return []
        }
    }

    private static func onlineSubtitleTitle(from url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let parts = stem.split(separator: "-", maxSplits: 3).map(String.init)
        guard parts.count == 4 else { return stem }
        return "在线 · \(parts[1]) · \(parts[3].replacingOccurrences(of: "-", with: " "))"
    }

    private func remoteExternalSubtitleTracks() async -> [SubtitleTrackInfo] {
        guard let connectionId = item.sourceConnectionId,
              let serverPath = item.serverId,
              let modelContext else { return [] }

        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        guard let connection = try? modelContext.fetch(descriptor).first else { return [] }

        let supportedTypes: Set<ConnectionType> = [
            .webdav, .alist, .fnos, .smb,
            .googleDrive, .oneDrive, .box, .pCloudDrive, .yandexDisk,
        ]
        guard supportedTypes.contains(connection.type) else { return [] }

        let videoBaseName = (serverPath as NSString).lastPathComponent
        let videoStem = (videoBaseName as NSString).deletingPathExtension
        guard !videoStem.isEmpty else { return [] }
        let parentPath = (serverPath as NSString).deletingLastPathComponent

        let service = RemoteServiceFactory.create(for: connection.type)
        do {
            let password = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
            let config = ConnectionConfig(from: connection, password: password)
            try await service.connect(config: config)
            guard !Task.isCancelled else {
                await service.disconnect()
                return []
            }

            let siblings = try await service.listDirectory(path: parentPath)
            guard !Task.isCancelled else {
                await service.disconnect()
                return []
            }
            let matches = siblings.filter { file in
                guard !file.isDirectory else { return false }
                let stem = (file.name as NSString).deletingPathExtension
                guard stem.hasPrefix(videoStem) else { return false }
                switch SubtitleFormat.detect(from: URL(fileURLWithPath: file.name)) {
                case .srt, .vtt, .ass: return true
                default: return false
                }
            }

            guard !matches.isEmpty else {
                await service.disconnect()
                return []
            }

            let cacheDir = try Self.remoteSubtitleCacheDirectory()
            var tracks: [SubtitleTrackInfo] = []
            for (index, file) in matches.enumerated() {
                guard !Task.isCancelled else {
                    await service.disconnect()
                    return []
                }
                let localURL = cacheDir.appendingPathComponent("\(item.id.uuidString)-\(file.name)")
                do {
                    try await service.download(file: file, to: localURL, progress: { _ in })
                } catch {
                    continue
                }
                tracks.append(
                    SubtitleTrackInfo(
                        id: Self.externalSubtitleIDOffset + index,
                        language: Self.languageCode(from: localURL),
                        title: (file.name as NSString).deletingPathExtension,
                        isEmbedded: false,
                        fileURL: localURL
                    )
                )
            }
            await service.disconnect()
            return tracks
        } catch {
            await service.disconnect()
            return []
        }
    }

    private static func remoteSubtitleCacheDirectory() throws -> URL {
        let root = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = root.appendingPathComponent("RemoteSubtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: - Episodes Loading

    private var remoteSeriesID: String? {
        item.seriesId ?? (item.mediaType == .tvShow ? item.serverId : nil)
    }

    private func loadEpisodesIfNeeded(modelContext: ModelContext?) async {
        guard isEpisodeSelectableItem else {
            episodeLoadGeneration &+= 1
            episodeLoadTask?.cancel()
            episodeLoadTask = nil
            episodeGroups = []
            remoteSeasonInfosByNumber = [:]
            remoteSeasonPaging = [:]
            cachedLocalEpisodesForMerge = []
            selectedEpisodeSeason = nil
            currentEpisodeID = nil
            isLoadingEpisodes = false
            isLoadingMoreEpisodes = false
            nowPlaying.updateTrackNavigation(canGoPrevious: false, canGoNext: false)
            return
        }

        episodeLoadGeneration &+= 1
        let generation = episodeLoadGeneration
        episodeLoadTask?.cancel()
        episodeLoadTask = nil
        remoteSeasonInfosByNumber = [:]
        remoteSeasonPaging = [:]

        let localEpisodes = loadLocalEpisodes(modelContext: modelContext)
        cachedLocalEpisodesForMerge = localEpisodes
        if !localEpisodes.isEmpty {
            episodeGroups = groupedEpisodes(from: localEpisodes)
            selectedEpisodeSeason = item.seasonNumber ?? episodeGroups.first?.seasonNumber
            currentEpisodeID = localEpisodes.first { matchesCurrentItem($0) }?.id
            nowPlaying.updateTrackNavigation(canGoPrevious: canGoPreviousEpisode, canGoNext: canGoNextEpisode)
        }

        guard let seriesId = remoteSeriesID else {
            isLoadingEpisodes = false
            isLoadingMoreEpisodes = false
            return
        }

        isLoadingEpisodes = true
        let seasons = await fetchRemoteSeasons(seriesId: seriesId)
        guard generation == episodeLoadGeneration, !didCleanup else { return }

        if !seasons.isEmpty {
            for seasonInfo in seasons {
                remoteSeasonInfosByNumber[seasonInfo.seasonNumber] = seasonInfo
                remoteSeasonPaging[seasonInfo.seasonNumber] = SeasonPagingState(
                    nextStartIndex: 0,
                    totalCount: 0,
                    hasMore: true,
                    isLoading: false,
                    didLoadInitialPage: false
                )
            }

            let preferredSeason: Int? = {
                if let itemSeason = item.seasonNumber,
                   seasons.contains(where: { $0.seasonNumber == itemSeason }) {
                    return itemSeason
                }
                return seasons.first?.seasonNumber
            }()

            let localBySeason = Dictionary(grouping: localEpisodes, by: \.seasonNumber)
            episodeGroups = seasons.map { seasonInfo in
                // 仅在当前初始季保留本地占位，未加载季先保持空列表，避免跨季上/下一集命中局部缓存而跳过远端剧集
                let initialEpisodes = seasonInfo.seasonNumber == preferredSeason
                    ? (localBySeason[seasonInfo.seasonNumber] ?? []).sorted(by: episodeSortPredicate)
                    : []
                return MacPlayerEpisodeSeason(seasonNumber: seasonInfo.seasonNumber, episodes: initialEpisodes)
            }

            selectedEpisodeSeason = preferredSeason
            nowPlaying.updateTrackNavigation(canGoPrevious: canGoPreviousEpisode, canGoNext: canGoNextEpisode)

            if let targetSeason = preferredSeason {
                _ = await loadSeasonEpisodes(
                    season: targetSeason,
                    reset: true,
                    ensureCurrentItemVisible: true,
                    generation: generation
                )
            } else {
                isLoadingEpisodes = false
            }
            return
        }

        let remoteAll = await loadRemoteEpisodesFallback(seriesId: seriesId)
        guard generation == episodeLoadGeneration, !didCleanup else { return }
        isLoadingEpisodes = false
        isLoadingMoreEpisodes = false

        if !remoteAll.isEmpty {
            let merged = remoteAll.map { mergeLocalEpisode(into: $0, localEpisodes: localEpisodes) }
            episodeGroups = groupedEpisodes(from: merged)
            for group in episodeGroups {
                remoteSeasonPaging[group.seasonNumber] = SeasonPagingState(
                    nextStartIndex: group.episodes.count,
                    totalCount: group.episodes.count,
                    hasMore: false,
                    isLoading: false,
                    didLoadInitialPage: true
                )
            }
            selectedEpisodeSeason = item.seasonNumber ?? episodeGroups.first?.seasonNumber
            currentEpisodeID = merged.first { matchesCurrentItem($0) }?.id
            nowPlaying.updateTrackNavigation(canGoPrevious: canGoPreviousEpisode, canGoNext: canGoNextEpisode)
        }
    }

    @discardableResult
    private func loadSeasonEpisodes(
        season: Int,
        reset: Bool,
        ensureCurrentItemVisible: Bool = false,
        generation: UInt64
    ) async -> Bool {
        guard let seriesId = remoteSeriesID,
              generation == episodeLoadGeneration,
              !didCleanup,
              !Task.isCancelled else {
            return false
        }

        var paging = remoteSeasonPaging[season] ?? SeasonPagingState(hasMore: true)
        if reset {
            if paging.isLoading && seasonLoadTokens[season] != nil { return false }
            paging = SeasonPagingState(
                nextStartIndex: 0,
                totalCount: 0,
                hasMore: true,
                isLoading: true,
                didLoadInitialPage: false
            )
            remoteSeasonPaging[season] = paging
            if selectedEpisodeSeason == season {
                isLoadingEpisodes = true
                isLoadingMoreEpisodes = false
            }
        } else {
            guard paging.didLoadInitialPage, paging.hasMore, !paging.isLoading else { return false }
            paging.isLoading = true
            remoteSeasonPaging[season] = paging
            if selectedEpisodeSeason == season {
                isLoadingMoreEpisodes = true
            }
        }

        let loadToken = UUID()
        seasonLoadTokens[season] = loadToken

        defer {
            if generation == episodeLoadGeneration, seasonLoadTokens[season] == loadToken {
                seasonLoadTokens.removeValue(forKey: season)
                if var latest = remoteSeasonPaging[season] {
                    latest.isLoading = false
                    remoteSeasonPaging[season] = latest
                }
                if selectedEpisodeSeason == season {
                    isLoadingEpisodes = false
                    isLoadingMoreEpisodes = false
                }
            }
        }

        var startIndex = reset ? 0 : paging.nextStartIndex
        var pagesFetched = 0
        var matchedCurrentInSeason = false
        let maxAutoPagesForCurrentItem = ensureCurrentItemVisible ? 15 : 1

        do {
            while pagesFetched < maxAutoPagesForCurrentItem {
                try Task.checkCancellation()
                let page = try await fetchRemoteEpisodesPage(
                    seriesId: seriesId,
                    season: season,
                    startIndex: startIndex,
                    pageSize: playerEpisodePageSize
                )
                guard generation == episodeLoadGeneration,
                      seasonLoadTokens[season] == loadToken,
                      !didCleanup,
                      !Task.isCancelled else {
                    return false
                }

                let mapped = page.items.map {
                    mergeLocalEpisode(
                        into: MacPlayerEpisode(episodeInfo: $0, showTitle: item.showTitle ?? item.title),
                        localEpisodes: cachedLocalEpisodesForMerge
                    )
                }

                let isInitialReplace = reset && pagesFetched == 0
                mergeSeasonEpisodes(
                    mapped,
                    intoSeason: season,
                    replaceExisting: isInitialReplace
                )
                if isInitialReplace,
                   let currentID = currentEpisodeID,
                   !episodeGroups.flatMap(\.episodes).contains(where: { $0.id == currentID }) {
                    currentEpisodeID = nil
                }

                let consumed = max(page.rawItemCount, page.items.count)
                startIndex += consumed
                let totalCount = max(page.totalRecordCount, startIndex)
                let hasMore = consumed >= playerEpisodePageSize && startIndex < page.totalRecordCount

                remoteSeasonPaging[season] = SeasonPagingState(
                    nextStartIndex: startIndex,
                    totalCount: totalCount,
                    hasMore: hasMore,
                    isLoading: true,
                    didLoadInitialPage: true
                )

                if let currentMatch = episodeGroups
                    .first(where: { $0.seasonNumber == season })?
                    .episodes
                    .first(where: { matchesCurrentItem($0) }) {
                    currentEpisodeID = currentMatch.id
                    matchedCurrentInSeason = true
                }
                nowPlaying.updateTrackNavigation(canGoPrevious: canGoPreviousEpisode, canGoNext: canGoNextEpisode)

                pagesFetched += 1

                if !ensureCurrentItemVisible || !hasMore {
                    break
                }
                if matchedCurrentInSeason {
                    break
                }
                if item.seasonNumber != season {
                    break
                }
                if let targetEpNum = item.episodeNumber,
                   let maxLoaded = episodeGroups.first(where: { $0.seasonNumber == season })?.episodes.map(\.episodeNumber).max(),
                   maxLoaded >= targetEpNum {
                    break
                }
            }
            return pagesFetched > 0
        } catch is CancellationError {
            return false
        } catch {
            guard generation == episodeLoadGeneration,
                  seasonLoadTokens[season] == loadToken,
                  !Task.isCancelled else {
                return false
            }
            VanmoLogger.player.error("[MacPlayerVM] season=\(season) episode page failed: \(error.localizedDescription)")
            if reset, remoteSeasonPaging[season]?.didLoadInitialPage != true {
                let fallback = cachedLocalEpisodesForMerge
                    .filter { $0.seasonNumber == season }
                    .sorted(by: episodeSortPredicate)
                if !fallback.isEmpty {
                    mergeSeasonEpisodes(fallback, intoSeason: season, replaceExisting: true)
                    if let currentMatch = fallback.first(where: { matchesCurrentItem($0) }) {
                        currentEpisodeID = currentMatch.id
                    }
                }
            }
            return false
        }
    }

    private func mergeSeasonEpisodes(
        _ newEpisodes: [MacPlayerEpisode],
        intoSeason season: Int,
        replaceExisting: Bool
    ) {
        var updatedGroups = episodeGroups
        let existingIndex = updatedGroups.firstIndex(where: { $0.seasonNumber == season })
        var mergedList = replaceExisting ? [] : (existingIndex.map { updatedGroups[$0].episodes } ?? [])

        var seenKeys = Set(mergedList.map { episodeDedupeKey(for: $0) })
        for episode in newEpisodes {
            let key = episodeDedupeKey(for: episode)
            if seenKeys.insert(key).inserted {
                mergedList.append(episode)
            } else if let idx = mergedList.firstIndex(where: { episodeDedupeKey(for: $0) == key }) {
                mergedList[idx] = episode
            }
        }
        mergedList.sort(by: episodeSortPredicate)

        let updatedSeason = MacPlayerEpisodeSeason(seasonNumber: season, episodes: mergedList)
        if let existingIndex {
            updatedGroups[existingIndex] = updatedSeason
        } else {
            updatedGroups.append(updatedSeason)
            updatedGroups.sort { $0.seasonNumber < $1.seasonNumber }
        }
        episodeGroups = updatedGroups
    }

    private func episodeDedupeKey(for episode: MacPlayerEpisode) -> String {
        if let serverId = episode.serverId, !serverId.isEmpty {
            return "srv:\(serverId)"
        }
        return "se:\(episode.seasonNumber)-\(episode.episodeNumber)-\(episode.fileURL.absoluteString)"
    }

    private func mergeLocalEpisode(
        into remote: MacPlayerEpisode,
        localEpisodes: [MacPlayerEpisode]
    ) -> MacPlayerEpisode {
        guard let local = localEpisodes.first(where: { candidate in
            if let remoteId = remote.serverId, !remoteId.isEmpty, candidate.serverId == remoteId {
                return true
            }
            if candidate.seasonNumber == remote.seasonNumber,
               candidate.episodeNumber == remote.episodeNumber {
                return true
            }
            return candidate.fileURL == remote.fileURL
        }) else {
            return remote
        }

        let preferredURL = local.fileURL.isFileURL ? local.fileURL : remote.fileURL
        let preferredDuration = remote.duration > 0 ? remote.duration : local.duration
        return MacPlayerEpisode(
            id: remote.id,
            title: remote.title.isEmpty ? local.title : remote.title,
            showTitle: remote.showTitle ?? local.showTitle,
            seasonNumber: remote.seasonNumber,
            episodeNumber: remote.episodeNumber,
            duration: preferredDuration,
            fileURL: preferredURL,
            serverId: remote.serverId ?? local.serverId,
            mediaItem: local.fileURL.isFileURL ? local.mediaItem : nil
        )
    }

    private var isEpisodeSelectableItem: Bool {
        item.mediaType == .tvEpisode || item.mediaType == .tvShow || item.showTitle != nil || item.seriesId != nil
    }

    private func loadLocalEpisodes(modelContext: ModelContext?) -> [MacPlayerEpisode] {
        guard let modelContext,
              let showTitle = normalizedShowTitle(for: item) else { return [] }

        do {
            let descriptor = FetchDescriptor<MediaItem>(
                sortBy: [
                    SortDescriptor(\.seasonNumber),
                    SortDescriptor(\.episodeNumber),
                    SortDescriptor(\.title),
                ]
            )
            return try modelContext.fetch(descriptor)
                .filter { candidate in
                    candidate.mediaType == .tvEpisode
                        && candidate.sourceConnectionId == item.sourceConnectionId
                        && normalizedShowTitle(for: candidate) == showTitle
                        && candidate.seasonNumber != nil
                        && candidate.episodeNumber != nil
                }
                .sorted(by: episodeSortPredicate)
                .map(MacPlayerEpisode.init(mediaItem:))
        } catch {
            return []
        }
    }

    private func fetchRemoteSeasons(seriesId: String) async -> [SeasonInfo] {
        do {
            if let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext) {
                if snapshot.type == .plex {
                    return try await PlexEpisodeFetcher.fetchSeasons(
                        seriesRatingKey: seriesId,
                        connection: snapshot
                    )
                }
                return try await EmbyEpisodeFetcher.fetchSeasons(
                    seriesId: seriesId,
                    connection: snapshot
                )
            }
            if isPlexEpisodeSource {
                return try await PlexEpisodeFetcher.fetchSeasons(seriesRatingKey: seriesId)
            }
            return try await EmbyEpisodeFetcher.fetchSeasons(seriesId: seriesId)
        } catch {
            return []
        }
    }

    private func fetchRemoteEpisodesPage(
        seriesId: String,
        season: Int,
        startIndex: Int,
        pageSize: Int
    ) async throws -> EpisodePage {
        let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext)

        if snapshot?.type == .plex || (snapshot == nil && isPlexEpisodeSource) {
            if let seasonKey = remoteSeasonInfosByNumber[season]?.serverId {
                if let snapshot {
                    return try await PlexEpisodeFetcher.fetchEpisodesPage(
                        seasonRatingKey: seasonKey,
                        seasonNumber: season,
                        startIndex: startIndex,
                        pageSize: pageSize,
                        connection: snapshot
                    )
                }
                return try await PlexEpisodeFetcher.fetchEpisodesPage(
                    seasonRatingKey: seasonKey,
                    seasonNumber: season,
                    startIndex: startIndex,
                    pageSize: pageSize
                )
            }
            let all: [EpisodeInfo]
            if let snapshot {
                all = try await PlexEpisodeFetcher.fetchEpisodes(seriesRatingKey: seriesId, connection: snapshot)
            } else {
                all = try await PlexEpisodeFetcher.fetchEpisodes(seriesRatingKey: seriesId)
            }
            let filtered = all.filter { $0.seasonNumber == season }.sorted { $0.episodeNumber < $1.episodeNumber }
            let slice = Array(filtered.dropFirst(startIndex).prefix(pageSize))
            return EpisodePage(items: slice, totalRecordCount: filtered.count, rawItemCount: slice.count)
        }

        if let snapshot {
            return try await EmbyEpisodeFetcher.fetchEpisodesPage(
                seriesId: seriesId,
                season: season,
                startIndex: startIndex,
                pageSize: pageSize,
                connection: snapshot
            )
        }
        return try await EmbyEpisodeFetcher.fetchEpisodesPage(
            seriesId: seriesId,
            season: season,
            startIndex: startIndex,
            pageSize: pageSize
        )
    }

    private func loadRemoteEpisodesFallback(seriesId: String) async -> [MacPlayerEpisode] {
        do {
            let episodes: [EpisodeInfo]
            if let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext) {
                if snapshot.type == .plex {
                    episodes = try await PlexEpisodeFetcher.fetchEpisodes(
                        seriesRatingKey: seriesId,
                        connection: snapshot
                    )
                } else {
                    episodes = try await EmbyEpisodeFetcher.fetchEpisodes(seriesId: seriesId, connection: snapshot)
                }
            } else if isPlexEpisodeSource {
                episodes = try await PlexEpisodeFetcher.fetchEpisodes(seriesRatingKey: seriesId)
            } else {
                episodes = try await EmbyEpisodeFetcher.fetchEpisodes(seriesId: seriesId)
            }
            return episodes.map { MacPlayerEpisode(episodeInfo: $0, showTitle: item.showTitle ?? item.title) }
        } catch {
            return []
        }
    }

    private var isPlexEpisodeSource: Bool {
        item.fileURL.query?.contains("X-Plex-Token") == true || item.fileURL.host == "plex-series"
    }

    private func groupedEpisodes(from episodes: [MacPlayerEpisode]) -> [MacPlayerEpisodeSeason] {
        Dictionary(grouping: episodes, by: \.seasonNumber)
            .map { season, episodes in
                MacPlayerEpisodeSeason(
                    seasonNumber: season,
                    episodes: episodes.sorted(by: episodeSortPredicate)
                )
            }
            .sorted { $0.seasonNumber < $1.seasonNumber }
    }

    private func makeMediaItem(from episode: MacPlayerEpisode) -> MediaItem {
        let episodeItem = MediaItem(
            title: episode.showTitle ?? episode.title,
            fileURL: episode.fileURL,
            mediaType: .tvEpisode,
            duration: episode.duration
        )
        episodeItem.showTitle = episode.showTitle ?? item.showTitle
        episodeItem.seasonNumber = episode.seasonNumber
        episodeItem.episodeNumber = episode.episodeNumber
        episodeItem.episodeTitle = episode.title
        episodeItem.posterURL = item.posterURL
        episodeItem.seriesPosterURL = item.seriesPosterURL
        episodeItem.backdropURL = item.backdropURL
        episodeItem.serverId = episode.serverId
        episodeItem.seriesId = item.seriesId ?? (item.mediaType == .tvShow ? item.serverId : nil)
        episodeItem.sourceConnectionId = item.sourceConnectionId
        return episodeItem
    }

    private func matchesCurrentItem(_ episode: MacPlayerEpisode) -> Bool {
        if let mediaItem = episode.mediaItem, mediaItem.id == item.id {
            return true
        }
        if let itemServerId = item.serverId, !itemServerId.isEmpty, episode.serverId == itemServerId {
            return true
        }
        if episode.fileURL == item.fileURL
            && episode.seasonNumber == item.seasonNumber
            && episode.episodeNumber == item.episodeNumber {
            return true
        }
        if let itemSeason = item.seasonNumber,
           let itemEpisode = item.episodeNumber,
           episode.seasonNumber == itemSeason,
           episode.episodeNumber == itemEpisode {
            return true
        }
        return false
    }

    private func normalizedShowTitle(for item: MediaItem) -> String? {
        let rawTitle = item.showTitle ?? (item.mediaType == .tvShow ? item.title : nil)
        guard let rawTitle else { return nil }
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func episodeSortPredicate(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        let lhsSeason = lhs.seasonNumber ?? Int.max
        let rhsSeason = rhs.seasonNumber ?? Int.max
        if lhsSeason != rhsSeason { return lhsSeason < rhsSeason }
        let lhsEpisode = lhs.episodeNumber ?? Int.max
        let rhsEpisode = rhs.episodeNumber ?? Int.max
        if lhsEpisode != rhsEpisode { return lhsEpisode < rhsEpisode }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    private func episodeSortPredicate(_ lhs: MacPlayerEpisode, _ rhs: MacPlayerEpisode) -> Bool {
        if lhs.seasonNumber != rhs.seasonNumber { return lhs.seasonNumber < rhs.seasonNumber }
        if lhs.episodeNumber != rhs.episodeNumber { return lhs.episodeNumber < rhs.episodeNumber }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    // MARK: - Progress

    private func saveProgress() {
        guard !isInlinePreview, !didSaveProgress, !item.isLiveStream, !item.isDeleted else { return }
        guard let result = PlaybackProgressPersistence.persistProgress(
            for: item,
            position: currentTime,
            duration: duration,
            hasPreparedPlayback: hasPreparedPlayback,
            in: modelContext,
            onMarkedWatched: { [weak self] in
                self?.reportWatchedToServerIfNeeded()
            }
        ) else {
            return
        }
        didSaveProgress = true
        if result.item.isProgressCloudSynced {
            CloudSyncCoordinator.shared.markMediaProgressChanged(result.item, in: result.context)
            try? result.context.save()
            CloudSyncCoordinator.shared.requestSync(reason: "playback-progress", context: result.context)
        }
    }

    private func preparePlaybackSession() {
        let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext)
        playbackSession = EmbyPlaybackSession(item: item, connection: snapshot)
        didReportWatchedToServer = false
    }

    private func reportPlaybackTimeUpdate(at time: TimeInterval) {
        guard !isInlinePreview, playbackSession?.isEnabled == true else { return }
        let isPaused = playbackState == .paused
        Task {
            await playbackSession?.progress(
                position: time,
                isPaused: isPaused,
                event: .timeUpdate
            )
        }
    }

    private func reportWatchedToServerIfNeeded() {
        guard !didReportWatchedToServer else { return }
        didReportWatchedToServer = true
        let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext)
        let mediaItem = item
        Task {
            do {
                try await EmbyPlayedUpdater.setPlayed(
                    mediaItem,
                    isPlayed: true,
                    connection: snapshot
                )
            } catch {
                VanmoLogger.network.error(
                    "[EmbyPlayback] mark played failed: \(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - Remote URL Resolution

    private func resolveSourcePlaybackURLIfNeeded(_ url: URL) async throws -> URL {
        guard let connectionsViewModel, let modelContext else {
            let prepared = MacLocalFilePlayback.prepareLocalFileURL(url)
            try MacLocalFilePlayback.verifyReadableFile(at: prepared)
            return prepared
        }

        do {
            return try await connectionsViewModel.resolvePlaybackURL(for: item, modelContext: modelContext)
        } catch let error as MacPlayerPlaybackError {
            throw error
        } catch {
            VanmoLogger.player.error(
                "[MacPlayerVM] resolve playback URL failed, fallback to cached URL: \(error.localizedDescription)"
            )
            let prepared = MacLocalFilePlayback.prepareLocalFileURL(url)
            try MacLocalFilePlayback.verifyReadableFile(at: prepared)
            return prepared
        }
    }

    private static func shouldBypassPrefetch(for url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "concat":
            return true
        default:
            return PrefetchConfig.isMediaServerPlaylist(url) || PrefetchConfig.isPlaylist(url)
        }
    }

#if DEBUG
    private static func logMediaServerPrefetchRegistration(_ url: URL) {
        let path = url.path.lowercased()
        guard PrefetchConfig.isMediaServerStreamURL(url) || path.contains("/library/parts") else { return }
        VanmoLogger.prefetch.info(
            "[Debug][Prefetch] event=register source=http path=\(url.safePlaybackLogDescription, privacy: .public)"
        )
    }
#endif

    private func unregisterPrefetchIfNeeded() async {
        guard let registration = prefetchRegistration else { return }
        prefetchRegistration = nil
        await PrefetchProxy.shared.unregister(token: registration.token)
    }

    private func resolveCloudDriveStreamURLIfNeeded(_ url: URL) async throws -> URL {
        guard PlaybackURLResolver.isPlaceholder(url),
              let connectionId = item.sourceConnectionId,
              let modelContext else { return url }

        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        guard let connection = try? modelContext.fetch(descriptor).first else {
            throw MacPlayerPlaybackError.fileNotAccessible(L10n.tr("找不到对应的连接配置"))
        }

        let service = RemoteServiceFactory.create(for: connection.type)
        do {
            let password = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
            try await service.connect(config: ConnectionConfig(from: connection, password: password))
            defer { Task { await service.disconnect() } }
            return try await PlaybackURLResolver.resolvePlaybackURL(item: item, service: service)
        } catch {
            VanmoLogger.player.error("[MacPlayerVM] 重新解析 \(connection.type.displayName) 播放地址失败: \(error.localizedDescription)")
            throw MacPlayerPlaybackError.fileNotAccessible(error.localizedDescription)
        }
    }

    private func requireOfficialDownloadHeaders(
        _ headerProvider: (@Sendable () async -> [String: String])?
    ) async throws -> [String: String] {
        let headers = await headerProvider?() ?? [:]
        guard !headers.isEmpty else {
            throw MacPlayerPlaybackError.fileNotAccessible("无法为该网盘注入播放鉴权头")
        }
        return headers
    }

    private func usesOfficialDownloadLink() -> Bool {
        guard let modelContext, let connectionId = item.sourceConnectionId else { return false }
        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        guard let connection = try? modelContext.fetch(descriptor).first else {
            return false
        }
        return connection.type.usesOfficialDownloadLink
    }

    private func cloudDriveStreamingHeaderProvider() -> (@Sendable () async -> [String: String])? {
        guard let modelContext, let connectionId = item.sourceConnectionId else { return nil }
        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        guard let connection = try? modelContext.fetch(descriptor).first else {
            return nil
        }
        return StreamingRequestHeaders.provider(for: connection.type, connectionId: connectionId)
    }
}

// MARK: - Emby/Jellyfin HLS Resource Loader & Ready Gate

private final class MacEmbyHlsResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    let queue = DispatchQueue(label: "vanmo.mac.hls.rewrite")

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let source = Self.sourceURL(from: loadingRequest.request.url) else {
            loadingRequest.finishLoading(with: URLError(.badURL))
            return true
        }
        let requestedStart = Self.startTime(from: loadingRequest.request.url)
        let startTime = requestedStart > 1 ? requestedStart : Self.startTime(in: source)
        let loaderQueue = queue
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: source)
                let text = String(data: data, encoding: .utf8) ?? ""
                let rewritten = EmbyHlsPlaylist.muxedMaster(playlist: text, baseURL: source)
                let started = EmbyHlsPlaylist.applyingStart(playlist: rewritten.playlist, startTime: startTime)
                let nested = Self.wrapNestedPlaylists(started, startTime: startTime)
                let playlist = await MacHlsSegmentFixServer.shared.rewrite(playlist: nested)
                let output = Data(playlist.utf8)
                loaderQueue.async {
                    guard !loadingRequest.isCancelled else { return }
                    Self.finishPlaylist(loadingRequest, data: output)
                }
            } catch {
                loaderQueue.async {
                    guard !loadingRequest.isCancelled else { return }
                    loadingRequest.finishLoading(with: error)
                }
            }
        }
        return true
    }

    private static func sourceURL(from url: URL?) -> URL? {
        guard let url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let src = items.first(where: { $0.name == "src" })?.value else {
            return nil
        }
        return URL(string: src)
    }

    private static func startTime(from url: URL?) -> TimeInterval {
        guard let url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let raw = items.first(where: { $0.name == "start" })?.value,
              let value = Double(raw) else {
            return 0
        }
        return value
    }

    fileprivate static func startTime(in url: URL) -> TimeInterval {
        guard let ticks = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name.caseInsensitiveCompare("StartTimeTicks") == .orderedSame })?
            .value,
              let value = Double(ticks) else {
            return 0
        }
        return value / 10_000_000
    }

    fileprivate static func wrapNestedPlaylists(_ playlist: String, startTime: TimeInterval) -> String {
        guard startTime > 1 else { return playlist }
        return playlist.components(separatedBy: "\n").map { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  trimmed.lowercased().contains(".m3u8"),
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return line
            }
            return proxyPlaylistURL(url, startTime: startTime).absoluteString
        }.joined(separator: "\n")
    }

    private static func finishPlaylist(
        _ loadingRequest: AVAssetResourceLoadingRequest,
        data: Data
    ) {
        loadingRequest.contentInformationRequest?.contentType = "public.m3u-playlist"
        loadingRequest.contentInformationRequest?.contentLength = Int64(data.count)
        loadingRequest.contentInformationRequest?.isByteRangeAccessSupported = false
        if let dataRequest = loadingRequest.dataRequest {
            let start = Int(dataRequest.requestedOffset)
            let end = min(data.count, start + dataRequest.requestedLength)
            if start < data.count, start <= end {
                dataRequest.respond(with: data.subdata(in: start..<end))
            }
        }
        loadingRequest.finishLoading()
    }

    fileprivate static func proxyPlaylistURL(_ url: URL, startTime: TimeInterval) -> URL {
        var components = URLComponents()
        components.scheme = "vanmo-hls"
        components.host = "playlist"
        components.path = EmbyHlsPlaylist.playbackProxyPath(for: url)
        var items = [URLQueryItem(name: "src", value: url.absoluteString)]
        if startTime > 1 {
            items.append(URLQueryItem(name: "start", value: String(format: "%.3f", startTime)))
        }
        components.queryItems = items
        return components.url ?? url
    }
}

private final class MacAVReadyContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancellable: AnyCancellable?
    private var finished = false
    private var pendingError: Error?

    func arm(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if finished {
            let error = pendingError
            lock.unlock()
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func retain(_ cancellable: AnyCancellable) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        self.cancellable = cancellable
        lock.unlock()
    }

    func resume() {
        finish(returning: nil)
    }

    func fail(_ error: Error) {
        finish(returning: error)
    }

    private func finish(returning error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        pendingError = error
        let continuation = continuation
        self.continuation = nil
        cancellable = nil
        lock.unlock()
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }
}

// MARK: - Legible Output Handler

private final class MacLegibleOutputHandler: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    var onSubtitle: ((String?) -> Void)?

    func legibleOutput(
        _ output: AVPlayerItemLegibleOutput,
        didOutputAttributedStrings strings: [NSAttributedString],
        nativeSampleBuffers nativeSamples: [Any],
        forItemTime itemTime: CMTime
    ) {
        let text = strings.map(\.string).joined(separator: "\n")
        onSubtitle?(text.isEmpty ? nil : text)
    }
}

// MARK: - Episode Models

struct MacPlayerEpisodeSeason: Identifiable, Equatable {
    let seasonNumber: Int
    let episodes: [MacPlayerEpisode]

    var id: Int { seasonNumber }
}

struct MacPlayerEpisode: Identifiable, Equatable {
    let id: String
    let title: String
    let showTitle: String?
    let seasonNumber: Int
    let episodeNumber: Int
    let duration: TimeInterval
    let fileURL: URL
    let serverId: String?
    let mediaItem: MediaItem?

    init(
        id: String,
        title: String,
        showTitle: String?,
        seasonNumber: Int,
        episodeNumber: Int,
        duration: TimeInterval,
        fileURL: URL,
        serverId: String?,
        mediaItem: MediaItem?
    ) {
        self.id = id
        self.title = title
        self.showTitle = showTitle
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.duration = duration
        self.fileURL = fileURL
        self.serverId = serverId
        self.mediaItem = mediaItem
    }

    init(mediaItem: MediaItem) {
        let seasonNumber = mediaItem.seasonNumber ?? 0
        let episodeNumber = mediaItem.episodeNumber ?? 0
        self.id = "media-\(mediaItem.id.uuidString)"
        self.title = mediaItem.episodeTitle ?? mediaItem.title
        self.showTitle = mediaItem.showTitle
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.duration = mediaItem.duration
        self.fileURL = mediaItem.fileURL
        self.serverId = mediaItem.serverId
        self.mediaItem = mediaItem
    }

    init(episodeInfo: EpisodeInfo, showTitle: String?) {
        self.id = "remote-\(episodeInfo.id)"
        self.title = episodeInfo.title
        self.showTitle = showTitle
        self.seasonNumber = episodeInfo.seasonNumber
        self.episodeNumber = episodeInfo.episodeNumber
        self.duration = episodeInfo.duration
        self.fileURL = episodeInfo.streamURL
        self.serverId = episodeInfo.id
        self.mediaItem = nil
    }

    var displayTitle: String {
        title.isEmpty ? LocalizedFormat.episodeLabel(episodeNumber) : title
    }

    var episodeCode: String {
        LocalizedFormat.episodeCode(season: seasonNumber, episode: episodeNumber)
    }
}

extension VideoScaleMode {
    var avPlayerViewVideoGravity: AVLayerVideoGravity {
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

extension MacPlayerViewModel {
    var videoGravity: AVLayerVideoGravity {
        config.scaleMode.avPlayerViewVideoGravity
    }
}
