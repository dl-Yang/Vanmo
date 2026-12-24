import AVFoundation
import AVKit
import Combine
import Foundation
import SwiftUI
import UIKit
import VanmoCore
import VPlayer
import VPlayerConfig
import VPlayerPlatform
import VPlayerTypes

struct VPlayerSegmentInput: Sendable {
    let url: URL
    let duration: TimeInterval?
}

@MainActor
final class VPlayerEngine: NSObject, PlayerEngine, VideoQualityApplying, AirPlayRouting {

    // MARK: - Publishers

    private let stateSubject = CurrentValueSubject<VanmoCore.PlaybackState, Never>(.idle)
    private let currentTimeSubject = CurrentValueSubject<CMTime, Never>(.zero)
    private let durationSubject = CurrentValueSubject<CMTime, Never>(.zero)
    private let cacheSpanSubject = CurrentValueSubject<MediaCacheSpan, Never>(.empty)
    private let subtitleContentSubject = CurrentValueSubject<SubtitleContent?, Never>(nil)
    private let hasRenderedFrameSubject = CurrentValueSubject<Bool, Never>(false)
    private let pictureInPictureActiveSubject = CurrentValueSubject<Bool, Never>(false)
    private let renderRevisionSubject = CurrentValueSubject<UInt64, Never>(0)
    private let surfaceSyncSubject = CurrentValueSubject<UInt64, Never>(0)

    var statePublisher: AnyPublisher<VanmoCore.PlaybackState, Never> { stateSubject.eraseToAnyPublisher() }
    var currentTimePublisher: AnyPublisher<CMTime, Never> { currentTimeSubject.eraseToAnyPublisher() }
    var durationPublisher: AnyPublisher<CMTime, Never> { durationSubject.eraseToAnyPublisher() }
    var cacheSpanPublisher: AnyPublisher<MediaCacheSpan, Never> { cacheSpanSubject.eraseToAnyPublisher() }
    var subtitleContentPublisher: AnyPublisher<SubtitleContent?, Never> { subtitleContentSubject.eraseToAnyPublisher() }
    var hasRenderedFramePublisher: AnyPublisher<Bool, Never> { hasRenderedFrameSubject.eraseToAnyPublisher() }
    var pictureInPictureActivePublisher: AnyPublisher<Bool, Never> {
        pictureInPictureActiveSubject.eraseToAnyPublisher()
    }
    var renderRevisionPublisher: AnyPublisher<UInt64, Never> { renderRevisionSubject.eraseToAnyPublisher() }
    var surfaceSyncPublisher: AnyPublisher<UInt64, Never> { surfaceSyncSubject.eraseToAnyPublisher() }

    var state: VanmoCore.PlaybackState { stateSubject.value }
    var currentTime: CMTime { currentTimeSubject.value }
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

    // MARK: - VPlayer Instance & Config Snapshot

    private struct EngineConfigSignature: Equatable {
        let hardwareDecoding: Bool
        let audioMode: AudioOutputMode
    }

    private(set) var player: VPlayer
    private var configSignature: EngineConfigSignature
    private var scaleMode: VideoScaleMode = .fit
    private var appliedVideoQuality = PlaybackPreferences.videoQuality

    private var eventTask: Task<Void, Never>?
    private var pipTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var subtitleAnimationTask: Task<Void, Never>?
    private var subtitleAnimationToken = UUID()
    private var loadGeneration: UInt64 = 0
    private var isPerformingLoad = false
    private var configuredStartPosition: Double?
    private var expectedInitialPosition: Double?
    private var initialResumeGuardDeadline: CFAbsoluteTime = 0
    private var latestErrorMessage: String?
    private var currentDurationSeconds: Double = 0
    private var lastSubtitleDelay: TimeInterval = 0
    private var activeExternalSubtitleID: SubtitleTrackID?
    private var externalTrackMap: [Int: SubtitleTrackID] = [:]
    private var embeddedTrackMap: [Int: SubtitleTrackID] = [:]
    private var audioTrackMap: [Int: AudioTrackID] = [:]
    private var hasVideoStream = false
    private(set) var hasRenderedVideoFrame = false
    private(set) var availableChapters: [VanmoCore.Chapter] = []
    private var isMuted = false
    private var playbackVolume: Float = 1.0
    private var isPictureInPictureAllowed = true

#if DEBUG
    private var performanceLoadStartedAt: CFAbsoluteTime?
    private var performanceBufferingStartedAt: CFAbsoluteTime?
    private var performanceBufferingCount = 0
    private var performanceLastSampleAt: CFAbsoluteTime = 0
    private var performanceLastBytesRead: Int64 = 0
    private var performanceLastDroppedFrames = 0
    private var performanceDidLogFirstFrame = false
#endif

