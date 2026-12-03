import Foundation

/// 单个远程资源的预缓存会话。
public final class PrefetchSession: @unchecked Sendable {
    public let token: String

    private let cache: RangeCache
    private let source: any PrefetchByteSource
    private let chunkSize: Int
    private let cleanupDrainTimeout: Duration

    private enum Lifecycle {
        case open
        case closing
        case closed
    }

    private struct ProbeRecord {
        let identity: UInt64
        let generation: UInt64
        let task: Task<Int64, Error>
    }

    private struct DownloadRecord {
        let identity: UInt64
        let generation: UInt64
        let chunkEnd: Int64
        var consumers: Set<UInt64>
        let task: Task<Data, Error>
    }

    private static let aheadConsumerID: UInt64 = 0
    private static let streamTrackingThreshold: Int64 = 256 * 1024
    private static let longStreamMinimumRequestBytes: Int64 = 1_048_576

    private enum CleanupAction {
        case alreadyClosed
        case waitForClose
        case perform(
            activeTasks: [Task<Void, Never>],
            downloadTasks: [Task<Data, Error>],
            probeTask: Task<Int64, Error>?,
            aheadTask: Task<Void, Never>?
        )
    }

    private let stateLock = NSLock()
    private var lifecycle = Lifecycle.open
    private var workGeneration: UInt64 = 0
    private var nextIdentity: UInt64 = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var totalSize: Int64?
    private var probeRecord: ProbeRecord?
    private var storedProbeIdentity: (identity: UInt64, generation: UInt64)?

    /// 同一 chunk 的下载共享同一个 Task，避免不同 GET 触发的多个 bodyStream 重复回源。
    /// 任一 task 完成后从 map 移除；移除时机使用 lock 同步保证可见性。
    private var inflight: [Int64: DownloadRecord] = [:]

    /// 当前活跃的 bodyStream。播放和预览可以同时读，连接结束才取消对应那一路。
    /// 超过上限时取消最旧的一路，避免已经没人读的连接继续占带宽。
    private var activeBodyTaskID: UInt64 = 0
    private var activeBodyTasks: [UInt64: Task<Void, Never>] = [:]
    private var activeBodyOrder: [UInt64] = []
    private let maxConcurrentBodies = 8
    private var aheadTask: Task<Void, Never>?
    /// 已经为哪个字节位置补过向前回看，避免每次循环都再下一次。
    private var lookbehindFilledAround: Int64 = -1
    private var requestedFraction: Double = 0
    private var requestedDuration: TimeInterval = 0
    private var previousRequestedFraction: Double?
    private var activeStreamCursorOffset: Int64?
    private var activeStreamBodyID: UInt64?
    private var lastPlayheadObservedStreamBodyID: UInt64?
    private var minimumTrackableBodyID: UInt64 = 1
    private var hasAlignedLookbehindToActiveStream = false
    private var nextBatchTag: UInt64 = 0

#if DEBUG
    private var performanceWindowStartedAt = CFAbsoluteTimeGetCurrent()
    private var performanceResponses = 0
    private var performanceBytes: Int64 = 0
    private var performanceElapsedMs = 0
    private var performanceCacheHits = 0
    private var performanceFetches = 0
#endif

    public convenience init(
        token: String,
        originalURL: URL,
        headerProvider: (() async -> [String: String])? = nil
    ) throws {
        let source: any PrefetchByteSource
        if originalURL.usesSMBScheme {
            source = SMBPrefetchByteSource(url: originalURL)
        } else if originalURL.usesFTPScheme {
            source = FTPPrefetchByteSource(url: originalURL)
        } else if originalURL.usesSFTPScheme {
            source = SFTPPrefetchByteSource(url: originalURL)
        } else {
            source = HTTPPrefetchByteSource(url: originalURL, headerProvider: headerProvider)
        }
        try self.init(token: token, source: source)
    }

    init(
        token: String,
        source: any PrefetchByteSource,
        cleanupDrainTimeout: Duration = PrefetchConfig.cleanupDrainTimeout
    ) throws {
        self.token = token
        self.cache = try RangeCache(sessionId: token)
        self.source = source
        self.chunkSize = PrefetchConfig.chunkSize
        self.cleanupDrainTimeout = cleanupDrainTimeout
    }

    public func cleanup() async {
        let activeTasks: [Task<Void, Never>]
        let downloadTasks: [Task<Data, Error>]
        let probeTask: Task<Int64, Error>?
        let aheadTask: Task<Void, Never>?
        switch beginCleanup() {
        case .alreadyClosed:
            return
        case .waitForClose:
            await waitUntilClosed()
            return
        case .perform(let active, let downloads, let probe, let ahead):
            activeTasks = active
            downloadTasks = downloads
            probeTask = probe
            aheadTask = ahead
        }

        activeTasks.forEach { $0.cancel() }
        downloadTasks.forEach { $0.cancel() }
        probeTask?.cancel()
        aheadTask?.cancel()

        let source = source
        let drained = await Self.runBounded(timeout: cleanupDrainTimeout) {
            await source.close()
            for task in activeTasks {
                await task.value
            }
            for task in downloadTasks {
                _ = try? await task.value
            }
            _ = try? await probeTask?.value
            await aheadTask?.value
        }
        if !drained {
            let token = token
            VanmoLogger.prefetch.error("[Prefetch] cleanup drain timed out token=\(token.prefix(8), privacy: .public); source close continues in background")
        }
        cache.removeAll()
        finishCleanup()
    }

    /// 串行片源的 close 或读取可能不响应取消。超时后照常收尾，
    /// 关闭中的生命周期会拒绝迟到的缓存写入。
    private static func runBounded(
        timeout: Duration,
        _ work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let race = BoundedWaitRace()
        return await withCheckedContinuation { continuation in
            race.install(continuation)
            Task {
                await work()
                race.finish(true)
            }
            race.installTimer(Task {
                try? await Task.sleep(for: timeout)
                race.finish(false)
            })
        }
    }

