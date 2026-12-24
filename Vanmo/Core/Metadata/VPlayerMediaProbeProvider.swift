import Foundation
import VanmoCore
import VPlayer
import VPlayerConfig
import VPlayerTypes

final class VPlayerMediaProbeProvider: MediaProbeProviding, @unchecked Sendable {
    func probe(url: URL, timeout: TimeInterval) async throws -> MediaProbeResult {
        try await probe(url: url, headerProvider: nil, timeout: timeout)
    }

    func probe(
        url: URL,
        headerProvider: (@Sendable () async -> [String: String])?,
        timeout: TimeInterval
    ) async throws -> MediaProbeResult {
        let playbackURL = url.isFileURL ? URL(fileURLWithPath: url.path, isDirectory: false) : url
        let info: MediaInfo

        if playbackURL.usesSMBScheme || playbackURL.usesFTPScheme || playbackURL.usesSFTPScheme {
            guard let source = VPlayerByteSourceAdapter(url: playbackURL) else {
                throw NetworkError.invalidURL
            }
            defer { source.close() }
            info = try await VPlayer.probe(source: source, timeout: max(timeout, 1))
        } else if playbackURL.isFileURL {
            info = try await VPlayer.probe(url: playbackURL, timeout: max(timeout, 1))
        } else {
            let extracted = StreamingRequestHeaders.extractUserAgent(from: await headerProvider?() ?? [:])
            let network = NetworkConfiguration(
                headers: extracted.headers,
                userAgent: extracted.userAgent,
                timeoutSeconds: max(timeout, 1),
                allowsAdaptivePlaylists: PrefetchConfig.isPlaylist(playbackURL)
            )
            info = try await VPlayer.probe(url: playbackURL, network: network, timeout: max(timeout, 1))
        }

        let duration = info.duration ?? 0
        let container = playbackURL.pathExtension.lowercased()
        let videoCodec = info.video.map { Self.normalizeVideoCodec($0.codecName) }
        var dynamicRange = Self.detectDynamicRange(from: info.video)
        if dynamicRange == nil, playbackURL.isFileURL {
            dynamicRange = await PlayerCapabilityProbe.detectDynamicRange(for: playbackURL)
        }

        let audioTracks: [VanmoCore.AudioTrackInfo] = info.audioTracks.enumerated().map { index, track in
            VanmoCore.AudioTrackInfo(
                id: index,
                language: track.language,
                title: track.title,
                codec: Self.normalizeAudioCodec(track.codecName),
                channels: track.channels > 0 ? track.channels : nil
            )
        }

        let subtitleTracks: [VanmoCore.SubtitleTrackInfo] = info.subtitles.enumerated().map { index, track in
            VanmoCore.SubtitleTrackInfo(
                id: index,
                language: track.language,
                title: track.title,
                isEmbedded: true,
                fileURL: nil
            )
        }

        return MediaProbeResult(
            status: duration > 0 || info.video != nil ? .success : .partial,
            duration: duration.isFinite ? max(duration, 0) : 0,
            container: container.isEmpty ? nil : container,
            videoWidth: info.video?.width,
            videoHeight: info.video?.height,
            videoCodec: videoCodec,
            dynamicRange: dynamicRange,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks
        )
    }

    private static func detectDynamicRange(from video: VideoStreamInfo?) -> DynamicRange? {
        guard let video else { return nil }
        if video.dolbyVision != nil {
            return .dolbyVision
        }
        switch video.color.transfer {
        case .pq:
            return .hdr10
        case .hlg:
            return .hlg
        default:
            return .sdr
        }
    }

    private static func normalizeVideoCodec(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("hevc") || lower.contains("h265") || lower.contains("hev1") {
            return "HEVC"
        } else if lower.contains("h264") || lower.contains("avc") {
            return "H.264"
        } else if lower.contains("av1") {
            return "AV1"
        } else if lower.contains("vp9") {
            return "VP9"
        } else if lower.contains("mpeg4") {
            return "MPEG-4"
        } else if lower.contains("mpeg2") {
            return "MPEG-2"
        }
        return raw.isEmpty ? "Unknown" : raw.uppercased()
    }

    private static func normalizeAudioCodec(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("truehd") || lower.contains("mlp") {
            return "TrueHD"
        } else if lower.contains("eac3") || lower.contains("e-ac-3") {
            return "Dolby Digital Plus"
        } else if lower.contains("ac3") || lower.contains("ac-3") {
            return "Dolby Digital"
        } else if lower.contains("dts") || lower.contains("dca") {
            return "DTS"
        } else if lower.contains("aac") {
            return "AAC"
        } else if lower.contains("flac") {
            return "FLAC"
        } else if lower.contains("opus") {
            return "Opus"
        } else if lower.contains("pcm") || lower.contains("lpcm") {
            return "LPCM"
        } else if lower.contains("mp3") || lower.contains("mp2") {
            return "MP3"
        } else if lower.contains("vorbis") {
            return "Vorbis"
        }
        return raw.isEmpty ? "Unknown" : raw.uppercased()
    }
}

enum MediaProbeBootstrap {
    @MainActor private static var isConfigured = false

    @MainActor
    static func configure() {
        guard !isConfigured else { return }
        isConfigured = true
        Task {
            await MediaProbeQueue.shared.setProvider(VPlayerMediaProbeProvider())
            await VideoThumbnailQueue.shared.setExtractor(VPlayerVideoThumbnailExtractor())
        }
    }
}
