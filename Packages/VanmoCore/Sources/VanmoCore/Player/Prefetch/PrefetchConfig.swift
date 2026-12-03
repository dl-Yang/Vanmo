import Foundation

/// 本地 HTTP 代理预缓存配置（会话级临时缓存，退出播放即清理）。
public enum PrefetchConfig {
    /// 单块大小（字节）
    /// 512 KiB：相对 256 KiB 将公网 Range 请求数与代理往返开销减半，
    /// 同时单块在常规宽带下仍只需数百毫秒即可完整到达，兼顾首屏响应。
    public static let chunkSize = 512 * 1024

    /// 内存中保留的最大缓存字节（超出部分 spill 到 tmp）
    public static let maxMemoryCache = 64 * 1024 * 1024

    /// 同时回源的最大并发数（FetchLimiter 全局上限）
    /// 控制在 8 路：在保留 HTTP/2 单连接安全裕量（远低于触发 -1005 的 16 路）的同时，
    /// 允许前台播放流（4 路）与后台批量预取并行不互相阻塞。
    public static let maxConcurrentFetches = 8

    /// HTTP 主读取流默认 4 路并发（512 KiB × 4 = 2 MiB 在途窗口），既能吃满带宽又避免连接重置雪崩。
    /// Debug 仍可通过 VANMO_PREFETCH_PIPELINE_DEPTH 覆盖 4/8/16 做同源验证。
    public static var httpPipelineDepth: Int {
#if DEBUG
        if let rawValue = ProcessInfo.processInfo.environment["VANMO_PREFETCH_PIPELINE_DEPTH"],
           let value = Int(rawValue),
           [4, 8, 16].contains(value) {
            return value
        }
#endif
        return 4
    }

    /// 会话清理时等待片源关闭和在途读取的上限。SMB/FTP/SFTP 断连可能不响应取消。
    public static let cleanupDrainTimeout: Duration = .seconds(3)

    /// 从当前播放点向后预缓存的时间目标。
    public static let aheadTargetSeconds: TimeInterval = 180

    /// 续播和 seek 的关键帧在播放点之前。先缓存这一小段，避免解码追上时钟前一直黑屏。
    public static let lookbehindTargetSeconds: TimeInterval = 15

    /// 向前回看的字节上限。按片源平均码率换算，避免高码率把回看拉得太长。
    public static let maxLookbehindBytes: Int64 = 8 * 1024 * 1024

    /// 单个会话保留的预缓存字节上限。内存仍受 `maxMemoryCache` 约束，超出部分在 tmp。
    public static let maxSessionCacheBytes: Int64 = 256 * 1024 * 1024

    /// 用总长度和时长把「向后 180 秒」换成字节，并夹在单会话上限内。
    public static func aheadByteBudget(totalSize: Int64, duration: TimeInterval) -> Int64 {
        let cap = maxSessionCacheBytes
        guard totalSize > 0, duration > 0 else { return cap }
        let byTime = Int64((Double(totalSize) / duration) * aheadTargetSeconds)
        return max(Int64(chunkSize), min(cap, byTime))
    }

    /// 播放点之前要先备好的字节。没有时长时用上限，有时长时按平均码率取 15 秒。
    public static func lookbehindByteBudget(totalSize: Int64, duration: TimeInterval) -> Int64 {
        let cap = maxLookbehindBytes
        guard totalSize > 0, duration > 0 else { return cap }
        let byTime = Int64((Double(totalSize) / duration) * lookbehindTargetSeconds)
        return max(Int64(chunkSize), min(cap, byTime))
    }

    /// tmp 根目录名（位于 temporaryDirectory 下）
    public static let prefetchDirectoryName = "prefetch"

    /// 代理路径前缀
    public static let streamPathPrefix = "/stream/"

    /// 本地 prefetch 代理 URL（`http://127.0.0.1:<port>/stream/<token>`）。
    public static func isProxyURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http" else { return false }
        guard url.host == "127.0.0.1" || url.host?.lowercased() == "localhost" else { return false }
        return url.path.hasPrefix(streamPathPrefix)
    }

    /// Emby / Jellyfin `/Videos/.../stream` 与 Plex 转码地址。渐进直链走 localhost
    /// 文件预取；`.m3u8` 播放列表仍直连，因为代理只按字节区间缓存单个文件。
    public static func isMediaServerStreamURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/videos/"), path.contains("/stream") || path.contains("/master.m3u8") {
            return true
        }
        return path.contains("/transcode/universal/start.m3u8")
    }

    /// 媒体服务器的 HLS 播放列表不进入文件预取。`/Videos/.../stream` 与 Plex part 直链返回 false。
    public static func isMediaServerPlaylist(_ url: URL) -> Bool {
        isMediaServerStreamURL(url) && url.path.lowercased().contains(".m3u8")
    }

    /// 任意 http(s) 的 `.m3u8` / `.m3u` 播放列表都不进入文件预取：代理只按字节区间缓存单个文件，
    /// 无法改写播放列表里的相对分片地址。
    public static func isPlaylist(_ url: URL) -> Bool {
        MediaFormatProbe.playlistExtensions.contains(url.pathExtension.lowercased())
    }

    /// Prefetch 二次 GET 会掐掉第一条 body；Emby/Jellyfin 直连上
    /// `isSecondOpen` 也会对 4K 再打一轮探测，拖长首帧。
    public static func shouldDisableSecondOpen(for url: URL) -> Bool {
        isProxyURL(url) || isMediaServerStreamURL(url)
    }
}

/// 续播 seek 完成前，引擎会先把播放头报成 0。这段时间用预定起点，避免向前填充从文件头开始。
public enum PrefetchResumePlayhead {
    public static func resolve(
        reported: TimeInterval,
        pendingStart: TimeInterval?
    ) -> (time: TimeInterval, pendingStart: TimeInterval?) {
        guard let pending = pendingStart, pending > 1 else {
            return (reported, pendingStart)
        }
        if reported < 1 {
            return (pending, pending)
        }
        return (reported, nil)
    }
}

/// 进度条上的本地缓存区间，按成片时长的比例表示，不是加载百分比。
public struct MediaCacheSpan: Sendable, Equatable {
    public var startFraction: Double
    public var endFraction: Double

    public static let empty = MediaCacheSpan(startFraction: 0, endFraction: 0)

    public init(startFraction: Double, endFraction: Double) {
        self.startFraction = startFraction
        self.endFraction = endFraction
    }
}
