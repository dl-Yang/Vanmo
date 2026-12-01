import CoreGraphics
import Foundation
import UIKit
import VanmoCore
import VPlayer
import VPlayerConfig
import VPlayerTypes

/// 拖动预览用的第二路会话。基于 `VPlayer.ScrubPreviewSession`（硬解优先+软解自动降级，仅解关键帧）。
@MainActor
final class ScrubPreviewLane {
    var onFrame: ((UIImage) -> Void)?

    private var session: ScrubPreviewSession?
    private var proxyToken: String?
    private var sharedProxyURL: URL?
    private var openedSharedProxyURL: URL?
    private var byteSourceAdapter: VPlayerByteSourceAdapter?
    private var latestTime: TimeInterval?
    private var captureTask: Task<Void, Never>?
    private var isReady = false
    private var isClosed = false
    private var sourceURL: URL?
    private var sourceHeaders: [String: String] = [:]
    private var sourceHeaderProvider: (@Sendable () async -> [String: String])?
    private var trickplay: EmbyTrickplayInfo?
    private var trickplayResolved = false
    private var trickplaySheets: [Int: CGImage] = [:]

    func request(
        at time: TimeInterval,
        originalURL: URL,
        headers: [String: String],
        headerProvider: (@Sendable () async -> [String: String])?,
        sharedProxyURL: URL? = nil
    ) {
        isClosed = false
        if let openedSharedProxyURL, openedSharedProxyURL != sharedProxyURL {
#if DEBUG
            VanmoLogger.player.info("[Debug][Player] event=previewLaneReset reason=sharedProxyChanged")
#endif
            resetSession()
        } else if proxyToken != nil, let sharedProxyURL, PrefetchConfig.isProxyURL(sharedProxyURL) {
#if DEBUG
            VanmoLogger.player.info("[Debug][Player] event=previewLaneReset reason=sharedProxyAvailable")
#endif
            resetSession()
        }
        latestTime = time
        sourceURL = originalURL
        sourceHeaders = headers
        sourceHeaderProvider = headerProvider
        self.sharedProxyURL = sharedProxyURL
        kickCapture()
    }

    func close() {
        isClosed = true
        latestTime = nil
        captureTask?.cancel()
        captureTask = nil
#if DEBUG
        VanmoLogger.player.info("[Debug][Player] event=previewLaneClose hadProxy=\(self.proxyToken != nil, privacy: .public)")
#endif
        resetSession()
        onFrame = nil
    }

    private func resetSession() {
        isReady = false
        let existingSession = session
        session = nil
        let existingAdapter = byteSourceAdapter
        byteSourceAdapter = nil
        openedSharedProxyURL = nil
        let token = proxyToken
        proxyToken = nil

        if existingSession != nil || existingAdapter != nil || token != nil {
            Task {
                await existingSession?.close()
                existingAdapter?.close()
                if let token {
                    await PrefetchProxy.shared.unregister(token: token)
                }
            }
        }
    }

    private func open(
        originalURL: URL,
        headers: [String: String],
        headerProvider: (@Sendable () async -> [String: String])?
    ) async {
        let resolved = await Self.resolve(
            originalURL: originalURL,
            headers: headers,
            headerProvider: headerProvider,
            sharedProxyURL: sharedProxyURL
        )
        guard !isClosed, !Task.isCancelled else {
            if let token = resolved.token {
                await PrefetchProxy.shared.unregister(token: token)
            }
            return
        }
        proxyToken = resolved.token
        openedSharedProxyURL = resolved.token == nil && PrefetchConfig.isProxyURL(resolved.url) ? resolved.url : nil

        let decodePolicy: DecodePolicy = PlaybackPreferences.hardwareDecodingEnabled ? .hardwareFirst : .softwareOnly
        let previewSession = ScrubPreviewSession(
            probe: ProbeConfiguration(maxProbeBytes: 512 * 1024, maxAnalyzeSeconds: 2.0),
            ioBufferSize: 65536,
            decodePolicy: decodePolicy
        )
        session = previewSession

        do {
            if resolved.url.usesSMBScheme || resolved.url.usesFTPScheme || resolved.url.usesSFTPScheme {
                guard let adapter = VPlayerByteSourceAdapter(url: resolved.url) else {
                    return
                }
                byteSourceAdapter = adapter
                try await previewSession.open(source: adapter)
            } else if resolved.url.isFileURL {
                try await previewSession.open(url: resolved.url)
            } else {
                let network = NetworkConfiguration(
                    headers: resolved.headers,
                    timeoutSeconds: 10,
                    persistentConnection: true,
                    isSeekable: true,
                    reconnect: .disabled,
                    allowsAdaptivePlaylists: PrefetchConfig.isPlaylist(resolved.url)
                )
                try await previewSession.open(url: resolved.url, network: network)
            }

            guard !isClosed, session === previewSession else {
                await previewSession.close()
                return
            }
            isReady = true
#if DEBUG
            VanmoLogger.player.info("[Debug][Player] event=previewLaneOpen mode=\(resolved.mode, privacy: .public) hw=\(previewSession.isHardwareDecodeActive, privacy: .public) url=\(resolved.url.safePlaybackLogDescription, privacy: .public)")
#endif
        } catch {
#if DEBUG
            VanmoLogger.player.error("[Debug][Player] event=previewLaneFail error=\(error.localizedDescription, privacy: .public)")
#endif
            if session === previewSession {
                resetSession()
            } else {
                await previewSession.close()
            }
        }
    }

