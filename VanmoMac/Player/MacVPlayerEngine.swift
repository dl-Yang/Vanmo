import AppKit
import AVFoundation
import AVKit
import Combine
import Foundation
import VanmoCore
import VPlayer
import VPlayerConfig
import VPlayerTypes

struct MacVPlayerSegmentInput: Sendable {
    let url: URL
    let duration: TimeInterval?
}

@MainActor
final class MacVPlayerEngine: NSObject, ObservableObject {
    private let stateSubject = CurrentValueSubject<VanmoCore.PlaybackState, Never>(.idle)
    private let currentTimeSubject = CurrentValueSubject<CMTime, Never>(.zero)
    private let durationSubject = CurrentValueSubject<CMTime, Never>(.zero)
    private let bufferProgressSubject = CurrentValueSubject<Double, Never>(0)
    private let subtitleContentSubject = CurrentValueSubject<MacSubtitleContent?, Never>(nil)
    private let renderRevisionSubject = CurrentValueSubject<UInt64, Never>(0)

    var statePublisher: AnyPublisher<VanmoCore.PlaybackState, Never> { stateSubject.eraseToAnyPublisher() }
    var currentTimePublisher: AnyPublisher<CMTime, Never> { currentTimeSubject.eraseToAnyPublisher() }
    var durationPublisher: AnyPublisher<CMTime, Never> { durationSubject.eraseToAnyPublisher() }
    var bufferProgressPublisher: AnyPublisher<Double, Never> { bufferProgressSubject.eraseToAnyPublisher() }
    var subtitleContentPublisher: AnyPublisher<MacSubtitleContent?, Never> { subtitleContentSubject.eraseToAnyPublisher() }
    var renderRevisionPublisher: AnyPublisher<UInt64, Never> { renderRevisionSubject.eraseToAnyPublisher() }

    var state: VanmoCore.PlaybackState { stateSubject.value }
    var duration: CMTime { durationSubject.value }

    var playbackRate: Float = 1.0 {
        didSet {
            let clamped = PlayerConfig.clampedRate(playbackRate)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            try? player.setRate(clamped)
        }
    }

    private struct EngineConfigSignature: Equatable {
        let hardwareDecoding: Bool
        let audioMode: AudioOutputMode
    }

    private(set) var player: VPlayer
    private var configSignature: EngineConfigSignature
    private var scaleMode: VideoScaleMode = .fit
    private var volumeValue: Float = 0.7

    private var eventTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var configuredStartPosition: Double?
    private var expectedInitialPosition: Double?
    private var initialResumeGuardDeadline: CFAbsoluteTime = 0
    private var latestErrorMessage: String?
    private var currentDurationSeconds: Double = 0
    private var lastSubtitleDelay: TimeInterval = 0
    private var audioTrackMap: [Int: AudioTrackID] = [:]
    private var embeddedSubtitleMap: [Int: SubtitleTrackID] = [:]
    private(set) var availableChapters: [VanmoCore.Chapter] = []

#if DEBUG
    private var performanceLoadStartedAt: CFAbsoluteTime?
    private var performanceBufferingStartedAt: CFAbsoluteTime?
    private var performanceBufferingCount = 0
    private var performanceLastSampleAt: CFAbsoluteTime = 0
    private var performanceLastBytesRead: Int64 = 0
    private var performanceLastDroppedFrames = 0
    private var performanceDidLogFirstFrame = false
#endif

    override init() {
        let signature = Self.currentSignature()
        self.configSignature = signature
        self.player = VPlayer(configuration: Self.makeConfiguration(signature: signature, scaleMode: .fit, volume: 0.7))
        super.init()
        subscribeToPlayer(player)
    }

    deinit {
        eventTask?.cancel()
    }