    private func beginCleanup() -> CleanupAction {
        stateLock.lock()
        switch lifecycle {
        case .closed:
            stateLock.unlock()
            return .alreadyClosed
        case .closing:
            stateLock.unlock()
            return .waitForClose
        case .open:
            lifecycle = .closing
            workGeneration &+= 1
        }

        let activeTasks = Array(activeBodyTasks.values)
        activeBodyTasks.removeAll()
        activeBodyOrder.removeAll()
        let ahead = aheadTask
        aheadTask = nil
        let downloadTasks = inflight.values.map(\.task)
        inflight.removeAll()
        let probeTask = probeRecord?.task
        probeRecord = nil
        storedProbeIdentity = nil
        totalSize = nil
        previousRequestedFraction = nil
        activeStreamCursorOffset = nil
        activeStreamBodyID = nil
        lastPlayheadObservedStreamBodyID = nil
        minimumTrackableBodyID = 1
        hasAlignedLookbehindToActiveStream = false
        stateLock.unlock()
        return .perform(
            activeTasks: activeTasks,
            downloadTasks: downloadTasks,
            probeTask: probeTask,
            aheadTask: ahead
        )
    }

    private func finishCleanup() {
        stateLock.lock()
        lifecycle = .closed
        let waiters = closeWaiters
        closeWaiters.removeAll()
        stateLock.unlock()
        waiters.forEach { $0.resume() }
    }

    private func waitUntilClosed() async {
        await withCheckedContinuation { continuation in
            stateLock.lock()
            if lifecycle == .closed {
                stateLock.unlock()
                continuation.resume()
            } else {
                closeWaiters.append(continuation)
                stateLock.unlock()
            }
        }
    }

