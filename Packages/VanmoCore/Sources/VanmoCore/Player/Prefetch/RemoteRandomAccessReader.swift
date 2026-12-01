import Foundation

/// 同步随机读桥接器：将 VanmoCore 内的异步 `PrefetchByteSource`（SMB/FTP/SFTP/HTTP）
/// 暴露为可中断、线程安全的同步随机读接口，供宿主层适配器封装为 `VPlayerTypes.ByteSource`。
/// 内部使用 256 KiB 对齐块缓存以减少媒体头探测与关键帧抽取时的往返次数。
public final class RemoteRandomAccessReader: @unchecked Sendable {
    public enum ReaderError: LocalizedError, Sendable {
        case cancelled
        case unsupportedScheme
        case ioFailed(String)

        public var errorDescription: String? {
            switch self {
            case .cancelled:
                return "读取已取消"
            case .unsupportedScheme:
                return "不支持的协议"
            case .ioFailed(let message):
                return message
            }
        }
    }

    private let source: any PrefetchByteSource
    private let blockSize: Int64 = Int64(PrefetchConfig.chunkSize)
    private let lock = NSLock()
    private let ioGate = DispatchSemaphore(value: 1)

    private var cachedTotalSize: Int64?
    private var sizeResolved = false
    private var cacheOffset: Int64 = -1
    private var cacheData = Data()
    private var isInterrupted = false
    private var isClosed = false
    private var inflightTasks: [UUID: Task<Void, Never>] = [:]
    private var inflightSemaphores: [UUID: DispatchSemaphore] = [:]

    public static func supports(url: URL) -> Bool {
        if url.usesSMBScheme || url.usesFTPScheme || url.usesSFTPScheme {
            return true
        }
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "http" || scheme == "https"
    }

    public convenience init?(url: URL, headerProvider: (@Sendable () async -> [String: String])? = nil) {
        let source: any PrefetchByteSource
        if url.usesSMBScheme {
            source = SMBPrefetchByteSource(url: url)
        } else if url.usesFTPScheme {
            source = FTPPrefetchByteSource(url: url)
        } else if url.usesSFTPScheme {
            source = SFTPPrefetchByteSource(url: url)
        } else {
            let scheme = url.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" else { return nil }
            source = HTTPPrefetchByteSource(url: url, headerProvider: headerProvider)
        }
        self.init(source: source)
    }

    init(source: any PrefetchByteSource) {
        self.source = source
    }

    deinit {
        close()
    }

    public var totalSize: Int64? {
        lock.lock()
        if sizeResolved {
            let size = cachedTotalSize
            lock.unlock()
            return size
        }
        let closed = isClosed || isInterrupted
        lock.unlock()
        guard !closed else { return nil }

        let size = try? awaitSync {
            try await self.source.probeTotalSize()
        }
        lock.lock()
        if let size, size >= 0 {
            cachedTotalSize = size
        }
        sizeResolved = true
        let resolved = cachedTotalSize
        lock.unlock()
        return resolved
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count > 0 else { return Data() }
        try checkActive()

        if let hit = cachedSlice(at: offset, count: count) {
            return hit
        }

        if let total = totalSize, offset >= total {
            return Data()
        }

        ioGate.wait()
        defer { ioGate.signal() }
        try checkActive()

        if let hit = cachedSlice(at: offset, count: count) {
            return hit
        }

        let alignedStart = (offset / blockSize) * blockSize
        let requestedEnd = offset + Int64(count) - 1
        var fetchEnd = max(alignedStart + blockSize - 1, requestedEnd)
        if let total = cachedTotalSizeSnapshot(), total > 0 {
            if offset >= total {
                return Data()
            }
            fetchEnd = min(fetchEnd, total - 1)
        }
        guard alignedStart <= fetchEnd else { return Data() }

        let fetched = try awaitSync {
            try await self.source.data(forInclusiveRange: alignedStart...fetchEnd)
        }
        try checkActive()

        if fetched.isEmpty {
            return Data()
        }

        lock.lock()
        cacheOffset = alignedStart
        cacheData = fetched
        lock.unlock()

        let relativeStart = Int(offset - alignedStart)
        guard relativeStart >= 0, relativeStart < fetched.count else {
            return Data()
        }
        let available = min(count, fetched.count - relativeStart)
        return fetched.subdata(in: relativeStart..<(relativeStart + available))
    }

    public func interrupt() {
        lock.lock()
        isInterrupted = true
        let tasks = Array(inflightTasks.values)
        let semaphores = Array(inflightSemaphores.values)
        lock.unlock()

        tasks.forEach { $0.cancel() }
        semaphores.forEach { $0.signal() }
    }

    public func close() {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        isClosed = true
        isInterrupted = true
        let tasks = Array(inflightTasks.values)
        let semaphores = Array(inflightSemaphores.values)
        cacheOffset = -1
        cacheData = Data()
        lock.unlock()

        tasks.forEach { $0.cancel() }
        semaphores.forEach { $0.signal() }

        let source = self.source
        Task.detached(priority: .utility) {
            await source.close()
        }
    }

    // MARK: - Helpers

    private func cachedTotalSizeSnapshot() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return cachedTotalSize
    }

    private func cachedSlice(at offset: Int64, count: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard cacheOffset >= 0, !cacheData.isEmpty else { return nil }
        let cacheEnd = cacheOffset + Int64(cacheData.count)
        guard offset >= cacheOffset, offset < cacheEnd else { return nil }
        let start = Int(offset - cacheOffset)
        let available = min(count, cacheData.count - start)
        guard available > 0 else { return nil }
        return cacheData.subdata(in: start..<(start + available))
    }

    private func checkActive() throws {
        lock.lock()
        let aborted = isInterrupted || isClosed
        lock.unlock()
        if aborted {
            throw ReaderError.cancelled
        }
    }

    private func awaitSync<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let id = UUID()
        let semaphore = DispatchSemaphore(value: 0)
        let box = SyncResultBox<T>()

        let task = Task.detached(priority: .userInitiated) {
            do {
                let value = try await operation()
                box.set(.success(value))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }

        lock.lock()
        if isInterrupted || isClosed {
            lock.unlock()
            task.cancel()
            throw ReaderError.cancelled
        }
        inflightTasks[id] = task
        inflightSemaphores[id] = semaphore
        lock.unlock()

        semaphore.wait()

        lock.lock()
        inflightTasks.removeValue(forKey: id)
        inflightSemaphores.removeValue(forKey: id)
        let aborted = isInterrupted || isClosed
        lock.unlock()

        if aborted {
            task.cancel()
            throw ReaderError.cancelled
        }

        guard let result = box.get() else {
            throw ReaderError.cancelled
        }
        do {
            return try result.get()
        } catch is CancellationError {
            throw ReaderError.cancelled
        } catch {
            throw ReaderError.ioFailed(error.localizedDescription)
        }
    }
}

private final class SyncResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Value, Error>?

    func set(_ result: Result<Value, Error>) {
        lock.lock()
        if value == nil { value = result }
        lock.unlock()
    }

    func get() -> Result<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