    // MARK: - Init / Deinit

    init(pictureInPictureAllowed: Bool = true) {
        self.isPictureInPictureAllowed = pictureInPictureAllowed
        let signature = Self.currentSignature()
        self.configSignature = signature
        self.player = VPlayer(
            configuration: Self.makeConfiguration(
                signature: signature,
                scaleMode: .fit,
                pictureInPictureAllowed: pictureInPictureAllowed
            )
        )
        super.init()
        subscribeToPlayer(player)
        enforcePictureInPicturePolicy()
    }

    deinit {
        eventTask?.cancel()
        pipTask?.cancel()
        subtitleAnimationTask?.cancel()
    }

    // MARK: - Surface & PiP Access

    var isPictureInPictureSupported: Bool {
        player.pictureInPicture?.isSupported == true
    }

    var isPictureInPictureActive: Bool {
        pictureInPictureActiveSubject.value || (player.pictureInPicture?.isActive == true)
    }

    var isPictureInPicturePossible: Bool {
        player.pictureInPicture?.isPossible == true
    }

    var supportsVideoAirPlay: Bool { false }

    func togglePictureInPicture() -> Bool {
        guard let coordinator = player.pictureInPicture, coordinator.isSupported else {
            return false
        }
        if coordinator.isActive {
#if DEBUG
            VanmoLogger.player.info("[Debug][PiP] action=stop engine=vplayer")
#endif
            coordinator.stop()
            return true
        }
        guard coordinator.isPossible else {
            return false
        }
#if DEBUG
        VanmoLogger.player.info("[Debug][PiP] action=start engine=vplayer")
#endif
        coordinator.start()
        return true
    }

    func disableAutomaticPictureInPicture() {
        guard let coordinator = player.pictureInPicture else { return }
        coordinator.canStartAutomaticallyFromInline = false
        if coordinator.isActive {
            coordinator.stop()
        }
        pictureInPictureActiveSubject.send(false)
#if DEBUG
        VanmoLogger.player.info("[Debug][PiP] action=disableAutomatic engine=vplayer")
#endif
    }

    func setScaleMode(_ mode: VideoScaleMode) {
        scaleMode = mode
        player.setVideoConfiguration(Self.makeVideoOutputConfig(scaleMode: mode))
        surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
    }

    func setPlaybackVolume(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        playbackVolume = clamped
        player.setVolume(isMuted ? 0 : clamped)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        player.setVolume(muted ? 0 : playbackVolume)
    }

    func setPictureInPictureAllowed(_ allowed: Bool) {
        isPictureInPictureAllowed = allowed
        if allowed, player.pictureInPicture == nil, AVPictureInPictureController.isPictureInPictureSupported() {
            player.enablePictureInPicture(Self.makePictureInPictureConfiguration(allowed: true))
            bindPictureInPicture(on: player)
        }
        enforcePictureInPicturePolicy()
    }

    private func enforcePictureInPicturePolicy() {
        guard let coordinator = player.pictureInPicture else {
            if pictureInPictureActiveSubject.value {
                pictureInPictureActiveSubject.send(false)
            }
            return
        }
        if isPictureInPictureAllowed {
            let shouldAutoStart = !isPictureInPictureActive
            coordinator.canStartAutomaticallyFromInline = shouldAutoStart
            coordinator.controller?.canStartPictureInPictureAutomaticallyFromInline = shouldAutoStart
        } else {
            coordinator.canStartAutomaticallyFromInline = false
            coordinator.controller?.canStartPictureInPictureAutomaticallyFromInline = false
            if coordinator.isActive {
                coordinator.stop()
            }
            if pictureInPictureActiveSubject.value {
                pictureInPictureActiveSubject.send(false)
            }
        }
    }

    func applyVideoQuality(_ quality: PlaybackVideoQuality) {
        appliedVideoQuality = quality
    }

