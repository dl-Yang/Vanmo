import AVFoundation
import AVKit
import AppKit
import Combine
import Foundation
import SwiftData
import VanmoCore
import VPlayer

@MainActor
final class MacPlayerViewModel: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var cacheStart: Double = 0
    @Published private(set) var cacheEnd: Double = 0
    @Published private(set) var scrubPreviewTime: TimeInterval?
    @Published private(set) var scrubPreviewImage: NSImage?
    @Published var volume: Double = 0.7
    @Published private(set) var playbackState: PlaybackState = .idle
    @Published private(set) var audioTracks: [AudioTrackInfo] = []
    @Published private(set) var subtitleTracks: [SubtitleTrackInfo] = []
    @Published private(set) var currentSubtitleContent: MacSubtitleContent?
    @Published private(set) var vplayerRenderRevision: UInt64 = 0
    @Published private(set) var vplayerSurfaceSyncRevision: UInt64 = 0
    @Published private(set) var avPlayerSurfaceRevision: UInt64 = 0
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var isPictureInPicturePossible = false
    @Published private(set) var episodeGroups: [MacPlayerEpisodeSeason] = []
    @Published private(set) var currentEpisodeID: String?
    @Published var config = PlayerConfig()
    @Published var subtitleStyle = MacSubtitleStylePreferences.load() {
        didSet { MacSubtitleStylePreferences.save(subtitleStyle) }
    }
    @Published private(set) var onlineSubtitleResults: [OnlineSubtitleResult] = []
    @Published private(set) var isSearchingOnlineSubtitles = false
    @Published private(set) var isDownloadingOnlineSubtitle = false
    @Published private(set) var downloadingOnlineSubtitleID: String?
    @Published private(set) var onlineSubtitleStatusMessage: String?
    @Published var selectedEpisodeSeason: Int?
    @Published var alertMessage: String?
    @Published private(set) var activeEngineKind: MacPlayerEngineKind = .avFoundation

    let player: AVPlayer
    let avPictureInPicture = MacAVPictureInPictureController()

    private var item: MediaItem
    private let initialStartPosition: TimeInterval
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
    private var didCleanup = false
    private var didSaveProgress = false
    private var hasPreparedPlayback = false
    private var playbackSession: EmbyPlaybackSession?
    private var didReportWatchedToServer = false
    private var legibleOutput: AVPlayerItemLegibleOutput?
    private let legibleHandler = MacLegibleOutputHandler()
    private let externalSubtitleManager = SubtitleManager()
    private var subtitleDiscoveryTask: Task<Void, Never>?
    private var externalSubtitleCueTask: Task<Void, Never>?
    private var mediaGeneration: UInt64 = 0
    private var seekRequestGeneration: UInt64 = 0
    private var vplayerEngine: MacVPlayerEngine?
    private var activeExternalSubtitleID: Int?
    private var activeEngineExternalSubtitleID: Int?
    private var externalSubtitleTracks: [SubtitleTrackInfo] = []
    private var embeddedSubtitleActive = false
    private var hasDiscSegments = false
    private weak var connectionsViewModel: MacConnectionsViewModel?

#if DEBUG
    private var avPerformanceLoadStartedAt: CFAbsoluteTime?
    private var avPerformanceBufferingStartedAt: CFAbsoluteTime?
    private var avPerformanceBufferingCount = 0
    private var avPerformanceLastSampleAt: CFAbsoluteTime = 0
    private var avPerformanceFirstObservedTime: Double?
    private var avPerformanceDidLogFirstFrame = false
