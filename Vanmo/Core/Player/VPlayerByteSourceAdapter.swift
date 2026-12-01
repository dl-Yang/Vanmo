import Foundation
import VanmoCore
import VPlayerTypes

/// 将 `VanmoCore.RemoteRandomAccessReader` 适配为 `VPlayerTypes.ByteSource`。
/// 供 `VPlayer.probe(source:)`、`VPlayer.extractThumbnail(source:)` 和 `ScrubPreviewSession.open(source:)` 使用。
final class VPlayerByteSourceAdapter: ByteSource, @unchecked Sendable {
    private let reader: RemoteRandomAccessReader

    init?(url: URL, headerProvider: (@Sendable () async -> [String: String])? = nil) {
        guard let reader = RemoteRandomAccessReader(url: url, headerProvider: headerProvider) else {
            return nil
        }
        self.reader = reader
    }

    var byteCount: Int64? { reader.totalSize }
    var isSeekable: Bool { true }

    func read(at offset: Int64, count: Int) throws -> Data {
        do {
            return try reader.read(at: offset, count: count)
        } catch let error as RemoteRandomAccessReader.ReaderError {
            switch error {
            case .cancelled:
                throw VPlayerError.cancelled
            case .unsupportedScheme:
                throw VPlayerError.unsupportedFormat("unsupported url scheme")
            case .ioFailed(let reason):
                throw VPlayerError.ioFailed(code: -1, reason: reason)
            }
        } catch {
            throw VPlayerError.ioFailed(code: -1, reason: error.localizedDescription)
        }
    }

    func interrupt() {
        reader.interrupt()
    }

    func close() {
        reader.close()
    }
}
