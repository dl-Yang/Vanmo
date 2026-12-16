import Foundation
import VanmoCore

enum PlayerEngineFactory {
    @MainActor
    static func engine(
        for url: URL,
        ambientAudioSession: Bool = false,
        pictureInPictureAllowed: Bool = true
    ) -> PlayerEngine {
        let ext = url.pathExtension.lowercased()
        let format = SupportedFormat.detect(from: url)
        VanmoLogger.player.info("[EngineFactory] URL: \(url.safePlaybackLogDescription), ext: \(ext), format: \(format.logName)")

        if format == .discImage {
            VanmoLogger.player.info("[EngineFactory] 检测到原盘候选，使用 VPlayerEngine")
            return VPlayerEngine(pictureInPictureAllowed: pictureInPictureAllowed)
        }

#if DEBUG
        if PlaybackPreferences.debugNativeVideoEngine == .avFoundation,
           format == .native,
           MediaFormatProbe.nativeVideoExtensions.contains(ext) {
            VanmoLogger.player.info("[EngineFactory] Debug A/B override: AVPlayerEngine")
            return AVPlayerEngine(ambientAudioSession: ambientAudioSession)
        }
#endif

        // Local downloads and remote HTTP remuxes in .mp4/.mov often fail in
        // AVPlayer on Simulator and some device profiles. HLS stays native.
        if SupportedFormat.prefersVPlayer(for: url) {
            VanmoLogger.player.info("[EngineFactory] 选择 VPlayerEngine (VPlayer/LGPL FFmpeg)")
            return VPlayerEngine(pictureInPictureAllowed: pictureInPictureAllowed)
        }

        VanmoLogger.player.info("[EngineFactory] 选择 AVPlayerEngine (原生格式)")
        return AVPlayerEngine(ambientAudioSession: ambientAudioSession)
    }
}

private extension SupportedFormat {
    var logName: String {
        switch self {
        case .native: return "native"
        case .ffmpeg: return "ffmpeg"
        case .discImage: return "discImage"
        }
    }
}