    func load(
        url: URL,
        headers: [String: String] = [:],
        startPosition: CMTime? = nil,
        isLiveStream: Bool = false
    ) async throws {
        let playbackURL = url.isFileURL ? URL(fileURLWithPath: url.path, isDirectory: false) : url
        VanmoLogger.player.info("[MacVPlayerEngine] load() url=\(playbackURL.safePlaybackLogDescription, privacy: .public)")
        try await performLoad(startPosition: startPosition) { instance in
            if playbackURL.isFileURL && !PrefetchConfig.isPlaylist(playbackURL) {
                return try await instance.open(url: playbackURL)
            }
            let network = Self.makeNetworkConfiguration(
                url: playbackURL,
                headers: headers,
                isLiveStream: isLiveStream
            )
            return try await instance.open(url: playbackURL, network: network)
        }
    }

    func load(segments: [MacVPlayerSegmentInput], startPosition: CMTime? = nil) async throws {
        VanmoLogger.player.info("[MacVPlayerEngine] load(segments:) count=\(segments.count, privacy: .public)")
        let mapped = segments.map { MediaSegment(url: $0.url, duration: $0.duration) }
        try await performLoad(startPosition: startPosition) { instance in
            try await instance.open(segments: mapped)
        }
    }

    private func performLoad(
        startPosition: CMTime?,
        openAction: (VPlayer) async throws -> MediaInfo
    ) async throws {
        loadGeneration &+= 1
        let generation = loadGeneration

#if DEBUG
        resetPerformanceDiagnostics()
        performanceLoadStartedAt = CFAbsoluteTimeGetCurrent()
#endif
        stateSubject.send(.loading)
        latestErrorMessage = nil
        currentDurationSeconds = 0
        availableChapters = []
        audioTrackMap = [:]
        embeddedSubtitleMap = [:]
        subtitleContentSubject.send(nil)
        bufferProgressSubject.send(0)

        let requestedStart: Double? = {
            guard let seconds = startPosition?.seconds, seconds.isFinite, seconds > 0.1 else { return nil }
            return seconds
        }()
        await recreatePlayerIfNeededOrStop(startPosition: requestedStart)
        guard generation == loadGeneration else { throw CancellationError() }

        let targetPlayer = player
        targetPlayer.setVideoConfiguration(Self.makeVideoOutputConfig(scaleMode: scaleMode))
        targetPlayer.setVolume(volumeValue)
        try? targetPlayer.setRate(playbackRate)
        if let requestedStart {
            expectedInitialPosition = requestedStart
            initialResumeGuardDeadline = CFAbsoluteTimeGetCurrent() + 5.0
        } else {
            expectedInitialPosition = nil
            initialResumeGuardDeadline = 0
        }

        do {
            let info = try await openAction(targetPlayer)
            guard generation == loadGeneration else {
                await targetPlayer.stop()
                throw CancellationError()
            }
            applyMediaInfo(info, from: targetPlayer)

            if let startPosition, startPosition.seconds > 0.1 {
                let seekTarget = currentDurationSeconds > 0
                    ? min(startPosition.seconds, max(0, currentDurationSeconds - 0.5))
                    : startPosition.seconds
                if seekTarget > 0.1 {
                    expectedInitialPosition = seekTarget
                    initialResumeGuardDeadline = CFAbsoluteTimeGetCurrent() + 5.0
                    let current = targetPlayer.currentTime
                    if current.isFinite, abs(current - seekTarget) <= 2.0, current > 0.1 {
                        currentTimeSubject.send(CMTime(seconds: current, preferredTimescale: 600))
                        VanmoLogger.player.info("[MacVPlayerEngine] initial seek succeeded target=\(seekTarget, privacy: .public) actual=\(current, privacy: .public) attempt=open")
                    } else {
                        try await seekToInitialPosition(
                            seekTarget,
                            on: targetPlayer,
                            generation: generation
                        )
                    }
                }
            }

            if case .loading = state {
                stateSubject.send(.paused)
            }
            refreshSubtitles(at: targetPlayer.currentTime)

#if DEBUG
            if let startedAt = performanceLoadStartedAt {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                let hw = configSignature.hardwareDecoding
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=ready platform=macos engine=vplayer elapsedMs=\(elapsedMs, privacy: .public) hardware=\(hw, privacy: .public)")
            }
#endif
        } catch is CancellationError {
            throw CancellationError()
        } catch let vError as VPlayerError where vError == .cancelled {
            throw CancellationError()
        } catch {
            guard generation == loadGeneration else { throw CancellationError() }
            let message = error.localizedDescription
            latestErrorMessage = message
            stateSubject.send(.error(message))
            throw error
        }
    }

