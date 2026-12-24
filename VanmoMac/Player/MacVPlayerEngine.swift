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
    private let surfaceSyncSubject = CurrentValueSubject<UInt64, Never>(0)
    private let pictureInPictureActiveSubject = CurrentValueSubject<Bool, Never>(false)
    private let pictureInPicturePossibleSubject = CurrentValueSubject<Bool, Never>(false)

    var statePublisher: AnyPublisher<VanmoCore.PlaybackState, Never> { stateSubject.eraseToAnyPublisher() }
    var currentTimePublisher: AnyPublisher<CMTime, Never> { currentTimeSubject.eraseToAnyPublisher() }
    var durationPublisher: AnyPublisher<CMTime, Never> { durationSubject.eraseToAnyPublisher() }
    var bufferProgressPublisher: AnyPublisher<Double, Never> { bufferProgressSubject.eraseToAnyPublisher() }
    var subtitleContentPublisher: AnyPublisher<MacSubtitleContent?, Never> { subtitleContentSubject.eraseToAnyPublisher() }
    var renderRevisionPublisher: AnyPublisher<UInt64, Never> { renderRevisionSubject.eraseToAnyPublisher() }
    var surfaceSyncPublisher: AnyPublisher<UInt64, Never> { surfaceSyncSubject.eraseToAnyPublisher() }
    var pictureInPictureActivePublisher: AnyPublisher<Bool, Never> {
        pictureInPictureActiveSubject.eraseToAnyPublisher()
    }
    var pictureInPicturePossiblePublisher: AnyPublisher<Bool, Never> {
        pictureInPicturePossibleSubject.eraseToAnyPublisher()
    }

    var isPictureInPictureSupported: Bool {
        player.pictureInPicture?.isSupported == true
    }

    var isPictureInPicturePossible: Bool {
        player.pictureInPicture?.isPossible == true
    }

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
    private var isPictureInPictureAllowed: Bool
    private var scaleMode: VideoScaleMode = .fit
    private var volumeValue: Float = 0.7

    private var eventTask: Task<Void, Never>?
    private var pipTask: Task<Void, Never>?
    private var subtitleAnimationTask: Task<Void, Never>?
    private var subtitleAnimationToken = UUID()
    private var pipPanelLayoutTask: Task<Void, Never>?
    private var pipPanelResizeObserver: MacPiPNotificationToken?
    private weak var observedPiPPanel: NSWindow?
    private weak var transformedPiPContentLayer: CALayer?
    private var originalPiPContentLayerAnchorPoint: CGPoint?
    private var originalPiPContentLayerMasksToBounds: Bool?
    private var isPerformingLoad = false
    private var pipPossibleCancellable: AnyCancellable?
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
    private(set) var hasRenderedVideoFrame = false

#if DEBUG
    private var performanceLoadStartedAt: CFAbsoluteTime?
    private var performanceBufferingStartedAt: CFAbsoluteTime?
    private var performanceBufferingCount = 0
    private var performanceLastSampleAt: CFAbsoluteTime = 0
    private var performanceLastBytesRead: Int64 = 0
    private var performanceLastDroppedFrames = 0
    private var performanceDidLogFirstFrame = false