    private func cachedTotalSize() -> Int64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return totalSize
    }

    private enum ProbeState {
        case cached(Int64)
        case pending(ProbeRecord)
    }

    private func currentProbeState() throws -> ProbeState {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard lifecycle == .open else {
            throw CancellationError()
        }
        if let totalSize {
            return .cached(totalSize)
        }
        if let probeRecord {
            return .pending(probeRecord)
        }
        let source = self.source
        let task = Task {
            try await source.probeTotalSize()
        }
        nextIdentity &+= 1
        let record = ProbeRecord(
            identity: nextIdentity,
            generation: workGeneration,
            task: task
        )
        probeRecord = record
        return .pending(record)
    }

    private func storeProbeResult(_ size: Int64, record: ProbeRecord) throws {
        stateLock.lock()
        guard lifecycle == .open, workGeneration == record.generation else {
            stateLock.unlock()
            throw CancellationError()
        }
        if probeRecord?.identity == record.identity,
           probeRecord?.generation == record.generation {
            totalSize = size
            storedProbeIdentity = (record.identity, record.generation)
            probeRecord = nil
        } else if storedProbeIdentity?.identity != record.identity
                    || storedProbeIdentity?.generation != record.generation {
            stateLock.unlock()
            throw CancellationError()
        }
        stateLock.unlock()
    }

    private func clearProbeTask(record: ProbeRecord) {
        stateLock.lock()
        if probeRecord?.identity == record.identity,
           probeRecord?.generation == record.generation {
            probeRecord = nil
        }
        stateLock.unlock()
    }

    private func loadTotalSize() async throws -> Int64 {
        let record: ProbeRecord
        switch try currentProbeState() {
        case .cached(let size):
            return size
        case .pending(let pending):
            record = pending
        }

        do {
            let size = try await record.task.value
            try storeProbeResult(size, record: record)
            return size
        } catch {
            clearProbeTask(record: record)
            throw error
        }
    }

    /// 复用或创建 chunk 的下载 Task。多个 bodyStream pipeline 可共享同一 Task，避免重复回源。
    /// 通过 `consumers` 引用计数追踪订阅者：只有当最后一个订阅者退出时才取消未完成的下载。
    private func sharedDownload(
        chunkStart: Int64,
        chunkEnd: Int64,
        consumerID: UInt64
    ) throws -> Task<Data, Error> {
        stateLock.lock()
        guard lifecycle == .open else {
            stateLock.unlock()
            throw CancellationError()
        }
        let task = sharedDownloadLocked(
            chunkStart: chunkStart,
            chunkEnd: chunkEnd,
            consumerID: consumerID
        )
        stateLock.unlock()
        return task
    }

    private func sharedDownloadLocked(
        chunkStart: Int64,
        chunkEnd: Int64,
        consumerID: UInt64
    ) -> Task<Data, Error> {
        if var existing = inflight[chunkStart], existing.chunkEnd >= chunkEnd {
            existing.consumers.insert(consumerID)
            inflight[chunkStart] = existing
            return existing.task
        }
        let byteRange = chunkStart..<(chunkEnd + 1)
        if cache.hasEntire(range: byteRange),
           let hit = cache.readEntire(range: byteRange) {
            return Task<Data, Error> { hit }
        }
        if let shorterInflight = inflight[chunkStart] {
            // 极少数情况：已有更短的在途块（chunkEnd < 请求），不覆盖原 record，独立补拉完整区间写入缓存。
            let source = self.source
            let generation = workGeneration
            return Task<Data, Error>.detached(priority: .userInitiated) { [weak self] in
                _ = try? await shorterInflight.task.value
                try Task.checkCancellation()
                try await FetchLimiter.shared.acquire()
                let data: Data
                do {
                    try Task.checkCancellation()
                    data = try await source.data(forInclusiveRange: chunkStart...chunkEnd)
                } catch {
                    await FetchLimiter.shared.release()
                    throw error
                }
                await FetchLimiter.shared.release()
                if let self {
                    self.writeFullRangeIfOpen(data, chunkStart: chunkStart, generation: generation)
                }
                return data
            }
        }
        nextIdentity &+= 1
        let identity = nextIdentity
        let generation = workGeneration
        let task = Task<Data, Error>.detached(priority: .userInitiated) { [weak self] in
            guard let self else { throw CancellationError() }
            try await FetchLimiter.shared.acquire()
            let data: Data
            do {
                try Task.checkCancellation()
                data = try await self.source.data(forInclusiveRange: chunkStart...chunkEnd)
            } catch {
                await FetchLimiter.shared.release()
                self.clearDownload(
                    chunkStart: chunkStart,
                    identity: identity,
                    generation: generation
                )
                throw error
            }
            await FetchLimiter.shared.release()
            try self.completeDownload(
                data,
                chunkStart: chunkStart,
                identity: identity,
                generation: generation
            )
            return data
        }
        inflight[chunkStart] = DownloadRecord(
            identity: identity,
            generation: generation,
            chunkEnd: chunkEnd,
            consumers: [consumerID],
            task: task
        )
        return task
    }

    private func writeFullRangeIfOpen(_ data: Data, chunkStart: Int64, generation: UInt64) {
        stateLock.lock()
        guard lifecycle == .open, workGeneration == generation else {
            stateLock.unlock()
            return
        }
        cache.write(globalOffset: chunkStart, data: data)
        stateLock.unlock()
    }

    /// 原子地在同一个 `stateLock` 临界区内规划并登记下一次前向填充请求（单块或最多 `maxChunks` 个连续未缓存且未在途整块）。
    private func enqueueNextForwardRequest(
        from startCursor: Int64,
        through end: Int64,
        totalSize: Int64,
        maxChunks: Int,
        allowCoalescing: Bool,
        consumerID: UInt64
    ) throws -> (nextCursor: Int64, tasks: [(Int64, Task<Data, Error>)]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard lifecycle == .open else {
            throw CancellationError()
        }

        var cursor = startCursor
        while cursor <= end {
            let chunkStart = cursor
            let chunkEnd = min(totalSize - 1, chunkStart + Int64(chunkSize) - 1)
            if cache.hasEntire(range: chunkStart..<(chunkEnd + 1)) {
                cursor = chunkEnd + 1
                continue
            }

            if !allowCoalescing || inflight[chunkStart] != nil {
                let task = sharedDownloadLocked(
                    chunkStart: chunkStart,
                    chunkEnd: chunkEnd,
                    consumerID: consumerID
                )
                return (chunkEnd + 1, [(chunkStart, task)])
            }

            var batchChunks: [(Int64, Int64)] = [(chunkStart, chunkEnd)]
            var scanCursor = chunkEnd + 1
            while batchChunks.count < maxChunks, scanCursor <= end {
                let nextStart = scanCursor
                let nextEnd = min(totalSize - 1, nextStart + Int64(chunkSize) - 1)
                if inflight[nextStart] != nil || cache.hasEntire(range: nextStart..<(nextEnd + 1)) {
                    break
                }
                batchChunks.append((nextStart, nextEnd))
                scanCursor = nextEnd + 1
            }

            if batchChunks.count == 1 {
                let task = sharedDownloadLocked(
                    chunkStart: chunkStart,
                    chunkEnd: chunkEnd,
                    consumerID: consumerID
                )
                return (scanCursor, [(chunkStart, task)])
            }

            let batchStart = batchChunks.first!.0
            let batchEnd = batchChunks.last!.1
            let source = self.source
            let batchTask = Task<Data, Error>.detached(priority: .userInitiated) {
                try await FetchLimiter.shared.acquire()
                do {
                    try Task.checkCancellation()
                    let data = try await source.data(forInclusiveRange: batchStart...batchEnd)
                    await FetchLimiter.shared.release()
                    return data
                } catch {
                    await FetchLimiter.shared.release()
                    throw error
                }
            }
            let batchState = BatchFetchState(childCount: batchChunks.count, task: batchTask)
            let expectedBatchCount = Int(batchEnd - batchStart + 1)
            let generation = workGeneration
            var results: [(Int64, Task<Data, Error>)] = []
            results.reserveCapacity(batchChunks.count)

            for (localIndex, (cStart, cEnd)) in batchChunks.enumerated() {
                nextIdentity &+= 1
                let identity = nextIdentity
                let sliceOffset = Int(cStart - batchStart)
                let sliceCount = Int(cEnd - cStart + 1)
                let chunkTask = Task<Data, Error>.detached(priority: .userInitiated) { [weak self] in
                    guard let self else {
                        batchState.releaseChild(at: localIndex)
                        throw CancellationError()
                    }
                    do {
                        let batchData = try await withTaskCancellationHandler {
                            try await batchState.value()
                        } onCancel: {
                            batchState.releaseChild(at: localIndex)
                        }
                        try Task.checkCancellation()
                        guard batchData.count == expectedBatchCount,
                              sliceOffset + sliceCount <= batchData.count else {
                            throw PrefetchError.badResponse
                        }
                        let slice = Data(batchData[sliceOffset..<(sliceOffset + sliceCount)])
                        try self.completeDownload(
                            slice,
                            chunkStart: cStart,
                            identity: identity,
                            generation: generation
                        )
                        batchState.releaseChild(at: localIndex)
                        return slice
                    } catch {
                        batchState.releaseChild(at: localIndex)
                        self.clearDownload(
                            chunkStart: cStart,
                            identity: identity,
                            generation: generation
                        )
                        throw error
                    }
                }
                inflight[cStart] = DownloadRecord(
                    identity: identity,
                    generation: generation,
                    chunkEnd: cEnd,
                    consumers: [consumerID],
                    task: chunkTask
                )
                results.append((cStart, chunkTask))
            }

            return (scanCursor, results)
        }

        return (cursor, [])
    }

    private func releaseDownloadConsumer(chunkStart: Int64, consumerID: UInt64) {
        stateLock.lock()
        guard var record = inflight[chunkStart] else {
            stateLock.unlock()
            return
        }
        record.consumers.remove(consumerID)
        if record.consumers.isEmpty {
            inflight[chunkStart] = nil
            stateLock.unlock()
            record.task.cancel()
        } else {
            inflight[chunkStart] = record
            stateLock.unlock()
        }
    }

    private func releaseAllDownloadConsumersLocked(for consumerID: UInt64) -> [Task<Data, Error>] {
        var tasksToCancel: [Task<Data, Error>] = []
        var emptyKeys: [Int64] = []
        for (key, var record) in inflight {
            if record.consumers.remove(consumerID) != nil {
                if record.consumers.isEmpty {
                    emptyKeys.append(key)
                    tasksToCancel.append(record.task)
                } else {
                    inflight[key] = record
                }
            }
        }
        for key in emptyKeys {
            inflight.removeValue(forKey: key)
        }
        return tasksToCancel
    }

    private func completeDownload(
        _ data: Data,
        chunkStart: Int64,
        identity: UInt64,
        generation: UInt64
    ) throws {
        stateLock.lock()
        guard lifecycle == .open,
              workGeneration == generation,
              inflight[chunkStart]?.identity == identity,
              inflight[chunkStart]?.generation == generation else {
            stateLock.unlock()
            throw CancellationError()
        }
        cache.write(globalOffset: chunkStart, data: data)
        inflight[chunkStart] = nil
        stateLock.unlock()
    }

    private func clearDownload(
        chunkStart: Int64,
        identity: UInt64,
        generation: UInt64
    ) {
        stateLock.lock()
        if inflight[chunkStart]?.identity == identity,
           inflight[chunkStart]?.generation == generation {
            inflight[chunkStart] = nil
        }
        stateLock.unlock()
    }

    /// 生成响应头与正文流；正文为请求的 Range（含端点）。
    public func makeResponse(rangeHeader: String?) async throws -> (Data, AsyncThrowingStream<Data, Error>) {
        do {
            _ = try await loadTotalSize()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Closed ranges can still be served when the source cannot report a total size.
        }

        let inclusive = try await resolveRange(rangeHeader: rangeHeader)
        let totalForHeader = cachedTotalSize()
        let span = inclusive.upperBound - inclusive.lowerBound + 1
        guard span > 0, span <= Int64(Int.max) else {
            throw PrefetchError.badRequest
        }
        let byteCount = Int(span)
        let header = HTTPProtocolHandler.build206(
            contentLength: byteCount,
            rangeStart: inclusive.lowerBound,
            rangeEnd: inclusive.upperBound,
            totalSize: totalForHeader
        )

        let stream = try bodyStream(inclusive: inclusive)
        return (header, stream)
    }

    // MARK: - Range

    private func resolveRange(rangeHeader: String?) async throws -> ClosedRange<Int64> {
        if let rh = rangeHeader, !rh.isEmpty, let spec = HTTPProtocolHandler.parseRangeHeader(rh) {
            switch spec {
            case .closed(let r):
                let size: Int64?
                if let cached = cachedTotalSize() {
                    size = cached
                } else {
                    size = try? await loadTotalSize()
                }
                if let sz = size {
                    let low = max(0, r.lowerBound)
                    let high = min(sz - 1, r.upperBound)
                    guard low <= high else { throw PrefetchError.badRequest }
                    return low...high
                }
                return r

            case .from(let start):
                let sz = try await loadTotalSize()
                guard sz > 0 else { throw PrefetchError.unknownSize }
                let low = max(0, start)
                guard low <= sz - 1 else { throw PrefetchError.badRequest }
                return low...(sz - 1)

            case .lastN(let n):
                let sz = try await loadTotalSize()
                guard sz > 0 else { throw PrefetchError.unknownSize }
                let start = max(0, sz - n)
                return start...(sz - 1)
            }
        }

        let sz = try await loadTotalSize()
        guard sz > 0 else { throw PrefetchError.unknownSize }
        return 0...(sz - 1)
    }

    // MARK: - Body stream

    private func bodyStream(
        inclusive: ClosedRange<Int64>
    ) throws -> AsyncThrowingStream<Data, Error> {
        let pair = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1)
        )

        stateLock.lock()
        guard lifecycle == .open else {
            stateLock.unlock()
            pair.continuation.finish(throwing: CancellationError())
            throw CancellationError()
        }

        // 注册新 body 必须和 lifecycle 检查处在同一临界区，cleanup 才不可能
        // 在两者之间截获空集合后让一个新 producer 逃逸。
        activeBodyTaskID &+= 1
        let myID = activeBodyTaskID
        var evictedBodyTasks: [Task<Void, Never>] = []
        var evictedDownloadTasks: [Task<Data, Error>] = []
        while activeBodyOrder.count >= maxConcurrentBodies, let oldest = activeBodyOrder.first {
            activeBodyOrder.removeFirst()
            if let evicted = activeBodyTasks.removeValue(forKey: oldest) {
                evictedBodyTasks.append(evicted)
            }
            evictedDownloadTasks.append(contentsOf: releaseAllDownloadConsumersLocked(for: oldest))
        }
        let task = Task { [weak self] in
            guard let self else {
                pair.continuation.finish(throwing: CancellationError())
                return
            }
            await self.produceBody(
                inclusive: inclusive,
                continuation: pair.continuation,
                bodyTaskID: myID
            )
        }
        activeBodyTasks[myID] = task
        activeBodyOrder.append(myID)
        stateLock.unlock()

        evictedBodyTasks.forEach { $0.cancel() }
        evictedDownloadTasks.forEach { $0.cancel() }

        pair.continuation.onTermination = { [weak self] _ in
            self?.cancelBodyTask(identity: myID)
        }
        return pair.stream
    }

    private func produceBody(
        inclusive: ClosedRange<Int64>,
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        bodyTaskID: UInt64
    ) async {
        let pipelineDepth = max(1, source.pipelineDepth)
        // HTTP 16 路并发采用渐进式启动窗口（2 -> 4 -> 8 -> 16），
        // 避免 FFmpeg 开流探测跳读时每个短连接一口气抢占 16 个槽位制造幽灵回源风暴。
        var effectiveDepth = pipelineDepth <= 2 ? pipelineDepth : 2
        var pipeline: [(Int64, Int64, Task<Data, Error>, Bool)] = []
#if DEBUG
        let performanceStartedAt = CFAbsoluteTimeGetCurrent()
        var responseCacheHits = 0
        var responseFetches = 0
#endif

        defer {
            removeBodyTask(identity: bodyTaskID)
        }

        func cancelPending() {
            for (chunkStart, _, _, tracked) in pipeline where tracked {
                releaseDownloadConsumer(chunkStart: chunkStart, consumerID: bodyTaskID)
            }
            pipeline.removeAll()
        }

        do {
            let last = inclusive.upperBound
            let isLongStream = (last - inclusive.lowerBound + 1) >= Self.longStreamMinimumRequestBytes
            var deliveredBytes: Int64 = 0
            var yieldCursor = inclusive.lowerBound
            let firstChunkIdx = cache.chunkIndex(forGlobalOffset: inclusive.lowerBound)
            var enqueueCursor = Int64(firstChunkIdx) * Int64(chunkSize)

            func enqueueNext() throws {
                while pipeline.count < effectiveDepth && enqueueCursor <= last {
                    let chunkStart = enqueueCursor
                    let chunkEnd = min(last, chunkStart + Int64(chunkSize) - 1)
                    let byteRange = chunkStart..<(chunkEnd + 1)

                    if cache.hasEntire(range: byteRange),
                       let hit = cache.readEntire(range: byteRange) {
                        let cachedTask = Task<Data, Error> { hit }
                        pipeline.append((chunkStart, chunkEnd, cachedTask, false))
#if DEBUG
                        responseCacheHits += 1
#endif
                    } else {
                        let fetchTask = try sharedDownload(
                            chunkStart: chunkStart,
                            chunkEnd: chunkEnd,
                            consumerID: bodyTaskID
                        )
                        pipeline.append((chunkStart, chunkEnd, fetchTask, true))
#if DEBUG
                        responseFetches += 1
#endif
                    }
                    enqueueCursor = chunkEnd + 1
                }
            }

            while yieldCursor <= last {
                try Task.checkCancellation()
                try enqueueNext()
                guard !pipeline.isEmpty else { break }
                let (chunkStart, chunkEnd, task, tracked) = pipeline.removeFirst()
                let data: Data
                do {
                    data = try await withTaskCancellationHandler {
                        try await task.value
                    } onCancel: { [weak self] in
                        if tracked {
                            self?.releaseDownloadConsumer(chunkStart: chunkStart, consumerID: bodyTaskID)
                        }
                    }
                } catch {
                    if tracked {
                        releaseDownloadConsumer(chunkStart: chunkStart, consumerID: bodyTaskID)
                    }
                    throw error
                }
                if tracked {
                    releaseDownloadConsumer(chunkStart: chunkStart, consumerID: bodyTaskID)
                }
                try Task.checkCancellation()

                let sliceLow = max(yieldCursor, chunkStart)
                let sliceHigh = min(last, chunkEnd)
                let dataStart = Int(sliceLow - chunkStart)
                let dataEnd = Int(sliceHigh - chunkStart) + 1
                guard dataEnd > dataStart, dataEnd <= data.count else {
                    throw PrefetchError.badResponse
                }
                let slice = data.subdata(in: dataStart..<dataEnd)
                try await yieldWithBackpressure(slice, continuation: continuation)
                yieldCursor = sliceHigh + 1
                if isLongStream {
                    deliveredBytes += Int64(slice.count)
                    if deliveredBytes >= Self.streamTrackingThreshold {
                        updateActiveStreamCursor(offset: yieldCursor, bodyTaskID: bodyTaskID)
                    }
                }
                if effectiveDepth < pipelineDepth {
                    effectiveDepth = min(pipelineDepth, effectiveDepth * 2)
                }
            }

            continuation.finish()
#if DEBUG
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - performanceStartedAt) * 1_000)
            recordPerformance(
                elapsedMs: elapsedMs,
                byteCount: inclusive.upperBound - inclusive.lowerBound + 1,
                pipelineDepth: pipelineDepth,
                cacheHits: responseCacheHits,
                fetches: responseFetches
            )