    func play() {
        player.play()
        stateSubject.send(.playing)
    }

    func pause() {
        player.pause()
        stateSubject.send(.paused)
    }

    func seek(to time: CMTime) async {
        let seconds = time.seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        expectedInitialPosition = nil
        initialResumeGuardDeadline = 0
        let target = currentDurationSeconds > 0 ? min(seconds, currentDurationSeconds) : seconds
        let generation = loadGeneration
        let targetPlayer = player
        let wasPlaying = state == .playing || state == .buffering
#if DEBUG
        let startedAt = CFAbsoluteTimeGetCurrent()
#endif
        do {
            try await targetPlayer.seek(to: target)
        } catch let vError as VPlayerError where vError == .cancelled {
            return
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadGeneration, player === targetPlayer else { return }
            VanmoLogger.player.error("[MacVPlayerEngine] seek failed: \(error.localizedDescription, privacy: .public)")
            let actual = targetPlayer.currentTime
            if actual.isFinite, actual >= 0 {
                currentTimeSubject.send(CMTime(seconds: actual, preferredTimescale: 600))
                refreshSubtitles(at: actual)
            }
            return
        }
        guard generation == loadGeneration, player === targetPlayer else { return }
        let settled = targetPlayer.currentTime.isFinite && targetPlayer.currentTime >= 0 ? targetPlayer.currentTime : target
        currentTimeSubject.send(CMTime(seconds: settled, preferredTimescale: 600))
        refreshSubtitles(at: settled)
        if wasPlaying && state != .playing {
            play()
        }
#if DEBUG
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=seekEnd platform=macos engine=vplayer elapsedMs=\(elapsedMs, privacy: .public)")
#endif
    }

    func stop() {
        loadGeneration &+= 1
        expectedInitialPosition = nil
        initialResumeGuardDeadline = 0
        availableChapters = []
        audioTrackMap = [:]
        embeddedSubtitleMap = [:]
        latestErrorMessage = nil
        currentDurationSeconds = 0
        stateSubject.send(.idle)
        currentTimeSubject.send(.zero)
        durationSubject.send(.zero)
        bufferProgressSubject.send(0)
        subtitleContentSubject.send(nil)

        let instance = player
        let previousStop = stopTask
        stopTask = Task { @MainActor in
            await previousStop?.value
            await instance.stop()
        }
    }

    func setVolume(_ value: Float) {
        volumeValue = min(max(value, 0), 1)
        player.setVolume(volumeValue)
    }

    func setScaleMode(_ mode: VideoScaleMode) {
        scaleMode = mode
        player.setVideoConfiguration(Self.makeVideoOutputConfig(scaleMode: mode))
    }

