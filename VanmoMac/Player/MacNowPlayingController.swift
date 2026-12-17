import AppKit
import MediaPlayer
import VanmoCore

/// 把当前 macOS 播放状态发布到系统「正在播放」与控制中心，并响应硬件媒体键及远程控制指令。
@MainActor
final class MacNowPlayingController {
    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onSkip: ((TimeInterval) -> Void)?
    var onSeek: ((TimeInterval) -> Void)?
    var onPreviousTrack: (() -> Void)?
    var onNextTrack: (() -> Void)?

    private var installed = false
    private var title = ""
    private var subtitle: String?
    private var isLive = false
    private var canGoPrevious = false
    private var canGoNext = false
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var artworkURL: URL?
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var lastElapsed: TimeInterval = 0
    private var lastDuration: TimeInterval = 0
    private var lastRate: Float = 0
    private var lastIsPlaying = false

    func start(
        title: String,
        subtitle: String?,
        isLive: Bool,
        canGoPrevious: Bool = false,
        canGoNext: Bool = false
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isLive = isLive
        self.canGoPrevious = canGoPrevious
        self.canGoNext = canGoNext
        installCommandsIfNeeded()
        applyCommandAvailability()
        publish()
        VanmoLogger.player.info("[MacNowPlaying] started live=\(isLive, privacy: .public)")
    }

    func updateMetadata(title: String, subtitle: String?, isLive: Bool) {
        self.title = title
        self.subtitle = subtitle
        self.isLive = isLive
        guard installed else { return }
        applyCommandAvailability()
        publish()
    }

    func updateTrackNavigation(canGoPrevious: Bool, canGoNext: Bool) {
        self.canGoPrevious = canGoPrevious
        self.canGoNext = canGoNext
        guard installed else { return }
        applyCommandAvailability()
    }

    func setArtwork(from url: URL?) {
        guard url != artworkURL else { return }
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkURL = url
        guard let url, installed else { return }
        artworkTask = Task { [weak self] in
            let image = await Self.loadImage(at: url)
            guard !Task.isCancelled, let self, self.installed, self.artworkURL == url, let image else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.publish()
        }
    }

    func update(elapsed: TimeInterval, duration: TimeInterval, rate: Float, isPlaying: Bool) {
        guard installed else { return }
        lastElapsed = elapsed
        lastDuration = duration
        lastRate = rate
        lastIsPlaying = isPlaying
        publish()
    }

    func stop() {
        artworkTask?.cancel()
        artworkTask = nil
        artworkURL = nil
        artwork = nil
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
        commandTokens.removeAll()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = false
        center.pauseCommand.isEnabled = false
        center.togglePlayPauseCommand.isEnabled = false
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
        center.nextTrackCommand.isEnabled = false

        onPlay = nil
        onPause = nil
        onTogglePlayPause = nil
        onSkip = nil
        onSeek = nil
        onPreviousTrack = nil
        onNextTrack = nil

        if installed {
            installed = false
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            VanmoLogger.player.info("[MacNowPlaying] stopped")
        }
    }

    private func installCommandsIfNeeded() {
        guard !installed else { return }
        installed = true
        let center = MPRemoteCommandCenter.shared()
        add(center.playCommand) { [weak self] _ in
            self?.logRemote("play")
            self?.onPlay?()
        }
        add(center.pauseCommand) { [weak self] _ in
            self?.logRemote("pause")
            self?.onPause?()
        }
        add(center.togglePlayPauseCommand) { [weak self] _ in
            guard let self else { return }
            self.logRemote("toggle")
            if let onToggle = self.onTogglePlayPause {
                onToggle()
            } else if self.lastIsPlaying || self.lastRate > 0 {
                self.onPause?()
            } else {
                self.onPlay?()
            }
        }
        add(center.skipForwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            self?.logRemote("skipForward")
            self?.onSkip?(interval)
        }
        add(center.skipBackwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            self?.logRemote("skipBackward")
            self?.onSkip?(-interval)
        }
        add(center.changePlaybackPositionCommand) { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return }
            self?.logRemote("seek")
            self?.onSeek?(position)
        }
        add(center.previousTrackCommand) { [weak self] _ in
            self?.logRemote("previousTrack")
            self?.onPreviousTrack?()
        }
        add(center.nextTrackCommand) { [weak self] _ in
            self?.logRemote("nextTrack")
            self?.onNextTrack?()
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
    }

    private func applyCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        let canSeek = !isLive
        center.skipForwardCommand.isEnabled = canSeek
        center.skipBackwardCommand.isEnabled = canSeek
        center.changePlaybackPositionCommand.isEnabled = canSeek
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = !isLive && canGoPrevious
        center.nextTrackCommand.isEnabled = !isLive && canGoNext
    }

    private func add(
        _ command: MPRemoteCommand,
        handler: @escaping @MainActor (MPRemoteCommandEvent) -> Void
    ) {
        let token = command.addTarget { event in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    handler(event)
                }
            } else {
                Task { @MainActor in
                    handler(event)
                }
            }
            return .success
        }
        commandTokens.append((command, token))
    }

    private func logRemote(_ command: String) {
#if DEBUG
        VanmoLogger.player.info("[Debug][Player] platform=macos event=nowPlaying remote=\(command, privacy: .public)")
#endif
    }

    private func publish() {
        guard installed else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, lastElapsed),
            MPNowPlayingInfoPropertyPlaybackRate: lastRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let subtitle, !subtitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = subtitle
        }
        if isLive {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        } else if lastDuration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = lastDuration
        }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = lastIsPlaying ? .playing : .paused
    }

    private static func loadImage(at url: URL) async -> NSImage? {
        if url.isFileURL {
            return NSImage(contentsOfFile: url.path)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode,
              (200...299).contains(status),
              let image = NSImage(data: data) else {
            return nil
        }
        return image
    }
}