#endif
        } catch is CancellationError {
            cancelPending()
            continuation.finish()
        } catch {
            VanmoLogger.prefetch.error(
                "[Prefetch] bodyStream task threw: \(String(describing: error))"
            )
            cancelPending()
            continuation.finish(throwing: error)
        }
    }

    private func yieldWithBackpressure(
        _ data: Data,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) async throws {
        while true {
            try Task.checkCancellation()
            switch continuation.yield(data) {
            case .enqueued:
                return
            case .dropped:
                try await Task.sleep(for: .milliseconds(10))
            case .terminated:
                throw CancellationError()
            @unknown default:
                throw CancellationError()
            }
        }
    }

    private func removeBodyTask(identity: UInt64) {
        stateLock.lock()
        activeBodyTasks[identity] = nil
        activeBodyOrder.removeAll { $0 == identity }
        if activeStreamBodyID == identity {
            activeStreamBodyID = nil
        }
        stateLock.unlock()
    }

    private func updateActiveStreamCursor(offset: Int64, bodyTaskID: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard lifecycle == .open,
              activeBodyTasks[bodyTaskID] != nil,
              bodyTaskID >= minimumTrackableBodyID else { return }
        if activeStreamBodyID == nil || activeStreamBodyID == bodyTaskID || bodyTaskID > (activeStreamBodyID ?? 0) {
            activeStreamBodyID = bodyTaskID
            activeStreamCursorOffset = offset
        }
    }

    /// 记录播放点并开始向后填充。`fraction` 是当前时间占时长的比例。
    public func notePlayhead(fraction: Double, duration: TimeInterval) {
        stateLock.lock()
        guard lifecycle == .open, duration > 0 else {
            stateLock.unlock()
            return
        }
        let clampedFraction = min(max(fraction, 0), 1)
        let isSignificantJump: Bool
        let isSmallRewindWithoutActiveStream: Bool
        if let previous = previousRequestedFraction {
            let deltaSeconds = abs(clampedFraction - previous) * duration
            isSignificantJump = deltaSeconds > 5
            isSmallRewindWithoutActiveStream = activeStreamBodyID == nil
                && ((clampedFraction < previous && (previous - clampedFraction) * duration > 0.5)
                    || deltaSeconds > 2)
        } else {
            isSignificantJump = false
            isSmallRewindWithoutActiveStream = false
        }
        previousRequestedFraction = clampedFraction
        requestedFraction = clampedFraction
        requestedDuration = duration
        if isSignificantJump {
            let switchedToNewerStream: Bool
            if let activeID = activeStreamBodyID {
                switchedToNewerStream = activeID != lastPlayheadObservedStreamBodyID
            } else {
                switchedToNewerStream = false
            }
            if switchedToNewerStream, let activeID = activeStreamBodyID {
                // 两次 notePlayhead 之间已经切换到新 Seek 后的长流：保留新流追踪，仅屏蔽更早的旧流。
                minimumTrackableBodyID = max(minimumTrackableBodyID, activeID)
            } else {
                if let oldID = activeStreamBodyID {
                    minimumTrackableBodyID = max(minimumTrackableBodyID, oldID &+ 1)
                }
                activeStreamCursorOffset = nil
                activeStreamBodyID = nil
                hasAlignedLookbehindToActiveStream = false
            }
        } else if isSmallRewindWithoutActiveStream {
            activeStreamCursorOffset = nil
            hasAlignedLookbehindToActiveStream = false
        }
        if let activeID = activeStreamBodyID {
            lastPlayheadObservedStreamBodyID = activeID
        }
        let shouldStart = aheadTask == nil
        stateLock.unlock()
#if DEBUG
        VanmoLogger.prefetch.info(
            "[Debug][Prefetch] event=notePlayhead fraction=\(clampedFraction, privacy: .public) duration=\(duration, privacy: .public) startAhead=\(shouldStart, privacy: .public)"
        )
#endif
        guard shouldStart else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runAheadLoop()
        }
        if !storeAheadTask(task) {
            task.cancel()
        }
    }

    private func storeAheadTask(_ task: Task<Void, Never>) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard lifecycle == .open, aheadTask == nil else { return false }
        aheadTask = task
        return true
    }

    private func clearAheadTask() {
        stateLock.lock()
        aheadTask = nil
        stateLock.unlock()
    }

    private func playheadRequest() -> (
        open: Bool,
        fraction: Double,
        duration: TimeInterval,
        size: Int64?,
        streamOffset: Int64?
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (lifecycle == .open, requestedFraction, requestedDuration, totalSize, activeStreamCursorOffset)
    }

    private static func resolvedAnchor(
        totalSize: Int64,
        fraction: Double,
        streamOffset: Int64?
    ) -> Int64 {
        if let streamOffset {
            return min(totalSize - 1, max(0, streamOffset))
        }
        return min(totalSize - 1, max(0, Int64((Double(totalSize) * fraction).rounded(.down))))
    }

    /// 包含当前播放点的连续缓存区间。还没有缓存时为空区间。
    public func cacheSpan() -> MediaCacheSpan {
        stateLock.lock()
        let fraction = requestedFraction
        let size = totalSize
        let streamOffset = activeStreamCursorOffset
        stateLock.unlock()
        guard let size, size > 0 else { return .empty }

        if let streamOffset {
            let clampedOffset = min(size - 1, max(0, streamOffset))
            let range = cache.contiguousByteRange(containing: clampedOffset)
                ?? (clampedOffset > 0 ? cache.contiguousByteRange(containing: clampedOffset - 1) : nil)
            guard let range else { return .empty }
            let behindBytes = max(0, clampedOffset - range.lowerBound)
            let aheadBytes = max(0, Int64(range.upperBound) - clampedOffset)
            let start = min(max(fraction - Double(behindBytes) / Double(size), 0), 1)
            let end = min(max(fraction + Double(aheadBytes) / Double(size), start), 1)
            return MediaCacheSpan(startFraction: start, endFraction: end)
        }

        let anchor = min(size - 1, max(0, Int64((Double(size) * fraction).rounded(.down))))
        guard let range = cache.contiguousByteRange(containing: anchor) else { return .empty }
        let start = Double(range.lowerBound) / Double(size)
        let end = Double(min(Int64(range.upperBound), size)) / Double(size)
        return MediaCacheSpan(
            startFraction: min(max(start, 0), 1),
            endFraction: min(max(end, 0), 1)
        )
    }

    private func consumeInitialStreamLookbehindAlignment(anchor: Int64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard lifecycle == .open,
              activeStreamCursorOffset != nil,
              !hasAlignedLookbehindToActiveStream else {
            return false
        }
        hasAlignedLookbehindToActiveStream = true
        lookbehindFilledAround = anchor
        return true
    }

    private func currentLookbehindFilledAround() -> Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lookbehindFilledAround
    }

    private func updateLookbehindFilledAround(_ value: Int64) {
        stateLock.lock()
        if lifecycle == .open {
            lookbehindFilledAround = value
        }
        stateLock.unlock()
    }

    private func runAheadLoop() async {
        defer { clearAheadTask() }
        while !Task.isCancelled {
            let request = playheadRequest()
            guard request.open, request.duration > 0 else { return }

            do {
                let size = try await loadTotalSize()
                guard size > 0 else { return }
                let anchor = Self.resolvedAnchor(
                    totalSize: size,
                    fraction: request.fraction,
                    streamOffset: request.streamOffset
                )
                let budget = PrefetchConfig.aheadByteBudget(totalSize: size, duration: request.duration)
                let end = min(size - 1, anchor + budget - 1)
                let lookbehind = PrefetchConfig.lookbehindByteBudget(totalSize: size, duration: request.duration)
                // 先保住播放点所在及前方近端（最多 4 MiB）缓冲，避免回看请求阻塞当前播放。
                let anchorChunkEnd = min(
                    size - 1,
                    ((anchor / Int64(PrefetchConfig.chunkSize)) + 1) * Int64(PrefetchConfig.chunkSize) - 1
                )
                let nearAheadEnd = min(end, anchorChunkEnd + Int64(chunkSize) * 7)
                let nearCompleted = try await fillAhead(
                    from: anchor,
                    through: max(anchor, nearAheadEnd),
                    totalSize: size,
                    stayNear: anchor,
                    mode: .forward
                )
                guard nearCompleted else { continue }

                let postNear = playheadRequest()
                guard postNear.open else { return }
                let postNearAnchor = Self.resolvedAnchor(
                    totalSize: size,
                    fraction: postNear.fraction,
                    streamOffset: postNear.streamOffset
                )

                let needsLookbehind: Bool
                if consumeInitialStreamLookbehindAlignment(anchor: postNearAnchor) {
                    // 初次从平均码率估算校准到真实播放流偏移时，主播放流已处于解码器读取点；
                    // 不反向回补 8 MiB 旧块，保留全部下行带宽给正前方缓存。
                    needsLookbehind = false
                } else {
                    let filledAround = currentLookbehindFilledAround()
                    needsLookbehind = filledAround < 0
                        || postNearAnchor + Int64(chunkSize) * 2 < filledAround
                        || postNearAnchor > filledAround + budget
                }
                if needsLookbehind {
                    let behindStart = max(0, postNearAnchor - lookbehind)
                    let behindEnd = min(
                        size - 1,
                        ((postNearAnchor / Int64(PrefetchConfig.chunkSize)) + 1) * Int64(PrefetchConfig.chunkSize) - 1
                    )
                    let completedLookbehind = try await fillAhead(
                        from: behindStart,
                        through: behindEnd,
                        totalSize: size,
                        stayNear: postNearAnchor,
                        mode: .lookbehind(toleranceBytes: max(lookbehind, Int64(chunkSize) * 8))
                    )
                    if completedLookbehind {
                        updateLookbehindFilledAround(postNearAnchor)
#if DEBUG
                        VanmoLogger.prefetch.info(
                            "[Debug][Prefetch] event=lookbehindFill bytes=\(postNearAnchor - behindStart, privacy: .public)"
                        )
#endif
                    } else {
                        let current = playheadRequest()
                        let movedAnchor = Self.resolvedAnchor(
                            totalSize: size,
                            fraction: current.fraction,
                            streamOffset: current.streamOffset
                        )
                        // 仅在原窗口附近顺播甩开回看窗口时推进跳过；若发生大幅向前 Seek 或回退则让新位置重补 lookbehind。
                        let steadyForwardLimit = postNearAnchor + max(lookbehind, Int64(chunkSize) * 16)
                        if movedAnchor > postNearAnchor && movedAnchor <= steadyForwardLimit {
                            updateLookbehindFilledAround(movedAnchor)
                        } else {
                            continue
                        }
                    }
                }

                let forwardStartRequest = playheadRequest()
                guard forwardStartRequest.open else { return }
                let forwardAnchor = Self.resolvedAnchor(
                    totalSize: size,
                    fraction: forwardStartRequest.fraction,
                    streamOffset: forwardStartRequest.streamOffset
                )
                let forwardBudget = PrefetchConfig.aheadByteBudget(
                    totalSize: size,
                    duration: forwardStartRequest.duration
                )
                let forwardEnd = min(size - 1, forwardAnchor + forwardBudget - 1)
                let completedAhead = try await fillAhead(
                    from: forwardAnchor,
                    through: max(forwardAnchor, forwardEnd),
                    totalSize: size,
                    stayNear: forwardAnchor,
                    mode: .forward
                )

                let latest = playheadRequest()
                let evictAnchor = Self.resolvedAnchor(
                    totalSize: size,
                    fraction: latest.fraction,
                    streamOffset: latest.streamOffset
                )
                cache.evictFarthest(from: evictAnchor, maxBytes: PrefetchConfig.maxSessionCacheBytes)
#if DEBUG
                let span = cacheSpan()
                VanmoLogger.prefetch.info(
                    "[Debug][Prefetch] event=aheadFill fraction=\(latest.fraction, privacy: .public) spanStart=\(span.startFraction, privacy: .public) spanEnd=\(span.endFraction, privacy: .public)"
                )
#endif

                let afterEvict = playheadRequest()
                guard afterEvict.open else { return }
                let afterAnchor = Self.resolvedAnchor(
                    totalSize: size,
                    fraction: afterEvict.fraction,
                    streamOffset: afterEvict.streamOffset
                )
                if completedAhead && abs(afterAnchor - forwardAnchor) < Int64(chunkSize) * 2 {
                    try await Task.sleep(for: .milliseconds(400))
                }
            } catch is CancellationError {
                return
            } catch {
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private enum FillAdvanceMode {
        case forward
        case lookbehind(toleranceBytes: Int64)

        var allowsCoalescing: Bool {
            switch self {
            case .forward: return true
            case .lookbehind: return false
            }
        }
    }

    /// 返回 false 表示播放头发生跳转，当前区间需要让位给新位置。
    private func fillAhead(
        from start: Int64,
        through end: Int64,
        totalSize: Int64,
        stayNear: Int64,
        mode: FillAdvanceMode
    ) async throws -> Bool {
        let targetDepth = min(4, max(1, source.pipelineDepth))
        var effectiveDepth = min(2, targetDepth)
        var anchorTracker = stayNear
        var cursor = (start / Int64(chunkSize)) * Int64(chunkSize)
        var pipeline: [(chunkStart: Int64, task: Task<Data, Error>, requestTag: UInt64)] = []
        let canCoalesce = mode.allowsCoalescing && source.pipelineDepth > 1
        let batchEligibleStart = ((stayNear / Int64(chunkSize)) + 4) * Int64(chunkSize)
        let batchMaxChunks = 4

        func activeRequestCount() -> Int {
            var seen: Set<UInt64> = []
            for item in pipeline {
                seen.insert(item.requestTag)
            }
            return seen.count
        }

        func releaseRemaining() {
            for item in pipeline {
                releaseDownloadConsumer(chunkStart: item.chunkStart, consumerID: Self.aheadConsumerID)
            }
            pipeline.removeAll()
        }

        func nextRequestTag() -> UInt64 {
            nextBatchTag &+= 1
            return nextBatchTag
        }

        func enqueue() throws {
            while activeRequestCount() < effectiveDepth, cursor <= end {
                let allowBatch = canCoalesce && cursor >= batchEligibleStart
                let plan = try enqueueNextForwardRequest(
                    from: cursor,
                    through: end,
                    totalSize: totalSize,
                    maxChunks: batchMaxChunks,
                    allowCoalescing: allowBatch,
                    consumerID: Self.aheadConsumerID
                )
                cursor = plan.nextCursor
                guard !plan.tasks.isEmpty else { break }
                let tag = nextRequestTag()
                for (cStart, task) in plan.tasks {
                    pipeline.append((cStart, task, tag))
                }
            }
        }

        do {
            while true {
                try Task.checkCancellation()
                let request = playheadRequest()
                guard request.open, let size = request.size, size > 0 else { throw CancellationError() }
                let latestAnchor = Self.resolvedAnchor(
                    totalSize: size,
                    fraction: request.fraction,
                    streamOffset: request.streamOffset
                )
                switch mode {
                case .forward:
                    // 回退或大跨度向前跳转时立即让位；正常向前顺播只前推游标，不中断预缓存。
                    if latestAnchor < anchorTracker - Int64(chunkSize) * 2
                        || latestAnchor > max(anchorTracker, cursor) + Int64(chunkSize) * 16 {
                        releaseRemaining()
                        return false
                    }
                    if latestAnchor > anchorTracker {
                        anchorTracker = latestAnchor
                    }
                    let alignedLatest = (latestAnchor / Int64(chunkSize)) * Int64(chunkSize)
                    if alignedLatest > cursor {
                        cursor = min(end + 1, alignedLatest)
                    }
                case .lookbehind(let toleranceBytes):
                    if latestAnchor < anchorTracker - Int64(chunkSize) * 2
                        || latestAnchor > anchorTracker + toleranceBytes {
                        releaseRemaining()
                        return false
                    }
                }
                try enqueue()
                guard !pipeline.isEmpty else { return true }
                let item = pipeline.removeFirst()
                let chunkStart = item.chunkStart
                let task = item.task
                do {
                    _ = try await withTaskCancellationHandler {
                        try await task.value
                    } onCancel: { [weak self] in
                        self?.releaseDownloadConsumer(chunkStart: chunkStart, consumerID: Self.aheadConsumerID)
                    }
                    releaseDownloadConsumer(chunkStart: chunkStart, consumerID: Self.aheadConsumerID)
                    if effectiveDepth < targetDepth {
                        effectiveDepth = min(targetDepth, effectiveDepth * 2)
                    }
                } catch {
                    releaseDownloadConsumer(chunkStart: chunkStart, consumerID: Self.aheadConsumerID)
                    throw error
                }
            }
        } catch {
            releaseRemaining()
            throw error
        }
    }

    private func cancelBodyTask(identity: UInt64) {
        stateLock.lock()
        let task = activeBodyTasks.removeValue(forKey: identity)
        activeBodyOrder.removeAll { $0 == identity }
        if activeStreamBodyID == identity {
            activeStreamBodyID = nil
        }
        let orphanedDownloads = releaseAllDownloadConsumersLocked(for: identity)
        stateLock.unlock()
        task?.cancel()
        orphanedDownloads.forEach { $0.cancel() }
    }

#if DEBUG
    private func recordPerformance(
        elapsedMs: Int,
        byteCount: Int64,
        pipelineDepth: Int,
        cacheHits: Int,
        fetches: Int
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        stateLock.lock()
        performanceResponses += 1
        performanceBytes += byteCount
        performanceElapsedMs += elapsedMs
        performanceCacheHits += cacheHits
        performanceFetches += fetches
        guard now - performanceWindowStartedAt >= 5 else {
            stateLock.unlock()
            return
        }
        let windowMs = Int((now - performanceWindowStartedAt) * 1_000)
        let summary = (
            performanceResponses,
            performanceBytes,
            performanceElapsedMs,
            performanceCacheHits,
            performanceFetches
        )
        performanceWindowStartedAt = now
        performanceResponses = 0
        performanceBytes = 0
        performanceElapsedMs = 0
        performanceCacheHits = 0
        performanceFetches = 0
        stateLock.unlock()

        VanmoLogger.prefetch.info("[Debug][PlaybackPerf] event=prefetchResponseSummary windowMs=\(windowMs, privacy: .public) responses=\(summary.0, privacy: .public) bytes=\(summary.1, privacy: .public) elapsedMs=\(summary.2, privacy: .public) depth=\(pipelineDepth, privacy: .public) cacheHits=\(summary.3, privacy: .public) fetches=\(summary.4, privacy: .public)")
    }
#endif
}

private final class BoundedWaitRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timer: Task<Void, Never>?
    private var result: Bool?

    func install(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func installTimer(_ task: Task<Void, Never>) {
        lock.lock()
        let isFinished = result != nil
        if !isFinished {
            timer = task
        }
        lock.unlock()
        if isFinished {
            task.cancel()
        }
    }

    func finish(_ value: Bool) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        let continuation = continuation
        self.continuation = nil
        let timer = timer
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        continuation?.resume(returning: value)
    }
}

private final class BatchFetchState: @unchecked Sendable {
    private let lock = NSLock()
    private var remainingChildren: Set<Int>
    private let task: Task<Data, Error>

    init(childCount: Int, task: Task<Data, Error>) {
        self.remainingChildren = Set(0..<childCount)
        self.task = task
    }

    func value() async throws -> Data {
        try await task.value
    }

    func releaseChild(at index: Int) {
        lock.lock()
        let removed = remainingChildren.remove(index) != nil
        let shouldCancel = removed && remainingChildren.isEmpty
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }
}