    func currentThumbnail() async -> UIImage? {
        guard let cgImage = player.captureCurrentFrame() else { return nil }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - PlayerEngine Loading

    func load(url: URL, startPosition: CMTime? = nil) async throws {
        try await load(url: url, startPosition: startPosition, headers: [:], isLiveStream: false)
    }

    func load(
        url: URL,
        startPosition: CMTime?,
        headers: [String: String],
        isLiveStream: Bool = false,
        disablePersistentConnection: Bool = false
    ) async throws {
        let playbackURL = url.isFileURL ? URL(fileURLWithPath: url.path, isDirectory: false) : url
        VanmoLogger.player.info("[VPlayerEngine] load() url=\(playbackURL.safePlaybackLogDescription, privacy: .public)")
        try await performLoad(startPosition: startPosition) { instance in
            if playbackURL.isFileURL && !PrefetchConfig.isPlaylist(playbackURL) {
                return try await instance.open(url: playbackURL)
            }
            let network = Self.makeNetworkConfiguration(
                url: playbackURL,
                headers: headers,
                isLiveStream: isLiveStream,
                disablePersistentConnection: disablePersistentConnection
            )
            return try await instance.open(url: playbackURL, network: network)
        }
    }

    func load(segments: [VPlayerSegmentInput], startPosition: CMTime? = nil) async throws {
        VanmoLogger.player.info("[VPlayerEngine] load(segments:) count=\(segments.count, privacy: .public)")
        let mapped = segments.map { MediaSegment(url: $0.url, duration: $0.duration) }
        try await performLoad(startPosition: startPosition) { instance in
            try await instance.open(segments: mapped)
        }
    }

    /// Leaves the public state at `.loading` until the caller invokes `play()`.
    /// Every load path in `PlayerViewModel` calls `play()` immediately after a
    /// successful load; a load-only caller must handle the loading state itself.
    private func performLoad(
        startPosition: CMTime?,
        openAction: (VPlayer) async throws -> MediaInfo
    ) async throws {
        loadGeneration &+= 1
        let generation = loadGeneration
        isPerformingLoad = true
        defer {
            if loadGeneration == generation {
                isPerformingLoad = false
            }
        }

#if DEBUG
        resetPerformanceDiagnostics()
        performanceLoadStartedAt = CFAbsoluteTimeGetCurrent()
#endif
        stateSubject.send(.loading)
        latestErrorMessage = nil
        hasVideoStream = false
        hasRenderedVideoFrame = false
        hasRenderedFrameSubject.send(false)
        currentDurationSeconds = 0
        availableChapters = []
        audioTrackMap = [:]
        embeddedTrackMap = [:]
        externalTrackMap = [:]
        activeExternalSubtitleID = nil
        cancelSubtitleAnimationPolling()
        subtitleContentSubject.send(nil)
        cacheSpanSubject.send(.empty)

        let requestedStart: Double? = {
            guard let seconds = startPosition?.seconds, seconds.isFinite, seconds > 0.1 else { return nil }
            return seconds
        }()
        await recreatePlayerIfNeededOrStop(startPosition: requestedStart)
        guard generation == loadGeneration else { throw CancellationError() }

        let targetPlayer = player
        targetPlayer.setVideoConfiguration(Self.makeVideoOutputConfig(scaleMode: scaleMode))
        targetPlayer.setVolume(isMuted ? 0 : playbackVolume)
        enforcePictureInPicturePolicy()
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
                        VanmoLogger.player.info("[VPlayerEngine] initial seek succeeded target=\(seekTarget, privacy: .public) actual=\(current, privacy: .public) attempt=open")
                    } else {
                        try await seekToInitialPosition(
                            seekTarget,
                            on: targetPlayer,
                            generation: generation
                        )
                    }
                }
            }

            refreshSubtitles(at: targetPlayer.currentTime)