    private func kickCapture() {
        guard captureTask == nil else { return }
        captureTask = Task { [weak self] in
            await self?.captureLoop()
        }
    }

    private func captureLoop() async {
        defer { captureTask = nil }
        while !isClosed, !Task.isCancelled {
            guard let started = latestTime else { return }
            try? await Task.sleep(for: .milliseconds(80))
            guard !isClosed, let time = latestTime else { return }
            if abs(time - started) > 1 {
                continue
            }
            latestTime = nil
            if let image = await trickplayImage(at: time) {
                publish(image, at: time, source: "trickplay")
                continue
            }
            await ensureSession()
            guard isReady, let image = await keyframeImage(at: time) else { continue }
            if let newer = latestTime, abs(newer - time) > 2 {
                continue
            }
            publish(image, at: time, source: "player")
        }
    }

    private func publish(_ image: UIImage, at time: TimeInterval, source: String) {
#if DEBUG
        VanmoLogger.player.info("[Debug][Player] event=previewLaneShow time=\(time, privacy: .public) source=\(source, privacy: .public)")
#endif
        onFrame?(image)
    }

    private func ensureSession() async {
        guard session == nil, let sourceURL else { return }
        await open(
            originalURL: sourceURL,
            headers: sourceHeaders,
            headerProvider: sourceHeaderProvider
        )
    }

    private func keyframeImage(at time: TimeInterval) async -> UIImage? {
        guard let session else { return nil }
#if DEBUG
        let startedAt = CFAbsoluteTimeGetCurrent()
        VanmoLogger.player.info("[Debug][Player] event=previewLaneSeekStart time=\(time, privacy: .public)")
#endif
        do {
            guard let cgImage = try await session.previewImage(at: max(0, time), maximumPixelSize: 240) else {
                return nil
            }
#if DEBUG
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1_000)
            VanmoLogger.player.info("[Debug][Player] event=previewLaneSeekEnd time=\(time, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) hw=\(session.isHardwareDecodeActive, privacy: .public)")
#endif
            return UIImage(cgImage: cgImage)
        } catch {
            return nil
        }
    }

    private static func resolve(
        originalURL: URL,
        headers: [String: String],
        headerProvider: (@Sendable () async -> [String: String])?,
        sharedProxyURL: URL?
    ) async -> (url: URL, headers: [String: String], token: String?, mode: String) {
        if let sharedProxyURL, PrefetchConfig.isProxyURL(sharedProxyURL) {
            return (sharedProxyURL, [:], nil, "shared")
        }
        if Self.usesDirectConnection(originalURL) {
            return (originalURL, headers, nil, "direct")
        }
        if let registration = await PrefetchProxy.shared.register(
            originalURL: originalURL,
            headerProvider: headerProvider
        ) {
            return (registration.url, [:], registration.token, "proxy")
        }
        return (originalURL, headers, nil, "direct")
    }

    private func trickplayImage(at time: TimeInterval) async -> UIImage? {
        guard let sourceURL else { return nil }
        if !trickplayResolved {
            trickplay = await EmbyTrickplayInfo.load(from: sourceURL)
            trickplayResolved = true
        }
        guard let trickplay else { return nil }
        let index = trickplay.index(at: time)
        if trickplaySheets[index.sheet] == nil {
            guard let sheet = await trickplay.downloadSheet(index.sheet) else { return nil }
            trickplaySheets[index.sheet] = sheet
        }
        guard let sheet = trickplaySheets[index.sheet],
              let tile = trickplay.crop(sheet, column: index.column, row: index.row) else {
            return nil
        }
        return UIImage(cgImage: tile)
    }

    private static func usesDirectConnection(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        return PrefetchConfig.isMediaServerPlaylist(url)
    }
}