#endif

    private static let externalSubtitleIDOffset = 10_000

    var usesVPlayer: Bool { activeEngineKind == .vplayer }
    var vplayerInstance: VPlayer? { usesVPlayer ? vplayerEngine?.player : nil }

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
        !episodeGroups.isEmpty
    }

    var selectedSeasonEpisodes: [MacPlayerEpisode] {
        let season = selectedEpisodeSeason ?? episodeGroups.first?.seasonNumber
        return episodeGroups.first { $0.seasonNumber == season }?.episodes ?? []
    }

    init(item: MediaItem, startPosition: TimeInterval = 0) {
        self.item = item
        self.initialStartPosition = startPosition
        self.player = AVPlayer()
        let savedRate = UserDefaults.standard.object(forKey: "playback.defaultRate") as? Double ?? 1.0
        config.playbackRate = PlayerConfig.clampedRate(Float(savedRate))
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
        do {
            try await loadAndPlayCurrentItem()
            await loadEpisodesIfNeeded(modelContext: modelContext)
        } catch is CancellationError {
            return
        } catch let error as MacPlayerPlaybackError {
            guard !didCleanup else { return }
            alertMessage = error.localizedDescription
            playbackState = .error(error.localizedDescription)
        } catch {
            guard !didCleanup else { return }
            VanmoLogger.player.error("[MacPlayerVM] load failed: \(error.localizedDescription)")
            if activeEngineKind == .vplayer {
                alertMessage = MacPlayerPlaybackError.ffmpegLoadFailed(error.localizedDescription).localizedDescription
            }
            playbackState = .error(error.localizedDescription)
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
        guard duration > 0 else { return 0 }
        return currentTime / duration
    }

    var remainingTime: TimeInterval {
        max(duration - currentTime, 0)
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
                self.playbackState = .playing
                self.isPlaying = true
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
        seek(toSeconds: duration * clamped)
    }

    func updateScrub(to progress: Double) {
        let clamped = min(max(progress, 0), 1)
        let time = duration * clamped
        scrubPreviewTime = time
        requestScrubPreview(at: time)
    }

    func commitScrub(to progress: Double) {
        scrubPreviewTask?.cancel()
        scrubPreviewTime = nil
        scrubPreviewImage = nil
        seek(to: progress)
        notePrefetchPlayheadIfNeeded(time: duration * min(max(progress, 0), 1), force: true)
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
        volume = min(max(value, 0), 1)
        if usesVPlayer {
            vplayerEngine?.setVolume(Float(volume))
        } else {
            player.volume = Float(volume)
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
        Task {
            let applied = await applySubtitleSelection(index)
            guard applied else { return }
            config.selectedSubtitleTrack = index
            persistSubtitlePreference(for: index)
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

    func playEpisode(_ episode: MacPlayerEpisode) async {
        guard !didCleanup else { return }
        guard episode.id != currentEpisodeID else {
            return
        }

        saveProgress()
        didSaveProgress = false

        let stopPosition = currentTime
        let previousSession = playbackSession
        playbackSession = nil
        await previousSession?.stopped(position: stopPosition)

        await unregisterPrefetchIfNeeded()
        stopActiveEngines()

        if let mediaItem = episode.mediaItem {
            item = mediaItem
        } else {
            item = makeMediaItem(from: episode)
        }
        currentEpisodeID = episode.id
        didReportWatchedToServer = false

        do {
            try await loadAndPlayCurrentItem()
        } catch is CancellationError {
            return
        } catch let error as MacPlayerPlaybackError {
            VanmoLogger.player.error("[MacPlayerVM] episode switch failed: \(error.localizedDescription)")
            alertMessage = error.localizedDescription
            playbackState = .error(error.localizedDescription)
        } catch {
            VanmoLogger.player.error("[MacPlayerVM] episode switch failed: \(error.localizedDescription)")
            if activeEngineKind == .vplayer {
                alertMessage = MacPlayerPlaybackError.ffmpegLoadFailed(error.localizedDescription).localizedDescription
            }
            playbackState = .error(error.localizedDescription)
        }
    }

    // MARK: - Load & Play

    private func loadAndPlayCurrentItem() async throws {
        try throwIfInactive()
        subtitleDiscoveryTask?.cancel()
        subtitleDiscoveryTask = nil
        externalSubtitleCueTask?.cancel()
        externalSubtitleCueTask = nil
        mediaGeneration &+= 1
        seekRequestGeneration &+= 1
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

        let originalURL = await resolveCloudDriveStreamURLIfNeeded(resolvedURL)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        let engineKind = MacPlayerEngineFactory.engineKind(for: originalURL)
        switch engineKind {
        case .unsupportedDisc:
            throw MacPlayerPlaybackError.unsupportedDiscFormat
        case .vplayer:
            try await loadWithVPlayer(originalURL: originalURL, generation: generation)
        case .avFoundation:
            try await loadWithAVPlayer(originalURL: originalURL, generation: generation)
        }
    }

    private func loadWithAVPlayer(originalURL: URL, generation: UInt64) async throws {
        activeEngineKind = .avFoundation
        avPlayerSurfaceRevision &+= 1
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

        let loadURL: URL
        let headerProvider = cloudDriveStreamingHeaderProvider()
        var usesPrefetch = false

        if originalURL.isFileURL || Self.shouldBypassPrefetch(for: originalURL) {
            loadURL = originalURL
            if originalURL.isFileURL {
                showsFullLocalCache = true
                cacheStart = 0
                cacheEnd = 1
            }
            if PrefetchConfig.isMediaServerPlaylist(originalURL) {
                VanmoLogger.player.info("[MacPlayerVM] media-server playlist, skip prefetch")
#if DEBUG
                VanmoLogger.prefetch.info("[Debug][Prefetch] event=skip reason=mediaServerPlaylist")
#endif
            }
        } else if usesOfficialDownloadLink() {
            try await requireOfficialDownloadHeaders(headerProvider)
            guard generation == mediaGeneration else { return }
            loadURL = originalURL
            VanmoLogger.player.info("[MacPlayerVM] official download link, skip prefetch")
        } else if let registration = await PrefetchProxy.shared.register(
            originalURL: originalURL,
            headerProvider: headerProvider
        ) {
            try throwIfInactive()
            guard generation == mediaGeneration else {
                await PrefetchProxy.shared.unregister(token: registration.token)
                return
            }
            loadURL = registration.url
            prefetchRegistration = registration
            playbackLoadURL = registration.url
            usesPrefetch = true
            VanmoLogger.player.info("[MacPlayerVM] using prefetch proxy for remote URL")
#if DEBUG
            Self.logMediaServerPrefetchRegistration(originalURL)
#endif
        } else {
            loadURL = originalURL
            VanmoLogger.player.info("[MacPlayerVM] prefetch unavailable, loading remote URL directly")
        }

        playbackLoadURL = loadURL
        let playerItem = await makePlayerItem(
            url: loadURL,
            headerProvider: usesPrefetch ? nil : headerProvider
        )
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        attachLegibleOutput(to: playerItem)
        player.replaceCurrentItem(with: playerItem)
        playbackState = .loading

        let assetDuration = try? await playerItem.asset.load(.duration)
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        if let assetDuration, assetDuration.isNumeric {
            duration = assetDuration.seconds
        } else if item.duration > 0 {
            duration = item.duration
        }

        audioTracks = await availableAudioTracks(for: playerItem)
        let embeddedTracks = await availableSubtitleTracks(for: playerItem)
        guard generation == mediaGeneration else { return }
        subtitleTracks = embeddedTracks
        await applyPreferredSubtitleIfNeeded(generation: generation)
        guard generation == mediaGeneration else { return }

        let seekPosition = resolvedStartPosition()
        pendingPrefetchStart = seekPosition > 1 ? seekPosition : nil
        setupItemObservers(for: playerItem)
        if seekPosition > 0 {
            seek(toSeconds: seekPosition)
        }

        hasPreparedPlayback = true
        player.rate = config.playbackRate
        isPlaying = config.playbackRate > 0
        preparePlaybackSession()
        Task {
            guard generation == mediaGeneration else { return }
            await playbackSession?.started(position: seekPosition)
        }
        scheduleExternalSubtitleDiscovery(
            for: originalURL,
            embeddedTracks: embeddedTracks,
            generation: generation
        )
    }

    private func loadWithVPlayer(originalURL: URL, generation: UInt64) async throws {
        activeEngineKind = .vplayer
        avPictureInPicture.tearDown()

        let discSegments = try await resolveLocalBDMVSegmentsIfNeeded(for: originalURL)
        hasDiscSegments = !discSegments.isEmpty
        let loadURL: URL
        let headerProvider = cloudDriveStreamingHeaderProvider()
        var usesPrefetch = false

        if !discSegments.isEmpty || originalURL.isFileURL || Self.shouldBypassPrefetch(for: originalURL) {
            loadURL = discSegments.first?.url ?? originalURL
            if !discSegments.isEmpty || originalURL.isFileURL {
                showsFullLocalCache = true
                cacheStart = 0
                cacheEnd = 1
            }
            if PrefetchConfig.isMediaServerPlaylist(originalURL) {
                VanmoLogger.player.info("[MacPlayerVM] media-server playlist, skip prefetch")
#if DEBUG
                VanmoLogger.prefetch.info("[Debug][Prefetch] event=skip reason=mediaServerPlaylist")
#endif
            }
        } else if usesOfficialDownloadLink() {
            try await requireOfficialDownloadHeaders(headerProvider)
            guard generation == mediaGeneration else { return }
            loadURL = originalURL
            VanmoLogger.player.info("[MacPlayerVM] VPlayer official download link, skip prefetch")
        } else if let registration = await PrefetchProxy.shared.register(
            originalURL: originalURL,
            headerProvider: headerProvider
        ) {
            try throwIfInactive()
            guard generation == mediaGeneration else {
                await PrefetchProxy.shared.unregister(token: registration.token)
                return
            }
            loadURL = registration.url
            prefetchRegistration = registration
            playbackLoadURL = registration.url
            usesPrefetch = true
            VanmoLogger.player.info("[MacPlayerVM] VPlayer using prefetch proxy for remote URL")
#if DEBUG
            Self.logMediaServerPrefetchRegistration(originalURL)
#endif
        } else {
            loadURL = originalURL
            VanmoLogger.player.info("[MacPlayerVM] VPlayer prefetch unavailable, loading remote URL directly")
        }

        playbackLoadURL = loadURL
        let headers: [String: String]
        if usesPrefetch || loadURL.isFileURL {
            headers = [:]
        } else if usesOfficialDownloadLink() {
            headers = try await requireOfficialDownloadHeaders(headerProvider)
        } else {
            headers = await headerProvider?() ?? [:]
        }
        playbackLoadHeaders = headers
        try throwIfInactive()
        guard generation == mediaGeneration else { return }

        let engine = MacVPlayerEngine()
        vplayerEngine = engine
        let seekPosition = resolvedStartPosition()
        pendingPrefetchStart = seekPosition > 1 ? seekPosition : nil
        setupVPlayerObservers(for: engine)
        engine.setVolume(Float(volume))
        engine.setScaleMode(config.scaleMode)

        playbackState = .loading
        let startTime = seekPosition > 0 ? CMTime(seconds: seekPosition, preferredTimescale: 600) : nil

        do {
            if !discSegments.isEmpty {
                try await engine.load(
                    segments: discSegments,
                    startPosition: startTime,
                    preserveLoadingStateUntilPlay: true
                )
            } else {
                try await engine.load(
                    url: loadURL,
                    headers: headers,
                    startPosition: startTime,
                    isLiveStream: item.isLiveStream,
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
        } else if item.duration > 0 {
            duration = item.duration
        }

        engine.playbackRate = config.playbackRate
        engine.play()
        let engineSeconds = engine.player.currentTime
        if engineSeconds.isFinite, engineSeconds > 0.1 {
            currentTime = engineSeconds
        } else {
            currentTime = seekPosition
        }
        isPlaying = true
        playbackState = .playing
        audioTracks = await engine.availableAudioTracks()
        let embeddedTracks = await engine.availableSubtitleTracks()
        guard generation == mediaGeneration else { return }
        subtitleTracks = embeddedTracks
        await applyPreferredSubtitleIfNeeded(generation: generation)
        guard generation == mediaGeneration else { return }
        preparePlaybackSession()
        Task {
            guard generation == mediaGeneration else { return }
            await playbackSession?.started(position: seekPosition)
        }
        scheduleExternalSubtitleDiscovery(
            for: originalURL,
            embeddedTracks: embeddedTracks,
            generation: generation
        )
    }

    private func resolveLocalBDMVSegmentsIfNeeded(for url: URL) async throws -> [MacVPlayerSegmentInput] {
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
            throw MacPlayerPlaybackError.fileNotAccessible("原盘解析失败：未找到可播放的原盘片段")
        }
        let standardized = url.standardizedFileURL
        let components = standardized.pathComponents
        let bdmvRoot: URL?
        if let index = components.lastIndex(where: { $0.uppercased() == "BDMV" }) {
            bdmvRoot = URL(fileURLWithPath: NSString.path(withComponents: Array(components[0...index])), isDirectory: true)
        } else {
            bdmvRoot = standardized.lastPathComponent.uppercased() == "BDMV" ? standardized : nil
        }
        guard let root = bdmvRoot else {
            throw MacPlayerPlaybackError.fileNotAccessible("原盘解析失败：无法定位 BDMV 根目录")
        }
        let bdmvParent = root.deletingLastPathComponent()
        return playlist.segments.map { segment in
            MacVPlayerSegmentInput(
                url: bdmvParent.appendingPathComponent(segment.relativePath),
                duration: segment.duration > 0 ? segment.duration : nil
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
            subtitleTracks = embeddedTracks + tracks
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
        itemCancellables.removeAll()
        vpCancellables.removeAll()
        scrubPreviewLane.close()
        avPictureInPicture.tearDown()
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
                case .paused, .ended, .error:
                    isPlaying = false
                case .buffering:
                    break
                default:
                    break
                }
                if case .ended = state {
                    handlePlaybackEnded()
                }
            }
            .store(in: &vpCancellables)

        engine.currentTimePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] time in
                guard let self else { return }
                currentTime = time.seconds
                reportPlaybackTimeUpdate(at: time.seconds)
                notePrefetchPlayheadIfNeeded(time: time.seconds)
            }
            .store(in: &vpCancellables)

        engine.durationPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] time in
                guard let self, time.seconds.isFinite, time.seconds > 0 else { return }
                duration = time.seconds
                notePrefetchPlayheadIfNeeded(time: currentTime, force: true)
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
                self?.vplayerSurfaceSyncRevision = revision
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
            guard !hasDiscSegments else { return }
            scrubPreviewLane.onFrame = { [weak self] image in
                self?.scrubPreviewImage = image
            }
            scrubPreviewLane.request(at: time, url: url, headers: playbackLoadHeaders)
            return
        }
        scrubPreviewTask = Task { [weak self] in
            let image = await Self.previewImage(at: time, url: url)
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
        currentTime = 0
        duration = 0
        cacheStart = 0
        cacheEnd = 0
        showsFullLocalCache = false
        lastPrefetchNoteTime = -.infinity
        pendingPrefetchStart = nil
        scrubPreviewTime = nil
        scrubPreviewImage = nil
        playbackLoadURL = nil
        playbackLoadHeaders = [:]
        audioTracks = []
        subtitleTracks = []
        currentSubtitleContent = nil
        activeExternalSubtitleID = nil
        activeEngineExternalSubtitleID = nil
        embeddedSubtitleActive = false
        hasDiscSegments = false
        externalSubtitleTracks = []
        onlineSubtitleResults = []
        onlineSubtitleStatusMessage = nil
        Task {
            await externalSubtitleManager.clear()
        }
    }

    private func attachLegibleOutput(to playerItem: AVPlayerItem) {
        legibleOutput = nil
        let output = AVPlayerItemLegibleOutput()
        output.setDelegate(legibleHandler, queue: .main)
        output.suppressesPlayerRendering = true
        playerItem.add(output)
        legibleOutput = output
    }

    private func throwIfInactive() throws {
        try Task.checkCancellation()
        guard !didCleanup else { throw CancellationError() }
    }

    private func makePlayerItem(
        url: URL,
        headerProvider: (() async -> [String: String])?
    ) async -> AVPlayerItem {
        guard !url.isFileURL, let headerProvider else {
            return AVPlayerItem(url: url)
        }

        let headers = await headerProvider()
        guard !headers.isEmpty else {
            return AVPlayerItem(url: url)
        }

        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
        )
        return AVPlayerItem(asset: asset)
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
                case .waitingToPlayAtSpecifiedRate:
                    self.playbackState = .buffering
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

#if DEBUG
        playerItem.publisher(for: \.status)
            .filter { $0 == .readyToPlay }
            .prefix(1)
            .sink { [weak self] _ in
                guard let self, let startedAt = self.avPerformanceLoadStartedAt else { return }
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=ready platform=macos engine=av elapsedMs=\(elapsedMs, privacy: .public)")
            }
            .store(in: &itemCancellables)
#endif

        playerItem.publisher(for: \.loadedTimeRanges)
            .receive(on: RunLoop.main)
            .sink { [weak self] ranges in
                guard let self, self.duration > 0 else { return }
                guard self.prefetchRegistration == nil, !self.showsFullLocalCache else { return }
                let playhead = self.currentTime
                let match = ranges.first { range in
                    let value = range.timeRangeValue
                    let start = value.start.seconds
                    let end = start + value.duration.seconds
                    return playhead >= start - 0.25 && playhead <= end + 0.25
                }?.timeRangeValue ?? ranges.first?.timeRangeValue
                guard let first = match else { return }
                let start = first.start.seconds / self.duration
                let end = (first.start.seconds + first.duration.seconds) / self.duration
                self.cacheStart = min(max(start, 0), 1)
                self.cacheEnd = min(max(end, 0), 1)
            }
            .store(in: &itemCancellables)

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            self.currentTime = time.seconds
            if self.duration <= 0,
               let itemDuration = self.player.currentItem?.duration.seconds,
               itemDuration.isFinite {
                self.duration = itemDuration
            }
            self.updateExternalSubtitle(at: time.seconds)
            self.reportPlaybackTimeUpdate(at: time.seconds)
            self.notePrefetchPlayheadIfNeeded(time: time.seconds)
#if DEBUG
            self.logAVPerformanceSampleIfNeeded(time: time.seconds)
#endif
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
        guard autoPlayNext, let next = nextEpisode(after: currentEpisode) else { return }

        Task {
            await playEpisode(next)
        }
    }

    private var currentEpisode: MacPlayerEpisode? {
        episodeGroups
            .flatMap(\.episodes)
            .first { $0.id == currentEpisodeID }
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
        let clamped = min(max(seconds, 0), max(duration, 0))
        seekRequestGeneration &+= 1
        let seekGeneration = seekRequestGeneration
        let itemGeneration = mediaGeneration
        if usesVPlayer {
            Task { [weak self] in
                guard let self else { return }
                await vplayerEngine?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
                guard seekRequestGeneration == seekGeneration,
                      mediaGeneration == itemGeneration else { return }
                currentTime = clamped
                updateExternalSubtitle(at: clamped)
                await playbackSession?.progress(
                    position: clamped,
                    isPaused: playbackState == .paused || playbackState == .ended,
                    event: .seek,
                    force: true
                )
            }
            return
        }
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        currentTime = clamped
        updateExternalSubtitle(at: clamped)
        Task { [weak self] in
            guard let self,
                  seekRequestGeneration == seekGeneration,
                  mediaGeneration == itemGeneration else { return }
            await playbackSession?.progress(
                position: clamped,
                isPaused: playbackState == .paused || playbackState == .ended,
                event: .seek,
                force: true
            )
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
                language: option.locale?.languageCode,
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
                language: option.locale?.languageCode,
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
        generation: UInt64? = nil
    ) async -> Bool {
        guard isCurrentMediaGeneration(generation) else { return false }
        embeddedSubtitleActive = false
        currentSubtitleContent = nil

        guard let index else {
            activeExternalSubtitleID = nil
            activeEngineExternalSubtitleID = nil
            await externalSubtitleManager.clear()
            guard isCurrentMediaGeneration(generation) else { return false }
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
                guard isCurrentMediaGeneration(generation) else { return false }
                activeExternalSubtitleID = nil
                activeEngineExternalSubtitleID = track.id
                embeddedSubtitleActive = true
                do {
                    try await vplayerEngine.selectExternalSubtitle(url: fileURL, delay: config.subtitleDelay)
                    guard isCurrentMediaGeneration(generation) else { return false }
                    return true
                } catch {
                    guard isCurrentMediaGeneration(generation) else { return false }
                    embeddedSubtitleActive = false
                    activeExternalSubtitleID = nil
                    activeEngineExternalSubtitleID = nil
                    alertMessage = error.localizedDescription
                    return false
                }
            }
            await selectEmbeddedSubtitleTrack(nil)
            guard isCurrentMediaGeneration(generation) else { return false }
            switch SubtitleFormat.detect(from: fileURL) {
            case .srt, .vtt:
                do {
                    try await externalSubtitleManager.load(from: fileURL)
                    guard isCurrentMediaGeneration(generation) else { return false }
                    await externalSubtitleManager.setDelay(config.subtitleDelay)
                    guard isCurrentMediaGeneration(generation) else { return false }
                    activeExternalSubtitleID = track.id
                    activeEngineExternalSubtitleID = nil
                    updateExternalSubtitle(at: currentTime)
                    return true
                } catch {
                    guard isCurrentMediaGeneration(generation) else { return false }
                    activeExternalSubtitleID = nil
                    alertMessage = error.localizedDescription
                    return false
                }
            case .ass:
                alertMessage = L10n.tr("Mac 播放器暂不支持 ASS 外挂字幕")
                return false
            case .unknown:
                alertMessage = L10n.tr("不支持的字幕格式")
                return false
            }
        }

        activeExternalSubtitleID = nil
        activeEngineExternalSubtitleID = nil
        await externalSubtitleManager.clear()
        guard isCurrentMediaGeneration(generation) else { return false }
        if usesVPlayer {
            vplayerEngine?.clearExternalSubtitle()
            embeddedSubtitleActive = true
            await vplayerEngine?.selectSubtitleTrack(index: index)
            guard isCurrentMediaGeneration(generation) else { return false }
            return true
        }
        await selectEmbeddedSubtitleTrack(index)
        guard isCurrentMediaGeneration(generation) else { return false }
        embeddedSubtitleActive = true
        return true
    }

    private func isCurrentMediaGeneration(_ generation: UInt64?) -> Bool {
        generation == nil || generation == mediaGeneration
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
            _ = await applySubtitleSelection(nil, generation: generation)
            return
        case .track(let savedIndex):
            if await applySubtitleSelection(savedIndex, generation: generation),
               isCurrentMediaGeneration(generation) {
                config.selectedSubtitleTrack = savedIndex
            }
            return
        case .none:
            break
        }

        let subtitleAutoLoad = UserDefaults.standard.object(forKey: "subtitle.autoLoad") as? Bool ?? true
        if !subtitleAutoLoad {
            config.selectedSubtitleTrack = nil
            _ = await applySubtitleSelection(nil, generation: generation)
            return
        }

        let preferredLanguage = UserDefaults.standard.string(forKey: "subtitle.preferredLanguage") ?? "zh"
        guard let preferredIndex = preferredSubtitleIndex(for: preferredLanguage, tracks: subtitleTracks) else {
            return
        }

        if await applySubtitleSelection(preferredIndex, generation: generation),
           isCurrentMediaGeneration(generation) {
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

    // MARK: - Episodes

    private func loadEpisodesIfNeeded(modelContext: ModelContext?) async {
        guard isEpisodeSelectableItem else {
            episodeGroups = []
            selectedEpisodeSeason = nil
            currentEpisodeID = nil
            return
        }

        var episodes = loadLocalEpisodes(modelContext: modelContext)
        if episodes.count <= 1 {
            episodes = await loadRemoteEpisodes()
        }

        episodeGroups = groupedEpisodes(from: episodes)
        selectedEpisodeSeason = item.seasonNumber ?? episodeGroups.first?.seasonNumber
        currentEpisodeID = episodes.first { matchesCurrentItem($0) }?.id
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

    private func loadRemoteEpisodes() async -> [MacPlayerEpisode] {
        guard let seriesId = item.seriesId ?? (item.mediaType == .tvShow ? item.serverId : nil) else {
            return []
        }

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
        return episode.fileURL == item.fileURL
            && episode.seasonNumber == item.seasonNumber
            && episode.episodeNumber == item.episodeNumber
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
        guard !didSaveProgress, !item.isLiveStream, !item.isDeleted else { return }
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
        guard playbackSession?.isEnabled == true else { return }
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

    private func resolveCloudDriveStreamURLIfNeeded(_ url: URL) async -> URL {
        guard PlaybackURLResolver.isPlaceholder(url),
              let connectionId = item.sourceConnectionId,
              let modelContext else { return url }

        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        guard let connection = try? modelContext.fetch(descriptor).first else {
            return url
        }

        let service = RemoteServiceFactory.create(for: connection.type)
        do {
            let password = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
            try await service.connect(config: ConnectionConfig(from: connection, password: password))
            defer { Task { await service.disconnect() } }
            return try await PlaybackURLResolver.resolvePlaybackURL(item: item, service: service)
        } catch {
            VanmoLogger.player.error("[MacPlayerVM] 重新解析 \(connection.type.displayName) 播放地址失败，回退到缓存 URL: \(error.localizedDescription)")
            return url
        }
    }

    private func requireOfficialDownloadHeaders(
        _ headerProvider: (() async -> [String: String])?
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

    private func cloudDriveStreamingHeaderProvider() -> (() async -> [String: String])? {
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