    func selectAudioTrack(index: Int) async {
        if audioTrackMap.isEmpty {
            _ = await availableAudioTracks()
        }
        guard let trackID = audioTrackMap[index] else { return }
        do {
            try await player.selectAudioTrack(trackID)
        } catch {
            VanmoLogger.player.error("[MacVPlayerEngine] selectAudioTrack failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func selectSubtitleTrack(index: Int?) async {
        guard let index else {
            try? await player.selectSubtitleTrack(nil)
            subtitleContentSubject.send(nil)
            return
        }
        if embeddedSubtitleMap.isEmpty {
            _ = await availableSubtitleTracks()
        }
        guard let trackID = embeddedSubtitleMap[index] else { return }
        do {
            try await player.selectSubtitleTrack(trackID)
            player.setSubtitleDelay(lastSubtitleDelay)
            refreshSubtitles(at: player.currentTime)
        } catch {
            VanmoLogger.subtitle.error("[MacVPlayerEngine] selectSubtitleTrack failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func selectExternalSubtitle(url: URL, delay: TimeInterval) async throws {
        player.clearExternalSubtitles()
        _ = try await player.loadExternalSubtitle(url: url)
        lastSubtitleDelay = delay
        player.setSubtitleDelay(delay)
        MacSubtitleFontRegistry.shared.register(player.subtitleFonts)
        refreshSubtitles(at: player.currentTime)
        VanmoLogger.subtitle.info("[MacVPlayerEngine] external subtitle loaded: \(url.lastPathComponent, privacy: .public)")
    }

    func clearExternalSubtitle() {
        player.clearExternalSubtitles()
        subtitleContentSubject.send(nil)
    }

    func setSubtitleDelay(_ delay: TimeInterval) {
        lastSubtitleDelay = delay
        player.setSubtitleDelay(delay)
        refreshSubtitles(at: player.currentTime)
    }

    func availableAudioTracks() async -> [VanmoCore.AudioTrackInfo] {
        let tracks = player.audioTracks
        var mapping: [Int: AudioTrackID] = [:]
        let result = tracks.enumerated().map { index, track -> VanmoCore.AudioTrackInfo in
            mapping[index] = track.id
            return VanmoCore.AudioTrackInfo(
                id: index,
                language: track.language,
                title: track.title,
                codec: Self.formatAudioCodec(track.codecName),
                channels: track.channels > 0 ? track.channels : nil
            )
        }
        audioTrackMap = mapping
        return result
    }

    func availableSubtitleTracks() async -> [VanmoCore.SubtitleTrackInfo] {
        let tracks = player.subtitleTracks.filter { $0.kind == .embedded }
        var mapping: [Int: SubtitleTrackID] = [:]
        let result = tracks.enumerated().map { index, track -> VanmoCore.SubtitleTrackInfo in
            mapping[index] = track.id
            return VanmoCore.SubtitleTrackInfo(
                id: index,
                language: track.language,
                title: track.title,
                isEmbedded: true,
                fileURL: nil
            )
        }
        embeddedSubtitleMap = mapping
        return result
    }

    // MARK: - Private

    private func recreatePlayerIfNeededOrStop(startPosition: Double?) async {
        await stopTask?.value
        stopTask = nil

        let desired = Self.currentSignature()
        if desired != configSignature || startPosition != configuredStartPosition {
            eventTask?.cancel()
            await player.shutdown()
            configSignature = desired
            configuredStartPosition = startPosition
            let nextPlayer = VPlayer(
                configuration: Self.makeConfiguration(
                    signature: desired,
                    scaleMode: scaleMode,
                    volume: volumeValue,
                    startPosition: startPosition
                )
            )
            player = nextPlayer
            subscribeToPlayer(nextPlayer)
            renderRevisionSubject.send(renderRevisionSubject.value &+ 1)
        } else {
            await player.stop()
        }
    }

    private func subscribeToPlayer(_ instance: VPlayer) {
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self, weak instance] in
            guard let instance else { return }
            for await event in instance.events {
                guard let self, self.player === instance else { return }
                self.handlePlaybackEvent(event)
            }
        }
    }

    private func handlePlaybackEvent(_ event: PlaybackEvent) {
        switch event {
        case .ready(let info):
            applyMediaInfo(info, from: player)
        case .firstFrame:
#if DEBUG
            if !performanceDidLogFirstFrame, let startedAt = performanceLoadStartedAt {
                performanceDidLogFirstFrame = true
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=firstFrame platform=macos engine=vplayer elapsedMs=\(elapsedMs, privacy: .public)")
            }
#endif
        case .timeUpdated(let seconds):
            guard seconds.isFinite else { return }
            if let expected = expectedInitialPosition, seconds >= expected - 1.0 {
                expectedInitialPosition = nil
                initialResumeGuardDeadline = 0
            }
            currentTimeSubject.send(CMTime(seconds: seconds, preferredTimescale: 600))
            refreshSubtitles(at: seconds)
#if DEBUG
            logPerformanceSampleIfNeeded()
#endif
        case .seekCompleted(let seconds):
            guard seconds.isFinite else { return }
            if let expected = expectedInitialPosition,
               expected > 2.0,
               seconds < 0.5,
               CFAbsoluteTimeGetCurrent() < initialResumeGuardDeadline {
                expectedInitialPosition = nil
                initialResumeGuardDeadline = 0
                let generation = loadGeneration
                let targetPlayer = player
                VanmoLogger.player.error("[MacVPlayerEngine] unexpected seekCompleted=\(seconds, privacy: .public) during resume, recovering to \(expected, privacy: .public)")
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation, self.player === targetPlayer else { return }
                    await self.seek(to: CMTime(seconds: expected, preferredTimescale: 600))
                }
                return
            }
            if let expected = expectedInitialPosition, seconds >= expected - 1.0 {
                expectedInitialPosition = nil
                initialResumeGuardDeadline = 0
            }
            currentTimeSubject.send(CMTime(seconds: seconds, preferredTimescale: 600))
            refreshSubtitles(at: seconds)
        case .bufferingChanged(let isBuffering, let forwardSeconds):
            if currentDurationSeconds > 0, player.currentTime.isFinite {
                let ratio = min(max((player.currentTime + max(0, forwardSeconds)) / currentDurationSeconds, 0), 1)
                bufferProgressSubject.send(ratio)
            }
#if DEBUG
            if isBuffering {
                if performanceBufferingStartedAt == nil {
                    performanceBufferingStartedAt = CFAbsoluteTimeGetCurrent()
                    performanceBufferingCount += 1
                    let count = performanceBufferingCount
                    VanmoLogger.player.info("[Debug][PlaybackPerf] event=bufferingStart platform=macos engine=vplayer count=\(count, privacy: .public)")
                }
            } else if let started = performanceBufferingStartedAt {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                performanceBufferingStartedAt = nil
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=bufferingEnd platform=macos engine=vplayer elapsedMs=\(elapsedMs, privacy: .public)")
            }
#else
            _ = isBuffering
#endif
        case .stateChanged(let vState):
            let mapped = mapState(vState)
            if stateSubject.value != mapped {
                stateSubject.send(mapped)
            }
        case .ended:
            stateSubject.send(.ended)
        case .failed(let error):
            latestErrorMessage = error.localizedDescription
            VanmoLogger.player.error("[MacVPlayerEngine] playback failed: \(String(describing: error), privacy: .public)")
            stateSubject.send(.error(error.localizedDescription))
        case .decodeFallback(let codec):
            VanmoLogger.player.info("[MacVPlayerEngine] hardware->software decode fallback codec=\(codec, privacy: .public)")
        case .dolbyVision(let profile, let behavior):
            VanmoLogger.player.info("[MacVPlayerEngine] Dolby Vision profile=\(profile, privacy: .public) mode=\(behavior.degradationReason, privacy: .public)")
        default:
            break
        }
    }

    private func applyMediaInfo(_ info: MediaInfo, from instance: VPlayer) {
        if let dur = info.duration, dur.isFinite, dur > 0 {
            currentDurationSeconds = dur
            durationSubject.send(CMTime(seconds: dur, preferredTimescale: 600))
        }
        availableChapters = info.chapters.map { chapter in
            VanmoCore.Chapter(
                id: chapter.id,
                title: chapter.title?.isEmpty == false ? (chapter.title ?? "") : L10n.tr("章节 %d", chapter.id + 1),
                startTime: CMTime(seconds: chapter.start, preferredTimescale: 600),
                endTime: CMTime(seconds: max(chapter.end, chapter.start), preferredTimescale: 600)
            )
        }
        MacSubtitleFontRegistry.shared.register(instance.subtitleFonts)
    }

    private func mapState(_ vState: VPlayerTypes.PlaybackState) -> VanmoCore.PlaybackState {
        switch vState {
        case .idle, .stopped:
            return .idle
        case .preparing:
            return .loading
        case .ready, .paused:
            return .paused
        case .playing:
            return .playing
        case .buffering:
            return .buffering
        case .ended:
            return .ended
        case .failed:
            return .error(latestErrorMessage ?? L10n.tr("加载失败"))
        @unknown default:
            return .idle
        }
    }

    private func seekToInitialPosition(
        _ target: Double,
        on targetPlayer: VPlayer,
        generation: UInt64
    ) async throws {
        var lastError: Error?
        for attempt in 0..<2 {
            guard generation == loadGeneration else {
                await targetPlayer.stop()
                throw CancellationError()
            }
            do {
                try await targetPlayer.seek(to: target)
                guard generation == loadGeneration else {
                    await targetPlayer.stop()
                    throw CancellationError()
                }
                let reported = targetPlayer.currentTime
                if target > 1.0 && (!reported.isFinite || reported < 0.5) && attempt == 0 {
                    VanmoLogger.player.error("[MacVPlayerEngine] initial seek returned before landing target=\(target, privacy: .public) reported=\(reported, privacy: .public), retrying")
                    try await Task.sleep(for: .milliseconds(150))
                    continue
                }
                let effective = (reported.isFinite && reported > 0.1) ? reported : target
                currentTimeSubject.send(CMTime(seconds: effective, preferredTimescale: 600))
                VanmoLogger.player.info("[MacVPlayerEngine] initial seek succeeded target=\(target, privacy: .public) actual=\(reported, privacy: .public) attempt=\(attempt + 1, privacy: .public)")
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let vError as VPlayerError where vError == .cancelled {
                throw CancellationError()
            } catch {
                lastError = error
                VanmoLogger.player.error("[MacVPlayerEngine] initial seek failed attempt=\(attempt + 1, privacy: .public) target=\(target, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                if attempt == 0 {
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        }
        if let lastError {
            VanmoLogger.player.error("[MacVPlayerEngine] initial seek gave up target=\(target, privacy: .public): \(lastError.localizedDescription, privacy: .public)")
        }
        let reported = targetPlayer.currentTime
        if reported.isFinite && reported >= 0 {
            currentTimeSubject.send(CMTime(seconds: reported, preferredTimescale: 600))
        }
    }

    private func refreshSubtitles(at seconds: Double) {
        guard player.selectedSubtitleTrack != nil else {
            if subtitleContentSubject.value != nil {
                subtitleContentSubject.send(nil)
            }
            return
        }
        let events = player.subtitles(at: seconds)
        let mapped = MacVPlayerSubtitleMapper.map(events)
        if mapped != subtitleContentSubject.value {
            subtitleContentSubject.send(mapped)
        }
    }

    private static func currentSignature() -> EngineConfigSignature {
        EngineConfigSignature(
            hardwareDecoding: PlaybackPreferences.hardwareDecodingEnabled,
            audioMode: AudioOutputMode.current
        )
    }

    private static func makeConfiguration(
        signature: EngineConfigSignature,
        scaleMode: VideoScaleMode,
        volume: Float,
        startPosition: Double? = nil
    ) -> PlayerConfiguration {
        var config = PlayerConfiguration.default
        config.startPosition = startPosition
        config.volume = volume
        config.buffer = BufferConfiguration(forwardTargetSeconds: 2.5, forwardMaxSeconds: 24.0)
        config.ioBufferSize = 262_144
        config.decodePolicy = signature.hardwareDecoding ? .hardwareFirst : .softwareOnly
        config.video = makeVideoOutputConfig(scaleMode: scaleMode)
        let channelPolicy: ChannelPolicy
        switch signature.audioMode {
        case .auto: channelPolicy = .auto
        case .stereo: channelPolicy = .stereo
        case .surround: channelPolicy = .surround
        }
        config.audio = AudioConfiguration(
            output: .device,
            channelPolicy: channelPolicy,
            passthrough: .off,
            session: AudioSessionConfiguration(policy: .moviePlayback)
        )
        config.pictureInPicture = AVPictureInPictureController.isPictureInPictureSupported() ? .enabled : .default
        config.timeUpdateInterval = 0.1
        return config
    }

    private static func makeVideoOutputConfig(scaleMode: VideoScaleMode) -> VideoOutputConfiguration {
        let contentMode: VideoContentMode
        switch scaleMode {
        case .fit: contentMode = .fit
        case .fill: contentMode = .fill
        case .stretch: contentMode = .stretch
        }
        return VideoOutputConfiguration(
            contentMode: contentMode,
            toneMapping: .hable,
            hdrOutput: .automatic,
            dolbyVisionMode: .systemPassthrough
        )
    }

    private static func makeNetworkConfiguration(
        url: URL,
        headers: [String: String],
        isLiveStream: Bool
    ) -> NetworkConfiguration {
        let isPlaylist = PrefetchConfig.isPlaylist(url)
        let isLocalhostProxy = PrefetchConfig.isProxyURL(url)
        // 本地代理每个响应都是 Connection: close。长连接会在探测 seek 时撞上已关闭的套接字。
        let reconnect = ReconnectPolicy(
            isEnabled: true,
            maxRetries: isLocalhostProxy ? 2 : 3,
            maxDelaySeconds: isLocalhostProxy ? 1 : 4
        )
        return NetworkConfiguration(
            headers: headers,
            timeoutSeconds: 15,
            persistentConnection: !isLocalhostProxy,
            isSeekable: !isLiveStream,
            reconnect: reconnect,
            allowsAdaptivePlaylists: isPlaylist
        )
    }

    private static func formatAudioCodec(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("truehd") || lower.contains("mlp") { return "TrueHD" }
        if lower.contains("eac3") || lower.contains("e-ac-3") { return "Dolby Digital Plus" }
        if lower.contains("ac3") || lower.contains("ac-3") { return "Dolby Digital" }
        if lower.contains("dts") || lower.contains("dca") { return "DTS" }
        if lower.contains("aac") { return "AAC" }
        if lower.contains("flac") { return "FLAC" }
        if lower.contains("opus") { return "Opus" }
        if lower.contains("pcm") || lower.contains("lpcm") { return "LPCM" }
        if lower.contains("mp3") || lower.contains("mp2") { return "MP3" }
        if lower.contains("vorbis") { return "Vorbis" }
        return raw.isEmpty ? "Unknown" : raw.uppercased()
    }

#if DEBUG
    private func resetPerformanceDiagnostics() {
        performanceLoadStartedAt = nil
        performanceBufferingStartedAt = nil
        performanceBufferingCount = 0
        performanceLastSampleAt = 0
        performanceLastBytesRead = 0
        performanceLastDroppedFrames = 0
        performanceDidLogFirstFrame = false
    }

    private func logPerformanceSampleIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - performanceLastSampleAt >= 5 else { return }
        performanceLastSampleAt = now
        let stats = player.statistics
        let droppedDelta = max(0, stats.droppedFrameCount - performanceLastDroppedFrames)
        performanceLastDroppedFrames = stats.droppedFrameCount
        let bytesDelta = max(0, stats.bytesRead - performanceLastBytesRead)
        performanceLastBytesRead = stats.bytesRead
        let fps = String(format: "%.2f", stats.displayFps)
        let avSyncMs = Int(stats.lastSyncDriftSeconds * 1_000)
        let videoBitrate = Int(stats.videoBitrateBitsPerSecond)
        let bufferingCount = performanceBufferingCount
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=sample platform=macos engine=vplayer fps=\(fps, privacy: .public) avSyncMs=\(avSyncMs, privacy: .public) droppedDelta=\(droppedDelta, privacy: .public) bytesDelta=\(bytesDelta, privacy: .public) videoBitrate=\(videoBitrate, privacy: .public) bufferingCount=\(bufferingCount, privacy: .public)")
    }
#endif
}
