import Foundation
import VanmoCore

enum MacPlayerEngineKind: Sendable {
    case avFoundation
    case vplayer
    case unsupportedDisc
}

enum MacPlayerEngineFactory {
    static func engineKind(for url: URL) -> MacPlayerEngineKind {
        let format = SupportedFormat.detect(from: url)
        VanmoLogger.player.info(
            "[MacEngineFactory] URL: \(url.safePlaybackLogDescription), ext: \(url.pathExtension.lowercased()), format: \(format.logName)"
        )

        if format == .discImage {
            if url.pathExtension.lowercased() == "iso" || !url.isFileURL {
                VanmoLogger.player.info("[MacEngineFactory] 检测到 ISO 或远程原盘，暂不支持直接播放")
                return .unsupportedDisc
            }
            VanmoLogger.player.info("[MacEngineFactory] 检测到本地 BDMV/MPLS，选择 MacVPlayerEngine")
            return .vplayer
        }

#if DEBUG
        if PlaybackPreferences.debugNativeVideoEngine == .avFoundation,
           format == .native,
           MediaFormatProbe.nativeVideoExtensions.contains(url.pathExtension.lowercased()) {
            VanmoLogger.player.info("[MacEngineFactory] Debug A/B override: AVPlayer")
            return .avFoundation
        }
#endif

        if SupportedFormat.prefersVPlayer(for: url) {
            VanmoLogger.player.info("[MacEngineFactory] 选择 MacVPlayerEngine (VPlayer/LGPL FFmpeg)")
            return .vplayer
        }

        VanmoLogger.player.info("[MacEngineFactory] 选择 AVPlayer (原生格式)")
        return .avFoundation
    }
}

enum MacPlayerPlaybackError: LocalizedError {
    case unsupportedDiscFormat
    case fileNotAccessible(String)
    case ffmpegLoadFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedDiscFormat:
            return L10n.tr("当前版本暂不支持 .iso 镜像直接播放；本地未加密 BDMV 目录与 .mpls 已支持。")
        case .fileNotAccessible(let message):
            return message
        case .ffmpegLoadFailed(let message):
            return "该格式需要 FFmpeg 解码，但当前 macOS VPlayer 加载失败：\(message)"
        }
    }
}

private extension URL {
    var safePlaybackLogDescription: String {
        if isFileURL {
            return "file://\(lastPathComponent)"
        }
        let host = host ?? ""
        let path = path.isEmpty ? "/" : path
        return "\(scheme ?? "")://\(host)\(path)"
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