#if DEBUG
            if let startedAt = performanceLoadStartedAt {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                let hw = configSignature.hardwareDecoding
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=ready platform=ios engine=vplayer elapsedMs=\(elapsedMs, privacy: .public) hardware=\(hw, privacy: .public)")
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

    // MARK: - Playback Controls

    func play() {
        VanmoLogger.player.info("[VPlayerEngine] play()")
        enforcePictureInPicturePolicy()
        player.play()
        enforcePictureInPicturePolicy()
        stateSubject.send(.playing)
        refreshSubtitles(at: player.currentTime)
    }

    func pause() {
        VanmoLogger.player.info("[VPlayerEngine] pause()")
        player.pause()
        stateSubject.send(.paused)
        cancelSubtitleAnimationPolling()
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
            VanmoLogger.player.error("[VPlayerEngine] seek failed: \(error.localizedDescription, privacy: .public)")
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
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=seekEnd platform=ios engine=vplayer elapsedMs=\(elapsedMs, privacy: .public)")
#endif
    }

    func stop() {
        VanmoLogger.player.info("[VPlayerEngine] stop()")
        loadGeneration &+= 1
        isPerformingLoad = false
        expectedInitialPosition = nil
        initialResumeGuardDeadline = 0
        hasRenderedVideoFrame = false
        availableChapters = []
        audioTrackMap = [:]
        embeddedTrackMap = [:]
        externalTrackMap = [:]
        activeExternalSubtitleID = nil
        latestErrorMessage = nil
        currentDurationSeconds = 0
        hasRenderedFrameSubject.send(false)
        stateSubject.send(.idle)
        currentTimeSubject.send(.zero)
        durationSubject.send(.zero)
        cacheSpanSubject.send(.empty)
        cancelSubtitleAnimationPolling()
        subtitleContentSubject.send(nil)

        let instance = player
        // 同步冻结解码与时间基，避免退后台瞬间仍有残留画面/时钟触发系统状态切换。
        instance.pause()
        if let coordinator = instance.pictureInPicture {
            coordinator.canStartAutomaticallyFromInline = false
            coordinator.controller?.canStartPictureInPictureAutomaticallyFromInline = false
            if coordinator.isActive {
                coordinator.stop()
            }
        }
        pipTask?.cancel()
        pipTask = nil
        pictureInPictureActiveSubject.send(false)
        let previousStop = stopTask
        stopTask = Task { @MainActor in
            await previousStop?.value
            await instance.stop()
        }
    }

    // MARK: - Track Selection & Subtitles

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

    func selectAudioTrack(index: Int) async {
        if audioTrackMap.isEmpty {
            _ = await availableAudioTracks()
        }
        guard let trackID = audioTrackMap[index] else { return }
        do {
            try await player.selectAudioTrack(trackID)
        } catch {
            VanmoLogger.player.error("[VPlayerEngine] selectAudioTrack failed: \(error.localizedDescription, privacy: .public)")
        }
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
        embeddedTrackMap = mapping
        return result
    }

    func selectSubtitleTrack(index: Int?) async {
        activeExternalSubtitleID = nil
        guard let index else {
            cancelSubtitleAnimationPolling()
            try? await player.selectSubtitleTrack(nil)
            subtitleContentSubject.send(nil)
            return
        }
        if embeddedTrackMap.isEmpty {
            _ = await availableSubtitleTracks()
        }
        guard let trackID = embeddedTrackMap[index] else { return }
        let targetGeneration = loadGeneration
        let targetPlayer = player
        do {
            try await targetPlayer.selectSubtitleTrack(trackID)
            guard loadGeneration == targetGeneration, player === targetPlayer else { return }
            targetPlayer.setSubtitleDelay(lastSubtitleDelay)
            // The SDK now rebuilds the active cue from its read-ahead subtitle
            // history on a track switch. The host clears its displayed cue
            // before switching, so always publish the rebuilt cue even when it
            // equals the previous track's content (e.g. both tracks show the
            // same dialogue at this instant).
            refreshSubtitles(at: targetPlayer.currentTime, forcePublish: true)
        } catch {
            let isCancelled = (error as? VPlayerError) == .cancelled || error is CancellationError
            if loadGeneration == targetGeneration, player === targetPlayer, !isCancelled {
                cancelSubtitleAnimationPolling()
                refreshSubtitles(at: targetPlayer.currentTime, forcePublish: true)
            }
            VanmoLogger.subtitle.error("[VPlayerEngine] selectSubtitleTrack failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func selectExternalSubtitle(url: URL, delay: TimeInterval) async throws {
        cancelSubtitleAnimationPolling()
        let targetGeneration = loadGeneration
        let targetPlayer = player
        targetPlayer.clearExternalSubtitles()
        do {
            let trackID = try await targetPlayer.loadExternalSubtitle(url: url)
            guard loadGeneration == targetGeneration, player === targetPlayer else {
                targetPlayer.clearExternalSubtitles()
                return
            }
            activeExternalSubtitleID = trackID
            lastSubtitleDelay = delay
            targetPlayer.setSubtitleDelay(delay)
            SubtitleFontRegistry.shared.register(targetPlayer.subtitleFonts)
            refreshSubtitles(at: targetPlayer.currentTime, forcePublish: true)
            VanmoLogger.subtitle.info("[VPlayerEngine] external subtitle loaded: \(url.lastPathComponent, privacy: .public)")
        } catch {
            let isCancelled = (error as? VPlayerError) == .cancelled || error is CancellationError
            if loadGeneration == targetGeneration, player === targetPlayer {
                activeExternalSubtitleID = nil
                if !isCancelled {
                    subtitleContentSubject.send(nil)
                }
            }
            let message = VPlayerSubtitleErrorMessage.localizedDescription(for: error)
            VanmoLogger.subtitle.error("[VPlayerEngine] external subtitle failed: \(message, privacy: .public)")
            throw NSError(
                domain: "com.vanmo.vplayer.subtitle",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    func clearExternalSubtitle() {
        activeExternalSubtitleID = nil
        cancelSubtitleAnimationPolling()
        player.clearExternalSubtitles()
        subtitleContentSubject.send(nil)
    }

    func setSubtitleDelay(_ delay: TimeInterval) {
        lastSubtitleDelay = delay
        player.setSubtitleDelay(delay)
        refreshSubtitles(at: player.currentTime)
    }

    // MARK: - Private Setup & Events

    private func recreatePlayerIfNeededOrStop(startPosition: Double?) async {
        await stopTask?.value
        stopTask = nil

        let desired = Self.currentSignature()
        if desired != configSignature || startPosition != configuredStartPosition {
            eventTask?.cancel()
            pipTask?.cancel()
            await player.shutdown()
            configSignature = desired
            configuredStartPosition = startPosition
            let nextPlayer = VPlayer(
                configuration: Self.makeConfiguration(
                    signature: desired,
                    scaleMode: scaleMode,
                    startPosition: startPosition,
                    pictureInPictureAllowed: isPictureInPictureAllowed
                )
            )
            player = nextPlayer
            subscribeToPlayer(nextPlayer)
            enforcePictureInPicturePolicy()
            renderRevisionSubject.send(renderRevisionSubject.value &+ 1)
        } else {
            await player.stop()
            if player.pictureInPicture != nil, pipTask == nil {
                bindPictureInPicture(on: player)
            }
            enforcePictureInPicturePolicy()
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
        bindPictureInPicture(on: instance)
    }

    private func bindPictureInPicture(on instance: VPlayer) {
        pipTask?.cancel()
        pipTask = nil

        if let coordinator = instance.pictureInPicture {
            pictureInPictureActiveSubject.send(coordinator.isActive)
            pipTask = Task { @MainActor [weak self, weak instance] in
                guard let instance else { return }
                for await pipEvent in coordinator.events {
                    guard let self, self.player === instance else { return }
                    switch pipEvent {
                    case .willStart, .didStart:
                        if !self.isPictureInPictureAllowed {
#if DEBUG
                            VanmoLogger.player.info("[Debug][PiP] event=blockedInlinePiP pipEvent=\(String(describing: pipEvent), privacy: .public)")
#endif
                            coordinator.canStartAutomaticallyFromInline = false
                            coordinator.controller?.canStartPictureInPictureAutomaticallyFromInline = false
                            coordinator.stop()
                            self.pictureInPictureActiveSubject.send(false)
                        } else {
                            self.pictureInPictureActiveSubject.send(true)
                        }
                    case .didStop:
                        self.pictureInPictureActiveSubject.send(false)
                        self.enforcePictureInPicturePolicy()
                    case .failed(let reason):
                        self.pictureInPictureActiveSubject.send(coordinator.isActive)
                        VanmoLogger.player.error("[VPlayerEngine] PiP failed: \(reason, privacy: .public)")
                    default:
                        break
                    }
                }
            }
        } else {
            pictureInPictureActiveSubject.send(false)
        }
    }

    private func handlePlaybackEvent(_ event: PlaybackEvent) {
        switch event {
        case .ready(let info):
            applyMediaInfo(info, from: player)
            enforcePictureInPicturePolicy()
            surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
        case .firstFrame:
            hasRenderedVideoFrame = true
            hasRenderedFrameSubject.send(true)
            enforcePictureInPicturePolicy()
            surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
#if DEBUG
            if !performanceDidLogFirstFrame, let startedAt = performanceLoadStartedAt {
                performanceDidLogFirstFrame = true
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                let dvActive = player.isSystemDolbyVisionActive
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=firstFrame platform=ios engine=vplayer elapsedMs=\(elapsedMs, privacy: .public) systemDV=\(dvActive, privacy: .public)")
            }
#endif
        case .timeUpdated(let seconds):
            guard seconds.isFinite else { return }
            // Audio-only media has no `.firstFrame` event. Video sources wait
            // for VPlayer's actual first-frame callback instead of treating a
            // resumed clock position as a rendered picture.
            if !hasVideoStream, !hasRenderedVideoFrame, stateSubject.value == .playing, seconds > 0.05 {
                hasRenderedVideoFrame = true
                hasRenderedFrameSubject.send(true)
            }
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
                VanmoLogger.player.error("[VPlayerEngine] unexpected seekCompleted=\(seconds, privacy: .public) during resume, recovering to \(expected, privacy: .public)")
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
                let start = max(0, min(1, player.currentTime / currentDurationSeconds))
                let end = max(start, min(1, (player.currentTime + max(0, forwardSeconds)) / currentDurationSeconds))
                cacheSpanSubject.send(MediaCacheSpan(startFraction: start, endFraction: end))
            }
#if DEBUG
            if isBuffering {
                if performanceBufferingStartedAt == nil {
                    performanceBufferingStartedAt = CFAbsoluteTimeGetCurrent()
                    performanceBufferingCount += 1
                    let count = performanceBufferingCount
                    VanmoLogger.player.info("[Debug][PlaybackPerf] event=bufferingStart platform=ios engine=vplayer count=\(count, privacy: .public)")
                }
            } else if let started = performanceBufferingStartedAt {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1_000)
                performanceBufferingStartedAt = nil
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=bufferingEnd platform=ios engine=vplayer elapsedMs=\(elapsedMs, privacy: .public)")
            }
#else
            _ = isBuffering
#endif
        case .stateChanged(let vState):
            // `open()` emits `.ready` while the host is still in `performLoad`.
            // Keep the public state at `.loading` until the caller explicitly
            // starts playback; VPlayer's `.ready` means "opened, not playing".
            if isPerformingLoad, vState != .failed {
                return
            }
            // AsyncStream can deliver open-time `.preparing` / `.ready` after
            // `play()`. Do not let those stale events pull the UI back to loading.
            if (vState == .ready || vState == .preparing), stateSubject.value != .loading {
                return
            }
            enforcePictureInPicturePolicy()
            let mapped = mapState(vState)
            if stateSubject.value != mapped {
                stateSubject.send(mapped)
            }
            if mapped == .playing {
                refreshSubtitles(at: player.currentTime)
            } else {
                cancelSubtitleAnimationPolling()
            }
        case .ended:
            cancelSubtitleAnimationPolling()
            stateSubject.send(.ended)
        case .failed(let error):
            cancelSubtitleAnimationPolling()
            latestErrorMessage = error.localizedDescription
            VanmoLogger.player.error("[VPlayerEngine] playback failed: \(String(describing: error), privacy: .public)")
            stateSubject.send(.error(error.localizedDescription))
        case .decodeFallback(let codec):
            VanmoLogger.player.info("[VPlayerEngine] hardware->software decode fallback codec=\(codec, privacy: .public)")
        case .dolbyVision(let profile, let behavior):
            let dvActive = player.isSystemDolbyVisionActive
            VanmoLogger.player.info("[VPlayerEngine] Dolby Vision profile=\(profile, privacy: .public) mode=\(behavior.degradationReason, privacy: .public) systemActive=\(dvActive, privacy: .public)")
            surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
        case .subtitleDecodeFailed(let codec):
            VanmoLogger.subtitle.error("[VPlayerEngine] embedded subtitle decode failed codec=\(codec, privacy: .public)")
        default:
            break
        }
    }

    private func applyMediaInfo(_ info: MediaInfo, from instance: VPlayer) {
        hasVideoStream = info.video != nil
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
        SubtitleFontRegistry.shared.register(instance.subtitleFonts)
    }

    private func mapState(_ vState: VPlayerTypes.PlaybackState) -> VanmoCore.PlaybackState {
        switch vState {
        case .idle, .stopped:
            return .idle
        case .preparing, .ready:
            return .loading
        case .paused:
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
                    VanmoLogger.player.error("[VPlayerEngine] initial seek returned before landing target=\(target, privacy: .public) reported=\(reported, privacy: .public), retrying")
                    try await Task.sleep(for: .milliseconds(150))
                    continue
                }
                let effective = (reported.isFinite && reported > 0.1) ? reported : target
                currentTimeSubject.send(CMTime(seconds: effective, preferredTimescale: 600))
                VanmoLogger.player.info("[VPlayerEngine] initial seek succeeded target=\(target, privacy: .public) actual=\(reported, privacy: .public) attempt=\(attempt + 1, privacy: .public)")
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let vError as VPlayerError where vError == .cancelled {
                throw CancellationError()
            } catch {
                lastError = error
                VanmoLogger.player.error("[VPlayerEngine] initial seek failed attempt=\(attempt + 1, privacy: .public) target=\(target, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                if attempt == 0 {
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        }
        if let lastError {
            VanmoLogger.player.error("[VPlayerEngine] initial seek gave up target=\(target, privacy: .public): \(lastError.localizedDescription, privacy: .public)")
        }
        let reported = targetPlayer.currentTime
        if reported.isFinite && reported >= 0 {
            currentTimeSubject.send(CMTime(seconds: reported, preferredTimescale: 600))
        }
    }

    private func refreshSubtitles(at seconds: Double, forcePublish: Bool = false) {
        guard player.selectedSubtitleTrack != nil else {
            cancelSubtitleAnimationPolling()
            if subtitleContentSubject.value != nil {
                subtitleContentSubject.send(nil)
            }
            return
        }
        let events = player.subtitles(at: seconds)
        let mapped = VPlayerSubtitleMapper.map(events)
        if forcePublish || mapped != subtitleContentSubject.value {
            subtitleContentSubject.send(mapped)
        }
        updateSubtitleAnimationPolling(events: events, seconds: seconds)
    }

    private func updateSubtitleAnimationPolling(events: [SubtitleEvent], seconds: Double) {
        let interval = VPlayerSubtitleOverlay.refreshInterval(
            events: events,
            isPlaying: stateSubject.value == .playing,
            position: seconds - player.subtitleDelay
        )
        if interval == VPlayerSubtitleOverlay.animationRefreshIntervalNs {
            startSubtitleAnimationPollingIfNeeded()
        } else {
            cancelSubtitleAnimationPolling()
        }
    }

    private func startSubtitleAnimationPollingIfNeeded() {
        guard subtitleAnimationTask == nil else { return }
        let targetPlayer = player
        let generation = loadGeneration
        let token = UUID()
        subtitleAnimationToken = token
        subtitleAnimationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: VPlayerSubtitleOverlay.animationRefreshIntervalNs)
                guard !Task.isCancelled,
                      let self,
                      self.subtitleAnimationToken == token,
                      self.loadGeneration == generation,
                      self.player === targetPlayer,
                      self.stateSubject.value == .playing,
                      targetPlayer.selectedSubtitleTrack != nil else {
                    break
                }
                let now = targetPlayer.currentTime
                guard now.isFinite else { continue }
                let events = targetPlayer.subtitles(at: now)
                let mapped = VPlayerSubtitleMapper.map(events)
                if mapped != self.subtitleContentSubject.value {
                    self.subtitleContentSubject.send(mapped)
                }
                let nextInterval = VPlayerSubtitleOverlay.refreshInterval(
                    events: events,
                    isPlaying: true,
                    position: now - targetPlayer.subtitleDelay
                )
                if nextInterval != VPlayerSubtitleOverlay.animationRefreshIntervalNs {
                    break
                }
            }
            if let self, self.subtitleAnimationToken == token {
                self.subtitleAnimationTask = nil
            }
        }
    }

    private func cancelSubtitleAnimationPolling() {
        subtitleAnimationToken = UUID()
        subtitleAnimationTask?.cancel()
        subtitleAnimationTask = nil
    }

    private static func currentSignature() -> EngineConfigSignature {
        EngineConfigSignature(
            hardwareDecoding: PlaybackPreferences.hardwareDecodingEnabled,
            audioMode: AudioOutputMode.current
        )
    }

    private static func makePictureInPictureConfiguration(allowed: Bool) -> PictureInPictureConfiguration {
        guard allowed, AVPictureInPictureController.isPictureInPictureSupported() else {
            return PictureInPictureConfiguration(
                isEnabled: false,
                startsAutomaticallyFromInline: false,
                prohibitsBackgroundAudio: true
            )
        }
        return PictureInPictureConfiguration(
            isEnabled: true,
            startsAutomaticallyFromInline: true,
            prohibitsBackgroundAudio: false
        )
    }

    private static func makeConfiguration(
        signature: EngineConfigSignature,
        scaleMode: VideoScaleMode,
        startPosition: Double? = nil,
        pictureInPictureAllowed: Bool = true
    ) -> PlayerConfiguration {
        var config = PlayerConfiguration.default
        config.startPosition = startPosition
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
        config.pictureInPicture = makePictureInPictureConfiguration(allowed: pictureInPictureAllowed)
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
        isLiveStream: Bool,
        disablePersistentConnection: Bool = false
    ) -> NetworkConfiguration {
        let isPlaylist = PrefetchConfig.isPlaylist(url)
        let isLocalhostProxy = PrefetchConfig.isProxyURL(url)
        let extracted = StreamingRequestHeaders.extractUserAgent(from: headers)
        let usePersistent = !isLocalhostProxy && !disablePersistentConnection
        // 本地代理每个响应都是 Connection: close。长连接会在探测 seek 时撞上已关闭的套接字。
        let reconnect = ReconnectPolicy(
            isEnabled: true,
            maxRetries: isLocalhostProxy ? 2 : 3,
            maxDelaySeconds: isLocalhostProxy ? 1 : 4
        )
        return NetworkConfiguration(
            headers: extracted.headers,
            userAgent: extracted.userAgent,
            timeoutSeconds: 15,
            persistentConnection: usePersistent,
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
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=sample platform=ios engine=vplayer fps=\(fps, privacy: .public) avSyncMs=\(avSyncMs, privacy: .public) droppedDelta=\(droppedDelta, privacy: .public) bytesDelta=\(bytesDelta, privacy: .public) videoBitrate=\(videoBitrate, privacy: .public) bufferingCount=\(bufferingCount, privacy: .public)")
    }
#endif
}

// MARK: - VPlayer Video Surface (Metal + SampleBuffer PiP / DV Passthrough)

struct VPlayerVideoLayer: UIViewRepresentable {
    let player: VPlayer
    let scaleMode: VideoScaleMode
    let renderRevision: UInt64
    var surfaceSyncRevision: UInt64 = 0
    let isPictureInPictureActive: Bool
    var isTransparentBackground: Bool = false

    func makeUIView(context: Context) -> VPlayerSurfaceUIView {
        let view = VPlayerSurfaceUIView()
        view.attach(
            player: player,
            scaleMode: scaleMode,
            revision: renderRevision,
            isPictureInPictureActive: isPictureInPictureActive,
            isTransparentBackground: isTransparentBackground
        )
        return view
    }

    func updateUIView(_ uiView: VPlayerSurfaceUIView, context: Context) {
        uiView.attach(
            player: player,
            scaleMode: scaleMode,
            revision: renderRevision,
            isPictureInPictureActive: isPictureInPictureActive,
            isTransparentBackground: isTransparentBackground
        )
    }
}

final class VPlayerSurfaceUIView: UIView {
    private weak var attachedPlayer: VPlayer?
    private var attachedRevision: UInt64 = .max
    private var attachedScaleMode: VideoScaleMode = .fit
    private var isPictureInPictureActive = false
    private var isTransparentBackground = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(
        player: VPlayer,
        scaleMode: VideoScaleMode,
        revision: UInt64,
        isPictureInPictureActive: Bool,
        isTransparentBackground: Bool = false
    ) {
        self.attachedScaleMode = scaleMode
        self.isPictureInPictureActive = isPictureInPictureActive
        self.isTransparentBackground = isTransparentBackground
        backgroundColor = isTransparentBackground ? .clear : .black
        isOpaque = !isTransparentBackground
        if attachedPlayer !== player || attachedRevision != revision {
            attachedPlayer?.pictureInPictureLayer.removeFromSuperlayer()
            attachedPlayer?.videoLayer.removeFromSuperlayer()

            // 始终挂载 systemVideoLayer（即 pictureInPictureLayer），确保杜比视界直通画面在内联与全屏均可渲染；
            // 首页内联的 PiP 禁止由 VPlayer.pictureInPicture 懒启用（内联不创建 AVPictureInPictureController）与 willResignActive 同步停播保证。
            let pipLayer = player.pictureInPictureLayer
            let metalLayer = player.videoLayer
            layer.addSublayer(pipLayer)
            layer.addSublayer(metalLayer)

            attachedPlayer = player
            attachedRevision = revision
        }
        updateLayerFrames()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateLayerFrames()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLayerFrames()
    }

    private func updateLayerFrames() {
        guard let player = attachedPlayer else { return }
        let ownsPiPLayer = player.pictureInPictureLayer.superlayer === layer
        let ownsVideoLayer = player.videoLayer.superlayer === layer
        guard ownsPiPLayer || ownsVideoLayer else { return }

        let scale = window?.screen.scale ?? traitCollection.displayScale
        let effectiveScale = scale > 0 ? scale : 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ownsPiPLayer {
            player.pictureInPictureLayer.frame = bounds
            player.pictureInPictureLayer.isHidden = false
            let expectedGravity = attachedScaleMode.avLayerVideoGravity
            if player.pictureInPictureLayer.videoGravity != expectedGravity {
                player.pictureInPictureLayer.videoGravity = expectedGravity
            }
        }
        if ownsVideoLayer {
            player.videoLayer.frame = bounds
            player.videoLayer.contentsScale = effectiveScale
            // PiP 激活或系统杜比视界直通时隐藏内联 Metal 画面；
            // systemVideoLayer（pictureInPictureLayer）保持挂载且可见，承载杜比视界与 PiP 画面。
            player.videoLayer.isHidden = isPictureInPictureActive || player.isSystemDolbyVisionActive
            if bounds.width > 0, bounds.height > 0 {
                let pixelSize = CGSize(
                    width: max(1, (bounds.width * effectiveScale).rounded()),
                    height: max(1, (bounds.height * effectiveScale).rounded())
                )
                if player.videoLayer.drawableSize != pixelSize {
                    player.videoLayer.drawableSize = pixelSize
                }
            }
        }
        CATransaction.commit()
    }
}