private struct EmbyTrickplayInfo: Sendable {
    let interval: TimeInterval
    let tileWidth: Int
    let tileHeight: Int
    let imageBase: URL
    let apiKey: String?

    static func load(from streamURL: URL) async -> EmbyTrickplayInfo? {
        guard let item = itemLocation(from: streamURL) else { return nil }
        var items = item.base
        items.appendPathComponent("Items/\(item.id)")
        guard var components = URLComponents(url: items, resolvingAgainstBaseURL: false) else { return nil }
        var query = [URLQueryItem(name: "Fields", value: "Trickplay")]
        if let apiKey = item.apiKey {
            query.append(URLQueryItem(name: "api_key", value: apiKey))
        }
        components.queryItems = query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let trickplay = json["Trickplay"] as? [String: Any],
              let descriptor = bestDescriptor(in: trickplay) else {
            return nil
        }
        var base = item.base
        base.appendPathComponent("Videos/\(item.id)/Trickplay/\(descriptor.widthKey)")
        return EmbyTrickplayInfo(
            interval: descriptor.interval,
            tileWidth: descriptor.tileWidth,
            tileHeight: descriptor.tileHeight,
            imageBase: base,
            apiKey: item.apiKey
        )
    }

    func index(at time: TimeInterval) -> (sheet: Int, column: Int, row: Int) {
        let step = max(interval, 1)
        let perSheet = max(tileWidth * tileHeight, 1)
        let thumb = max(0, Int(time / step))
        let sheet = thumb / perSheet
        let position = thumb % perSheet
        return (sheet, position % tileWidth, position / tileWidth)
    }

    func crop(_ sheetImage: CGImage, column: Int, row: Int) -> CGImage? {
        let tileWidthPx = sheetImage.width / tileWidth
        let tileHeightPx = sheetImage.height / tileHeight
        guard tileWidthPx > 0, tileHeightPx > 0 else { return sheetImage }
        let rect = CGRect(
            x: column * tileWidthPx,
            y: row * tileHeightPx,
            width: tileWidthPx,
            height: tileHeightPx
        )
        return sheetImage.cropping(to: rect) ?? sheetImage
    }

    func downloadSheet(_ index: Int) async -> CGImage? {
        let fileURL = imageBase.appendingPathComponent("\(index).jpg")
        guard var components = URLComponents(url: fileURL, resolvingAgainstBaseURL: false) else { return nil }
        if let apiKey {
            components.queryItems = [URLQueryItem(name: "api_key", value: apiKey)]
        }
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let image = UIImage(data: data)?.cgImage else {
            return nil
        }
        return image
    }

    private static func itemLocation(from streamURL: URL) -> (base: URL, id: String, apiKey: String?)? {
        let parts = streamURL.path.split(separator: "/").map(String.init)
        guard let videos = parts.firstIndex(of: "Videos"), videos + 1 < parts.count else { return nil }
        let id = parts[videos + 1]
        let prefix = parts.prefix(videos).joined(separator: "/")
        var components = URLComponents()
        components.scheme = streamURL.scheme
        components.host = streamURL.host
        components.port = streamURL.port
        components.path = prefix.isEmpty ? "/" : "/" + prefix
        guard let base = components.url else { return nil }
        let apiKey = URLComponents(url: streamURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "api_key" }?
            .value
        return (base, id, apiKey)
    }

    private static func bestDescriptor(
        in trickplay: [String: Any]
    ) -> (widthKey: String, interval: TimeInterval, tileWidth: Int, tileHeight: Int)? {
        let parsed = trickplay.compactMap { key, value -> (String, TimeInterval, Int, Int, Int)? in
            guard let info = value as? [String: Any] else { return nil }
            let intervalMs = info["Interval"] as? Double ?? 10_000
            let tileWidth = info["TileWidth"] as? Int ?? 1
            let tileHeight = info["TileHeight"] as? Int ?? 1
            let width = Int(key) ?? (info["Width"] as? Int ?? 0)
            return (key, max(intervalMs / 1000, 1), max(tileWidth, 1), max(tileHeight, 1), width)
        }
        guard let best = parsed.max(by: { $0.4 < $1.4 }) else { return nil }
        return (best.0, best.1, best.2, best.3)
    }
}
