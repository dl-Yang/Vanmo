import Foundation
import VanmoCore
import VPlayer
import VPlayerConfig
import VPlayerTypes

struct VPlayerVideoThumbnailExtractor: VideoThumbnailExtracting, Sendable {
    func extractJPEG(from url: URL, maxPixelSize: Int, timeout: TimeInterval) async throws -> Data {
        if PlaybackURLResolver.isPlaceholder(url) {
            throw VideoThumbnailError.unsupportedURL
        }

        let started = Date()
        do {
            let playbackURL = url.isFileURL ? URL(fileURLWithPath: url.path, isDirectory: false) : url
            let image: ThumbnailImage

            if playbackURL.usesSMBScheme || playbackURL.usesFTPScheme || playbackURL.usesSFTPScheme {
                guard let source = VPlayerByteSourceAdapter(url: playbackURL) else {
                    throw VideoThumbnailError.unsupportedURL
                }
                defer { source.close() }
                image = try await VPlayer.extractThumbnail(
                    source: source,
                    time: 0,
                    maximumPixelSize: maxPixelSize,
                    timeout: max(timeout, 1)
                )
            } else {
                image = try await VPlayer.extractThumbnail(
                    url: playbackURL,
                    time: 0,
                    maximumPixelSize: maxPixelSize,
                    timeout: max(timeout, 1)
                )
            }

            logResult(url: url, started: started, error: nil)
            return image.jpegData
        } catch {
            let mapped = mappedError(error)
            logResult(url: url, started: started, error: mapped)
            throw mapped
        }
    }

    private func mappedError(_ error: Error) -> Error {
        if error is CancellationError {
            return VideoThumbnailError.cancelled
        }
        if let thumbError = error as? VideoThumbnailError {
            return thumbError
        }
        if let vError = error as? VPlayerError {
            switch vError {
            case .cancelled:
                return VideoThumbnailError.cancelled
            case .ioFailed(let code, _) where code == Int(ETIMEDOUT):
                return VideoThumbnailError.timedOut
            case .unsupportedFormat:
                return VideoThumbnailError.unsupportedURL
            default:
                return VideoThumbnailError.generationFailed
            }
        }
        return VideoThumbnailError.generationFailed
    }

    private func logResult(url: URL, started: Date, error: Error?) {
        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let leaf = LibraryScanDebugLog.leaf(url.lastPathComponent)
        if let error {
            LibraryScanDebugLog.thumbnail(
                "extractEngine file=\(leaf) engine=vplayer elapsedMs=\(elapsedMs) error=\(debugName(error))"
            )
        } else {
            LibraryScanDebugLog.thumbnail(
                "extractEngine file=\(leaf) engine=vplayer elapsedMs=\(elapsedMs)"
            )
        }
    }

    private func debugName(_ error: Error) -> String {
        if let error = error as? VideoThumbnailError {
            return error.debugName
        }
        return VideoThumbnailError.generationFailed.debugName
    }
}
