import AppKit
import CoreGraphics
import Foundation
import VanmoCore
import VPlayer
import VPlayerConfig
import VPlayerTypes

@MainActor
final class MacScrubPreviewLane {
    var onFrame: ((NSImage) -> Void)?

    private var session: ScrubPreviewSession?
    private var byteSourceAdapter: VPlayerByteSourceAdapter?
    private var openedURL: URL?
    private var latestTime: TimeInterval?
    private var captureTask: Task<Void, Never>?
    private var isReady = false
    private var isClosed = false
    private var sourceURL: URL?
    private var sourceHeaders: [String: String] = [:]

    func request(at time: TimeInterval, url: URL, headers: [String: String] = [:]) {
        isClosed = false
        if openedURL != url {
            resetSession()
        }
        latestTime = time
        sourceURL = url
        sourceHeaders = headers
        kickCapture()
    }

    func close() {
        isClosed = true
        latestTime = nil
        captureTask?.cancel()
        captureTask = nil
        resetSession()
        onFrame = nil
    }

    private func resetSession() {
        isReady = false
        openedURL = nil
        let existingSession = session
        session = nil
        let existingAdapter = byteSourceAdapter
        byteSourceAdapter = nil

        if existingSession != nil || existingAdapter != nil {
            Task {
                await existingSession?.close()
                existingAdapter?.close()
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
            await ensureSession()
            guard isReady, let session else { continue }
            guard let cgImage = try? await session.previewImage(at: max(0, time), maximumPixelSize: 320) else {
                continue
            }
            if let newer = latestTime, abs(newer - time) > 2 {
                continue
            }
            let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            onFrame?(image)
        }
    }

    private func ensureSession() async {
        guard session == nil, let url = sourceURL else { return }
        let decodePolicy: DecodePolicy = PlaybackPreferences.hardwareDecodingEnabled ? .hardwareFirst : .softwareOnly
        let previewSession = ScrubPreviewSession(
            probe: ProbeConfiguration(maxProbeBytes: 512 * 1024, maxAnalyzeSeconds: 2.0),
            ioBufferSize: 65536,
            decodePolicy: decodePolicy
        )
        session = previewSession
        openedURL = url

        do {
            if url.usesSMBScheme || url.usesFTPScheme || url.usesSFTPScheme {
                guard let adapter = VPlayerByteSourceAdapter(url: url) else { return }
                byteSourceAdapter = adapter
                try await previewSession.open(source: adapter)
            } else if url.isFileURL {
                try await previewSession.open(url: url)
            } else {
                let isLocalhostProxy = PrefetchConfig.isProxyURL(url)
                let extracted = StreamingRequestHeaders.extractUserAgent(from: sourceHeaders)
                let network = NetworkConfiguration(
                    headers: extracted.headers,
                    userAgent: extracted.userAgent,
                    timeoutSeconds: 10,
                    persistentConnection: !isLocalhostProxy,
                    isSeekable: true,
                    reconnect: isLocalhostProxy
                        ? ReconnectPolicy(isEnabled: true, maxRetries: 2, maxDelaySeconds: 1)
                        : .disabled,
                    allowsAdaptivePlaylists: PrefetchConfig.isPlaylist(url)
                )
                try await previewSession.open(url: url, network: network)
            }
            guard !isClosed, session === previewSession else {
                await previewSession.close()
                return
            }
            isReady = true
        } catch {
            if session === previewSession {
                resetSession()
            } else {
                await previewSession.close()
            }
        }
    }
}