#endif

    init(pictureInPictureAllowed: Bool = true) {
        let signature = Self.currentSignature()
        self.configSignature = signature
        self.isPictureInPictureAllowed = pictureInPictureAllowed
        self.player = VPlayer(
            configuration: Self.makeConfiguration(
                signature: signature,
                scaleMode: .fit,
                volume: 0.7,
                pictureInPictureAllowed: pictureInPictureAllowed
            )
        )
        super.init()
        subscribeToPlayer(player)
    }

    deinit {
        eventTask?.cancel()
        pipTask?.cancel()
        subtitleAnimationTask?.cancel()
        pipPanelLayoutTask?.cancel()
        pipPossibleCancellable?.cancel()
    }

    func load(
        url: URL,
        headers: [String: String] = [:],
        startPosition: CMTime? = nil,
        isLiveStream: Bool = false,
        disablePersistentConnection: Bool = false,
        preserveLoadingStateUntilPlay: Bool = false
    ) async throws {
        let playbackURL = url.isFileURL ? URL(fileURLWithPath: url.path, isDirectory: false) : url
        VanmoLogger.player.info("[MacVPlayerEngine] load() url=\(playbackURL.safePlaybackLogDescription, privacy: .public)")
        try await performLoad(
            startPosition: startPosition,
            preserveLoadingStateUntilPlay: preserveLoadingStateUntilPlay
        ) { instance in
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

    func load(
        segments: [MacVPlayerSegmentInput],
        startPosition: CMTime? = nil,
        preserveLoadingStateUntilPlay: Bool = false
    ) async throws {
        VanmoLogger.player.info("[MacVPlayerEngine] load(segments:) count=\(segments.count, privacy: .public)")
        let mapped = segments.map { MediaSegment(url: $0.url, duration: $0.duration) }
        try await performLoad(
            startPosition: startPosition,
            preserveLoadingStateUntilPlay: preserveLoadingStateUntilPlay
        ) { instance in
            try await instance.open(segments: mapped)
        }
    }

    /// 当 `preserveLoadingStateUntilPlay == true` 时，加载结束不发过渡性的 `.paused`，
    /// 由调用方紧接着调用 `play()` 直接从 `.loading` 切至 `.playing`。
    private func performLoad(
        startPosition: CMTime?,
        preserveLoadingStateUntilPlay: Bool,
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
        hasRenderedVideoFrame = false
        currentDurationSeconds = 0
        availableChapters = []
        audioTrackMap = [:]
        embeddedSubtitleMap = [:]
        cancelSubtitleAnimationPolling()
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

            if !preserveLoadingStateUntilPlay, case .loading = state {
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
        refreshSubtitles(at: player.currentTime)
    }

    func pause() {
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
        isPerformingLoad = false
        expectedInitialPosition = nil
        initialResumeGuardDeadline = 0
        hasRenderedVideoFrame = false
        availableChapters = []
        audioTrackMap = [:]
        embeddedSubtitleMap = [:]
        latestErrorMessage = nil
        currentDurationSeconds = 0
        stateSubject.send(.idle)
        currentTimeSubject.send(.zero)
        durationSubject.send(.zero)
        bufferProgressSubject.send(0)
        cancelSubtitleAnimationPolling()
        subtitleContentSubject.send(nil)

        let instance = player
        if let coordinator = instance.pictureInPicture {
            coordinator.canStartAutomaticallyFromInline = false
            if coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true {
                coordinator.stop()
            }
        }
        resetPictureInPictureState()
        pictureInPicturePossibleSubject.send(false)
        let previousStop = stopTask
        stopTask = Task { @MainActor in
            await previousStop?.value
            await instance.stop()
        }
    }

    @discardableResult
    func togglePictureInPicture() -> Bool {
        guard let coordinator = player.pictureInPicture, coordinator.isSupported else {
            return false
        }
        if coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true {
#if DEBUG
            VanmoLogger.player.info("[Debug][PiP] platform=macos action=stop engine=vplayer")
#endif
            coordinator.stop()
            return true
        }
        guard coordinator.isPossible else {
            return false
        }
#if DEBUG
        VanmoLogger.player.info("[Debug][PiP] platform=macos action=start engine=vplayer")
#endif
        coordinator.start()
        return true
    }

    func stopPictureInPicture() {
        guard let coordinator = player.pictureInPicture else {
            resetPictureInPictureState()
            return
        }
        let isControllerActive = coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true
        if isControllerActive {
            coordinator.stop()
        } else if pictureInPictureActiveSubject.value {
            // 可能处于 willStart 过渡期或系统漏发 didStop：先请求停止，短窗口后若仍未活跃则兜底复位。
            coordinator.stop()
            let targetPlayer = player
            Task { @MainActor [weak self, weak targetPlayer] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, let targetPlayer, self.player === targetPlayer else { return }
                let stillActive = targetPlayer.pictureInPicture?.isActive == true
                    || targetPlayer.pictureInPicture?.controller?.isPictureInPictureActive == true
                if !stillActive {
                    self.resetPictureInPictureState()
                }
            }
        } else {
            resetPictureInPictureState()
        }
    }

    func setPictureInPictureAllowed(_ allowed: Bool) {
        isPictureInPictureAllowed = allowed
        if allowed {
            if player.pictureInPicture == nil, AVPictureInPictureController.isPictureInPictureSupported() {
                player.enablePictureInPicture(.enabled)
                bindPictureInPicture(on: player)
            } else if let coordinator = player.pictureInPicture {
                coordinator.canStartAutomaticallyFromInline = true
                pictureInPicturePossibleSubject.send(coordinator.isPossible)
            }
        } else if let coordinator = player.pictureInPicture {
            coordinator.canStartAutomaticallyFromInline = false
            if coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true {
                coordinator.stop()
            }
            resetPictureInPictureState()
            pictureInPicturePossibleSubject.send(false)
        }
    }

    func setVolume(_ value: Float) {
        volumeValue = min(max(value, 0), 1)
        player.setVolume(volumeValue)
    }

    func setScaleMode(_ mode: VideoScaleMode) {
        scaleMode = mode
        player.setVideoConfiguration(Self.makeVideoOutputConfig(scaleMode: mode))
        surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
    }

    func currentThumbnail() -> NSImage? {
        guard let cgImage = player.captureCurrentFrame() else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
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
            cancelSubtitleAnimationPolling()
            try? await player.selectSubtitleTrack(nil)
            subtitleContentSubject.send(nil)
            return
        }
        if embeddedSubtitleMap.isEmpty {
            _ = await availableSubtitleTracks()
        }
        guard let trackID = embeddedSubtitleMap[index] else { return }
        let targetGeneration = loadGeneration
        let targetPlayer = player
        do {
            try await targetPlayer.selectSubtitleTrack(trackID)
            guard loadGeneration == targetGeneration, player === targetPlayer else { return }
            targetPlayer.setSubtitleDelay(lastSubtitleDelay)
            // The SDK rebuilds the active cue from its read-ahead subtitle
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
            VanmoLogger.subtitle.error("[MacVPlayerEngine] selectSubtitleTrack failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func selectExternalSubtitle(url: URL, delay: TimeInterval) async throws {
        cancelSubtitleAnimationPolling()
        let targetGeneration = loadGeneration
        let targetPlayer = player
        targetPlayer.clearExternalSubtitles()
        do {
            _ = try await targetPlayer.loadExternalSubtitle(url: url)
            guard loadGeneration == targetGeneration, player === targetPlayer else {
                targetPlayer.clearExternalSubtitles()
                return
            }
            lastSubtitleDelay = delay
            targetPlayer.setSubtitleDelay(delay)
            MacSubtitleFontRegistry.shared.register(targetPlayer.subtitleFonts)
            refreshSubtitles(at: targetPlayer.currentTime, forcePublish: true)
            VanmoLogger.subtitle.info("[MacVPlayerEngine] external subtitle loaded: \(url.lastPathComponent, privacy: .public)")
        } catch {
            let isCancelled = (error as? VPlayerError) == .cancelled || error is CancellationError
            if loadGeneration == targetGeneration, player === targetPlayer, !isCancelled {
                subtitleContentSubject.send(nil)
            }
            let message = MacVPlayerSubtitleErrorMessage.localizedDescription(for: error)
            VanmoLogger.subtitle.error("[MacVPlayerEngine] external subtitle failed: \(message, privacy: .public)")
            throw NSError(
                domain: "com.vanmo.vplayer.subtitle",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    func clearExternalSubtitle() {
        cancelSubtitleAnimationPolling()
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
            pipTask?.cancel()
            pipTask = nil
            teardownPictureInPicturePanelObservation()
            pipPossibleCancellable?.cancel()
            pipPossibleCancellable = nil
            if let coordinator = player.pictureInPicture {
                coordinator.canStartAutomaticallyFromInline = false
                if coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true {
                    coordinator.stop()
                }
            }
            resetPictureInPictureState()
            pictureInPicturePossibleSubject.send(false)
            await player.shutdown()
            configSignature = desired
            configuredStartPosition = startPosition
            let nextPlayer = VPlayer(
                configuration: Self.makeConfiguration(
                    signature: desired,
                    scaleMode: scaleMode,
                    volume: volumeValue,
                    startPosition: startPosition,
                    pictureInPictureAllowed: isPictureInPictureAllowed
                )
            )
            player = nextPlayer
            subscribeToPlayer(nextPlayer)
            renderRevisionSubject.send(renderRevisionSubject.value &+ 1)
        } else {
            await player.stop()
            if let coordinator = player.pictureInPicture {
                coordinator.canStartAutomaticallyFromInline = isPictureInPictureAllowed
                let isActive = isPictureInPictureAllowed && (coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true)
                pictureInPictureActiveSubject.send(isActive)
                pictureInPicturePossibleSubject.send(coordinator.isPossible)
                if isActive {
                    if observedPiPPanel == nil {
                        schedulePictureInPicturePanelLayoutFix()
                    }
                } else {
                    resetPictureInPictureState()
                }
                if pipTask == nil {
                    bindPictureInPicture(on: player)
                }
            } else {
                resetPictureInPictureState()
                pictureInPicturePossibleSubject.send(false)
            }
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
        teardownPictureInPicturePanelObservation()
        pipPossibleCancellable?.cancel()
        pipPossibleCancellable = nil

        if let coordinator = instance.pictureInPicture {
            let isActive = coordinator.isActive || coordinator.controller?.isPictureInPictureActive == true
            pictureInPictureActiveSubject.send(isActive)
            pictureInPicturePossibleSubject.send(coordinator.isPossible)
            if isActive {
                schedulePictureInPicturePanelLayoutFix()
            } else {
                restorePiPContentLayerTransform()
            }
            pipPossibleCancellable = coordinator.controller?
                .publisher(for: \.isPictureInPicturePossible, options: [.initial, .new])
                .receive(on: RunLoop.main)
                .sink { [weak self, weak instance] possible in
                    guard let self, self.player === instance else { return }
                    if self.pictureInPicturePossibleSubject.value != possible {
                        self.pictureInPicturePossibleSubject.send(possible)
                    }
                }
            pipTask = Task { @MainActor [weak self, weak instance] in
                guard let instance else { return }
                for await pipEvent in coordinator.events {
                    guard let self, self.player === instance else { return }
                    switch pipEvent {
                    case .willStart:
                        self.pictureInPictureActiveSubject.send(true)
                        self.pictureInPicturePossibleSubject.send(coordinator.isPossible)
                        self.schedulePictureInPicturePanelLayoutFix()
                    case .didStart:
                        self.pictureInPictureActiveSubject.send(true)
                        self.pictureInPicturePossibleSubject.send(coordinator.isPossible)
                        self.schedulePictureInPicturePanelLayoutFix()
                    case .renderSizeChanged:
                        guard self.pictureInPictureActiveSubject.value || coordinator.isActive else { continue }
                        _ = self.applyPictureInPicturePanelLayoutFix()
                    case .willStop:
                        // 退出过渡动画期间保持 resize 监听与黑色背景，让画面跟随小窗平滑放大回主窗尺寸，
                        // 避免冻结在左下角露出大片空白过渡区域；到 didStop 时再统一拆卸并复位。
                        self.pipPanelLayoutTask?.cancel()
                        self.pipPanelLayoutTask = nil
                        _ = self.applyPictureInPicturePanelLayoutFix()
                    case .didStop:
                        self.resetPictureInPictureState()
                        self.pictureInPicturePossibleSubject.send(coordinator.isPossible)
                    case .failed(let reason):
                        if !coordinator.isActive {
                            self.resetPictureInPictureState()
                        } else {
                            self.pictureInPictureActiveSubject.send(true)
                        }
                        self.pictureInPicturePossibleSubject.send(coordinator.isPossible)
                        VanmoLogger.player.error("[MacVPlayerEngine] PiP failed: \(reason, privacy: .public)")
                    default:
                        break
                    }
                }
            }
        } else {
            resetPictureInPictureState()
            pictureInPicturePossibleSubject.send(false)
        }
    }

    private enum PiPPanelFixResult {
        case notFound
        case matchedHidden
        case matchedVisible
    }

    /// macOS AVKit 在 `AVSampleBufferDisplayLayer` 画中画下存在三层问题：
    /// 1. 日间模式下 `PIPPanel` 继承 `NSAppearanceNameAqua`，其 `NSNextStepFrame` 底层背景为纯白 `(1,1,1,1)`，
    ///    会从小窗边缘泄出白边，并在退出放大动画期间暴露大片白色背景；
    /// 2. `AVPictureInPictureSampleBufferDisplayLayerView` 以 `translatesAutoresizingMaskIntoConstraints = false`
    ///    且无 Auto Layout 约束的方式插入 `PIPPanel`，导致视图停留在主窗尺寸；
    /// 3. `CALayerHost` 内的 `AVSampleBufferDisplayLayerContentLayer` 保持主窗 `bounds` 与 `sublayerTransform`，
    ///    若直接修改宿主 `pictureInPictureLayer.frame` 会触发 AVKit 把小窗强行复位回默认尺寸并闪烁。
    /// 因此保持 `pictureInPictureLayer.frame` 不变，统一强制 `PIPPanel` 整条图层链为深色纯黑背景，
    /// 补齐小窗子视图伸缩并对 `AVSampleBufferDisplayLayerContentLayer` 施加等比缩放变换，退出完成时再恢复原值。
    private func schedulePictureInPicturePanelLayoutFix() {
        pipPanelLayoutTask?.cancel()
        _ = applyPictureInPicturePanelLayoutFix()
        pipPanelLayoutTask = Task { @MainActor [weak self] in
            // 面板与子视图在 willStart/didStart 之间异步挂载，短窗口内轮询并在命中可见面板后再复检一次。
            var matchedVisibleOnce = false
            for _ in 0..<12 {
                guard !Task.isCancelled, let self, self.pictureInPictureActiveSubject.value else { return }
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, self.pictureInPictureActiveSubject.value else { return }
                if self.applyPictureInPicturePanelLayoutFix() == .matchedVisible {
                    if matchedVisibleOnce {
                        return
                    }
                    matchedVisibleOnce = true
                }
            }
        }
    }

    @discardableResult
    private func applyPictureInPicturePanelLayoutFix() -> PiPPanelFixResult {
        guard let match = Self.findSampleBufferPiPPanelHierarchy() else {
            return .notFound
        }
        let panel = match.panel
        let containerView = match.displayLayerView.superview ?? match.contentView
        let targetBounds = containerView.bounds
        guard targetBounds.width > 1, targetBounds.height > 1 else {
            return .notFound
        }

        Self.applyDarkBackground(
            to: panel,
            contentView: match.contentView,
            displayLayerView: match.displayLayerView
        )

        // 仅在系统未给 AVPictureInPictureSampleBufferDisplayLayerView 安装有效 Auto Layout 约束时
        // 才切换为 autoresizingMask，避免与 macOS 14/15 或未来系统版本自带的约束冲突。
        let hasActiveConstraints = Self.hasActiveConstraints(on: match.displayLayerView, in: containerView)
        let frameMatches = abs(match.displayLayerView.frame.origin.x - targetBounds.origin.x) <= 0.5
            && abs(match.displayLayerView.frame.origin.y - targetBounds.origin.y) <= 0.5
            && abs(match.displayLayerView.frame.width - targetBounds.width) <= 0.5
            && abs(match.displayLayerView.frame.height - targetBounds.height) <= 0.5
        let needsFix = !hasActiveConstraints && (
            !match.displayLayerView.translatesAutoresizingMaskIntoConstraints
                || match.displayLayerView.autoresizingMask != [.width, .height]
                || !frameMatches
        )

        if needsFix {
            match.displayLayerView.translatesAutoresizingMaskIntoConstraints = true
            match.displayLayerView.autoresizingMask = [.width, .height]
            match.displayLayerView.frame = targetBounds
            match.displayLayerView.layoutSubtreeIfNeeded()
            panel.layoutIfNeeded()
#if DEBUG
            let width = Int(targetBounds.width.rounded())
            let height = Int(targetBounds.height.rounded())
            VanmoLogger.player.info("[Debug][PiP] platform=macos action=fixPanelLayout size=\(width, privacy: .public)x\(height, privacy: .public)")
#endif
        } else {
            // 拖拽缩放时 autoresizingMask 已同步 displayLayerView.frame，但子层 CALayerHost 可能尚未 layout；
            // 先确保视图与 CALayer 子树均完成布局，再按最新 hostBounds 计算内容层缩放变换。
            match.displayLayerView.layoutSubtreeIfNeeded()
        }

        var didApplyContentTransform = false
        if let rootLayer = match.displayLayerView.layer ?? match.contentView.layer {
            rootLayer.layoutIfNeeded()
            if let contentLayer = Self.findSublayer(
                in: rootLayer,
                matchingClassNameContaining: "AVSampleBufferDisplayLayerContentLayer"
            ) {
                didApplyContentTransform = applyTransform(to: contentLayer, fallbackBounds: targetBounds)
            }
        }

        observePiPPanelResizeIfNeeded(panel)
        return (match.isVisible && didApplyContentTransform) ? .matchedVisible : .matchedHidden
    }

    private static func applyDarkBackground(
        to panel: NSWindow,
        contentView: NSView,
        displayLayerView: NSView
    ) {
        if panel.appearance?.name != .darkAqua {
            panel.appearance = NSAppearance(named: .darkAqua)
        }
        if panel.backgroundColor != .black {
            panel.backgroundColor = .black
        }
        let black = NSColor.black.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // NSNextStepFrame（contentView.superview）在浅色模式下会被系统显式写入纯白背景，必须一并压黑。
        if let themeFrameLayer = contentView.superview?.layer, themeFrameLayer.backgroundColor != black {
            themeFrameLayer.backgroundColor = black
        }
        contentView.wantsLayer = true
        if contentView.layer?.backgroundColor != black {
            contentView.layer?.backgroundColor = black
        }
        displayLayerView.wantsLayer = true
        if displayLayerView.layer?.backgroundColor != black {
            displayLayerView.layer?.backgroundColor = black
        }
        CATransaction.commit()
    }

    @discardableResult
    private func applyTransform(to contentLayer: CALayer, fallbackBounds: CGRect) -> Bool {
        let hostBounds = contentLayer.superlayer?.bounds ?? fallbackBounds
        guard hostBounds.width > 1, hostBounds.height > 1 else { return false }

        let subT = contentLayer.sublayerTransform
        let videoSize = contentLayer.sublayers?.first?.frame.size ?? .zero
        let renderedWidth: CGFloat
        let renderedHeight: CGFloat
        if videoSize.width > 1, videoSize.height > 1 {
            // 用 2D 仿射包围盒计算渲染尺寸，兼容 Y 轴翻转或 90°/270° 旋转的竖屏视频。
            let affineWidth = videoSize.width * abs(subT.m11) + videoSize.height * abs(subT.m21)
            let affineHeight = videoSize.width * abs(subT.m12) + videoSize.height * abs(subT.m22)
            renderedWidth = affineWidth > 1 ? affineWidth : contentLayer.bounds.width
            renderedHeight = affineHeight > 1 ? affineHeight : contentLayer.bounds.height
        } else {
            renderedWidth = contentLayer.bounds.width
            renderedHeight = contentLayer.bounds.height
        }
        guard renderedWidth > 1, renderedHeight > 1 else { return false }

        let scaleX = hostBounds.width / renderedWidth
        let scaleY = hostBounds.height / renderedHeight
        let black = NSColor.black.cgColor
        // 系统若已自行完成正确缩放（例如未来 macOS 修复了 AVKit 行为），保持无侵入，仅压黑宿主背景。
        if abs(scaleX - 1.0) <= 0.01,
           abs(scaleY - 1.0) <= 0.01,
           CATransform3DIsIdentity(contentLayer.transform) {
            if let superlayer = contentLayer.superlayer, superlayer.backgroundColor != black {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                superlayer.backgroundColor = black
                CATransaction.commit()
            }
            return true
        }

        let targetTransform: CATransform3D
        let basisNormX = hypot(subT.m11, subT.m12)
        let basisNormY = hypot(subT.m21, subT.m22)
        if abs(basisNormX - basisNormY) > 0.001 {
            // 主窗口此前处于 stretch 拉伸模式时，按小窗自然比例还原。
            targetTransform = CATransform3DMakeScale(scaleX, scaleY, 1)
        } else {
            let uniformScale = min(scaleX, scaleY)
            targetTransform = CATransform3DMakeScale(uniformScale, uniformScale, 1)
        }
        let targetAnchor = CGPoint(x: 0.5, y: 0.5)
        let targetPosition = CGPoint(x: hostBounds.midX, y: hostBounds.midY)

        if transformedPiPContentLayer !== contentLayer {
            transformedPiPContentLayer = contentLayer
            originalPiPContentLayerAnchorPoint = contentLayer.anchorPoint
            originalPiPContentLayerMasksToBounds = contentLayer.masksToBounds
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let superlayer = contentLayer.superlayer, superlayer.backgroundColor != black {
            superlayer.backgroundColor = black
        }
        // 主窗口处于 .fill 模式时视频在 contentLayer 内可能超出 contentLayer.bounds，
        // 关闭其 masksToBounds 以由小窗 CALayerHost 统一裁剪，避免出现裁切+黑边。
        if contentLayer.masksToBounds {
            contentLayer.masksToBounds = false
        }
        if contentLayer.anchorPoint != targetAnchor {
            contentLayer.anchorPoint = targetAnchor
        }
        if abs(contentLayer.position.x - targetPosition.x) > 0.25
            || abs(contentLayer.position.y - targetPosition.y) > 0.25 {
            contentLayer.position = targetPosition
        }
        if !CATransform3DEqualToTransform(contentLayer.transform, targetTransform) {
            contentLayer.transform = targetTransform
        }
        CATransaction.commit()
        return true
    }

    private func restorePiPContentLayerTransform() {
        let candidate = transformedPiPContentLayer
            ?? Self.findSublayer(
                in: player.pictureInPictureLayer,
                matchingClassNameContaining: "AVSampleBufferDisplayLayerContentLayer"
            )
        let savedAnchor = originalPiPContentLayerAnchorPoint
        let savedMasksToBounds = originalPiPContentLayerMasksToBounds
        transformedPiPContentLayer = nil
        originalPiPContentLayerAnchorPoint = nil
        originalPiPContentLayerMasksToBounds = nil
        guard let contentLayer = candidate else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !CATransform3DIsIdentity(contentLayer.transform) {
            contentLayer.transform = CATransform3DIdentity
        }
        if let savedAnchor, contentLayer.anchorPoint != savedAnchor {
            contentLayer.anchorPoint = savedAnchor
        }
        if let savedMasksToBounds, contentLayer.masksToBounds != savedMasksToBounds {
            contentLayer.masksToBounds = savedMasksToBounds
        }
        let targetBounds = player.pictureInPictureLayer.bounds
        if targetBounds.width > 1, targetBounds.height > 1 {
            contentLayer.frame = targetBounds
        }
        player.pictureInPictureLayer.setNeedsLayout()
        CATransaction.commit()
    }

    private func observePiPPanelResizeIfNeeded(_ panel: NSWindow) {
        guard observedPiPPanel !== panel else { return }
        observedPiPPanel = panel
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pictureInPictureActiveSubject.value else { return }
                _ = self.applyPictureInPicturePanelLayoutFix()
            }
        }
        pipPanelResizeObserver = MacPiPNotificationToken(observer: observer)
    }

    private func teardownPictureInPicturePanelObservation() {
        pipPanelLayoutTask?.cancel()
        pipPanelLayoutTask = nil
        pipPanelResizeObserver = nil
        observedPiPPanel = nil
    }

    private func resetPictureInPictureState() {
        teardownPictureInPicturePanelObservation()
        restorePiPContentLayerTransform()
        pictureInPictureActiveSubject.send(false)
    }

    private static func findSublayer(
        in layer: CALayer,
        matchingClassNameContaining substring: String
    ) -> CALayer? {
        if NSStringFromClass(type(of: layer)).contains(substring) {
            return layer
        }
        for sublayer in layer.sublayers ?? [] {
            if let nested = findSublayer(in: sublayer, matchingClassNameContaining: substring) {
                return nested
            }
        }
        return nil
    }

    private struct PiPPanelMatch {
        let panel: NSWindow
        let contentView: NSView
        let displayLayerView: NSView
        let isVisible: Bool
    }

    private static func findSampleBufferPiPPanelHierarchy() -> PiPPanelMatch? {
        var hiddenFallback: PiPPanelMatch?
        for window in NSApp.windows {
            guard NSStringFromClass(type(of: window)).contains("PIPPanel"),
                  let contentView = window.contentView,
                  let displayLayerView = findSubview(
                    in: contentView,
                    matchingClassNameContaining: "AVPictureInPictureSampleBufferDisplayLayerView"
                  ) else {
                continue
            }
            let isVisible = window.isVisible && window.alphaValue > 0
            let match = PiPPanelMatch(
                panel: window,
                contentView: contentView,
                displayLayerView: displayLayerView,
                isVisible: isVisible
            )
            if isVisible {
                return match
            }
            if hiddenFallback == nil {
                hiddenFallback = match
            }
        }
        return hiddenFallback
    }

    private static func hasActiveConstraints(on view: NSView, in container: NSView) -> Bool {
        let referencesView: (NSLayoutConstraint) -> Bool = { constraint in
            constraint.isActive && (
                (constraint.firstItem as AnyObject?) === view
                    || (constraint.secondItem as AnyObject?) === view
            )
        }
        return container.constraints.contains(where: referencesView)
            || view.constraints.contains(where: referencesView)
    }

    private static func findSubview(
        in view: NSView,
        matchingClassNameContaining substring: String
    ) -> NSView? {
        for subview in view.subviews {
            if NSStringFromClass(type(of: subview)).contains(substring) {
                return subview
            }
            if let nested = findSubview(in: subview, matchingClassNameContaining: substring) {
                return nested
            }
        }
        return nil
    }

    private func handlePlaybackEvent(_ event: PlaybackEvent) {
        switch event {
        case .ready(let info):
            applyMediaInfo(info, from: player)
            if let coordinator = player.pictureInPicture {
                pictureInPicturePossibleSubject.send(coordinator.isPossible)
            }
            surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
        case .firstFrame:
            hasRenderedVideoFrame = true
            if let coordinator = player.pictureInPicture {
                pictureInPicturePossibleSubject.send(coordinator.isPossible)
            }
            if pictureInPictureActiveSubject.value {
                _ = applyPictureInPicturePanelLayoutFix()
            }
            surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
#if DEBUG
            if !performanceDidLogFirstFrame, let startedAt = performanceLoadStartedAt {
                performanceDidLogFirstFrame = true
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
                let dvActive = player.isSystemDolbyVisionActive
                VanmoLogger.player.info("[Debug][PlaybackPerf] event=firstFrame platform=macos engine=vplayer elapsedMs=\(elapsedMs, privacy: .public) systemDV=\(dvActive, privacy: .public)")
            }
#endif
        case .timeUpdated(let seconds):
            guard seconds.isFinite else { return }
            if !hasRenderedVideoFrame, stateSubject.value == .playing, seconds > 0.05 {
                hasRenderedVideoFrame = true
                surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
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
            // performLoad（open + 初始续播 seek）尚未完成前保持 .loading，
            // 避免 VPlayer 内部提前发出的 .ready/.buffering 导致黑屏阶段反复闪烁 loading。
            if isPerformingLoad, vState != .failed {
                return
            }
            // AsyncStream 队列里积压的 open 阶段 .ready/.preparing 可能在 play() 之后才被消费；
            // 已处于 .playing 时忽略这两个打开态事件，避免短暂回退为 .paused 引起闪烁。
            if stateSubject.value == .playing, (vState == .ready || vState == .preparing) {
                return
            }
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
            VanmoLogger.player.error("[MacVPlayerEngine] playback failed: \(String(describing: error), privacy: .public)")
            stateSubject.send(.error(error.localizedDescription))
        case .decodeFallback(let codec):
            VanmoLogger.player.info("[MacVPlayerEngine] hardware->software decode fallback codec=\(codec, privacy: .public)")
        case .dolbyVision(let profile, let behavior):
            let dvActive = player.isSystemDolbyVisionActive
            VanmoLogger.player.info("[MacVPlayerEngine] Dolby Vision profile=\(profile, privacy: .public) mode=\(behavior.degradationReason, privacy: .public) systemDV=\(dvActive, privacy: .public)")
            surfaceSyncSubject.send(surfaceSyncSubject.value &+ 1)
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

    private func refreshSubtitles(at seconds: Double, forcePublish: Bool = false) {
        guard player.selectedSubtitleTrack != nil else {
            cancelSubtitleAnimationPolling()
            if subtitleContentSubject.value != nil {
                subtitleContentSubject.send(nil)
            }
            return
        }
        let events = player.subtitles(at: seconds)
        let mapped = MacVPlayerSubtitleMapper.map(events)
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
                let mapped = MacVPlayerSubtitleMapper.map(events)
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

    private static func makeConfiguration(
        signature: EngineConfigSignature,
        scaleMode: VideoScaleMode,
        volume: Float,
        startPosition: Double? = nil,
        pictureInPictureAllowed: Bool = true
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
        config.pictureInPicture = (pictureInPictureAllowed && AVPictureInPictureController.isPictureInPictureSupported())
            ? .enabled
            : PictureInPictureConfiguration(
                isEnabled: false,
                startsAutomaticallyFromInline: false,
                prohibitsBackgroundAudio: true
            )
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
        VanmoLogger.player.info("[Debug][PlaybackPerf] event=sample platform=macos engine=vplayer fps=\(fps, privacy: .public) avSyncMs=\(avSyncMs, privacy: .public) droppedDelta=\(droppedDelta, privacy: .public) bytesDelta=\(bytesDelta, privacy: .public) videoBitrate=\(videoBitrate, privacy: .public) bufferingCount=\(bufferingCount, privacy: .public)")
    }
#endif
}

private final class MacPiPNotificationToken {
    private let observer: NSObjectProtocol

    init(observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NotificationCenter.default.removeObserver(observer)
    }
}
