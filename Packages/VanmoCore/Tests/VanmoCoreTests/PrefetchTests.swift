import Foundation
import Network
import XCTest
@testable import VanmoCore

final class PrefetchTests: XCTestCase {
    func testIsProxyURLMatchesLocalhostStreamPath() {
        XCTAssertTrue(
            PrefetchConfig.isProxyURL(URL(string: "http://127.0.0.1:53783/stream/token")!)
        )
        XCTAssertTrue(
            PrefetchConfig.isProxyURL(URL(string: "http://localhost:8080/stream/abc")!)
        )
        XCTAssertFalse(
            PrefetchConfig.isProxyURL(URL(string: "http://127.0.0.1:53783/other")!)
        )
        XCTAssertFalse(
            PrefetchConfig.isProxyURL(URL(string: "https://example.com/stream/token")!)
        )
        XCTAssertFalse(
            PrefetchConfig.isProxyURL(URL(fileURLWithPath: "/tmp/movie.mkv"))
        )
    }

    func testIsMediaServerStreamURLMatchesEmbyAndJellyfin() {
        XCTAssertTrue(
            PrefetchConfig.isMediaServerStreamURL(
                URL(string: "https://emby.example.com:443/emby/Videos/232355/stream")!
            )
        )
        XCTAssertTrue(
            PrefetchConfig.isMediaServerStreamURL(
                URL(string: "http://10.0.0.2:8096/Videos/12/stream?static=true")!
            )
        )
        XCTAssertFalse(
            PrefetchConfig.isMediaServerStreamURL(
                URL(string: "http://127.0.0.1:53784/stream/token")!
            )
        )
        XCTAssertFalse(
            PrefetchConfig.isMediaServerStreamURL(
                URL(string: "https://cdn.example.com/movie.mkv")!
            )
        )
        XCTAssertTrue(
            PrefetchConfig.shouldDisableSecondOpen(
                for: URL(string: "https://emby.example.com/emby/Videos/1/stream")!
            )
        )
        XCTAssertTrue(
            PrefetchConfig.shouldDisableSecondOpen(
                for: URL(string: "http://127.0.0.1:53784/stream/token")!
            )
        )
        XCTAssertFalse(
            PrefetchConfig.shouldDisableSecondOpen(
                for: URL(fileURLWithPath: "/tmp/movie.mkv")
            )
        )
        XCTAssertFalse(
            PrefetchConfig.isMediaServerPlaylist(
                URL(string: "https://emby.example.com/emby/Videos/1/stream?static=true")!
            )
        )
        XCTAssertTrue(
            PrefetchConfig.isMediaServerPlaylist(
                URL(string: "https://emby.example.com/emby/Videos/1/master.m3u8")!
            )
        )
        XCTAssertTrue(
            PrefetchConfig.isMediaServerPlaylist(
                URL(string: "http://plex.local:32400/video/:/transcode/universal/start.m3u8")!
            )
        )
        XCTAssertFalse(
            PrefetchConfig.isMediaServerPlaylist(
                URL(string: "http://plex.local:32400/library/parts/1/1/file.mkv")!
            )
        )
    }

    func testAnyHLSPlaylistBypassesFilePrefetch() {
        XCTAssertTrue(PrefetchConfig.isPlaylist(URL(string: "https://cdn.example.com/live/master.m3u8?token=x")!))
        XCTAssertTrue(PrefetchConfig.isPlaylist(URL(string: "http://iptv.local/list.M3U")!))
        XCTAssertFalse(PrefetchConfig.isPlaylist(URL(string: "https://cdn.example.com/movie.mkv")!))
        XCTAssertFalse(PrefetchConfig.isPlaylist(URL(string: "https://cdn.example.com/watch?id=m3u8")!))
    }

    func testClosedFetcherFailsInsteadOfCreatingTaskOnInvalidatedSession() async {
        let fetcher = RemoteFetcher(originalURL: URL(string: "https://example.invalid/movie.mkv")!)
        fetcher.close()

        do {
            _ = try await fetcher.probeTotalSize()
            XCTFail("probe after close must throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        do {
            _ = try await fetcher.data(forInclusiveRange: 0...1)
            XCTFail("range read after close must throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testResumePlayheadIgnoresLeadingZeroUntilSeekLands() {
        let waiting = PrefetchResumePlayhead.resolve(reported: 0, pendingStart: 1051.5)
        XCTAssertEqual(waiting.time, 1051.5)
        XCTAssertEqual(waiting.pendingStart, 1051.5)

        let landed = PrefetchResumePlayhead.resolve(reported: 1051.2, pendingStart: 1051.5)
        XCTAssertEqual(landed.time, 1051.2)
        XCTAssertNil(landed.pendingStart)

        let moved = PrefetchResumePlayhead.resolve(reported: 30, pendingStart: 1051.5)
        XCTAssertEqual(moved.time, 30)
        XCTAssertNil(moved.pendingStart)

        let fromStart = PrefetchResumePlayhead.resolve(reported: 0, pendingStart: nil)
        XCTAssertEqual(fromStart.time, 0)
        XCTAssertNil(fromStart.pendingStart)

        let shortResume = PrefetchResumePlayhead.resolve(reported: 0, pendingStart: 0.4)
        XCTAssertEqual(shortResume.time, 0)
        XCTAssertEqual(shortResume.pendingStart, 0.4)
    }

    func testFetchLimiterRemovesCancelledWaiter() async throws {
        let limiter = FetchLimiter(limit: 1)
        try await limiter.acquire()

        let waiter = Task {
            try await limiter.acquire()
        }
        try await waitUntil { await limiter.waitingCount == 1 }
        waiter.cancel()

        do {
            try await waiter.value
            XCTFail("Expected cancelled limiter waiter to throw")
        } catch is CancellationError {
            // Expected.
        }

        await limiter.release()
        let waitingCount = await limiter.waitingCount
        XCTAssertEqual(waitingCount, 0)
    }

    func testReadGateCloseCancelsWaitersAndRejectsNewWork() async throws {
        let gate = CancellableReadGate()
        try await gate.acquire()

        let waiter = Task {
            try await gate.acquire()
        }
        try await waitUntil { await gate.waitingCount == 1 }

        let close = Task {
            await gate.beginClose()
            await gate.waitUntilClosed()
        }

        do {
            try await waiter.value
            XCTFail("Expected closing read gate to cancel queued work")
        } catch is CancellationError {
            // Expected.
        }

        await gate.release()
        await close.value
        let isClosed = await gate.isClosed
        XCTAssertTrue(isClosed)

        do {
            try await gate.acquire()
            XCTFail("Expected closed read gate to reject work")
        } catch is CancellationError {
            // Expected.
        }
    }

    func testRangeCacheTracksPartialAndFullRangesAndRemovesStorage() throws {
        let sessionID = "range-cache-\(UUID().uuidString)"
        let cache = try RangeCache(sessionId: sessionID)
        let directory = PrefetchTemporaryStore.sessionDirectory(sessionId: sessionID)
        defer { cache.removeAll() }

        cache.write(globalOffset: 10, data: Data([1, 2, 3]))

        XCTAssertTrue(cache.hasEntire(range: 10..<13))
        XCTAssertEqual(cache.readEntire(range: 10..<13), Data([1, 2, 3]))
        XCTAssertFalse(cache.hasEntire(range: 9..<13))
        XCTAssertNil(cache.readEntire(range: 9..<13))

        let fullChunk = Data(repeating: 0xAB, count: PrefetchConfig.chunkSize)
        let fullChunkOffset = Int64(PrefetchConfig.chunkSize)
        cache.write(globalOffset: fullChunkOffset, data: fullChunk)

        XCTAssertTrue(cache.hasEntire(range: fullChunkOffset..<(fullChunkOffset + Int64(fullChunk.count))))
        XCTAssertEqual(
            cache.readEntire(range: fullChunkOffset..<(fullChunkOffset + Int64(fullChunk.count))),
            fullChunk
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("1.bin").path))

        cache.removeAll()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(cache.hasEntire(range: 10..<13))
    }

    func testSessionCachesAndDeduplicatesConcurrentSizeProbe() async throws {
        let probeGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: 1_024,
            pipelineDepth: 1,
            probeGate: probeGate
        )
        let session = try PrefetchSession(
            token: "probe-\(UUID().uuidString)",
            source: source
        )

        let first = Task {
            try await session.makeResponse(rangeHeader: "bytes=0-0")
        }
        let second = Task {
            try await session.makeResponse(rangeHeader: "bytes=1-1")
        }

        try await waitUntil { await source.probeCount == 1 }
        await probeGate.open()
        _ = try await first.value
        _ = try await second.value

        _ = try await session.makeResponse(rangeHeader: "bytes=2-2")
        let probeCount = await source.probeCount
        XCTAssertEqual(probeCount, 1)
        await session.cleanup()
    }

    func testSessionStartsANewProbeGenerationAfterFailureAndCachesOnlyTheRetry() async throws {
        let source = FakePrefetchByteSource(
            totalSize: 1_024,
            pipelineDepth: 1,
            probeFailuresBeforeSuccess: 1
        )
        let session = try PrefetchSession(
            token: "probe-retry-\(UUID().uuidString)",
            source: source
        )

        _ = try await session.makeResponse(rangeHeader: "bytes=0-0")
        _ = try await session.makeResponse(rangeHeader: "bytes=1-1")

        let probeCount = await source.probeCount
        XCTAssertEqual(probeCount, 2)
        await session.cleanup()
    }

    func testSessionDeduplicatesSameChunkAcrossConcurrentBodies() async throws {
        let fetchGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize),
            pipelineDepth: 1,
            fetchGate: fetchGate
        )
        let session = try PrefetchSession(
            token: "dedupe-\(UUID().uuidString)",
            source: source
        )

        let (_, firstBody) = try await session.makeResponse(rangeHeader: "bytes=0-1023")
        let firstConsumer = Task { try await collect(firstBody) }
        try await waitUntil { await source.fetchCount == 1 }

        let (_, secondBody) = try await session.makeResponse(rangeHeader: "bytes=0-1023")
        let secondConsumer = Task { try await collect(secondBody) }
        await fetchGate.open()

        let firstData = try await firstConsumer.value
        let secondData = try await secondConsumer.value
        let fetchCount = await source.fetchCount
        XCTAssertEqual(firstData.count, 1_024)
        XCTAssertEqual(secondData.count, 1_024)
        XCTAssertEqual(fetchCount, 1)
        await session.cleanup()
    }

    func testAheadFillStopsAtTimeBudgetAndPublishesCacheSpan() async throws {
        let chunks = 4
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * chunks),
            pipelineDepth: 2
        )
        let session = try PrefetchSession(
            token: "ahead-\(UUID().uuidString)",
            source: source
        )
        session.notePlayhead(fraction: 0, duration: TimeInterval(chunks))
        try await waitUntil { session.cacheSpan().endFraction > 0.99 }
        let span = session.cacheSpan()
        XCTAssertEqual(span.startFraction, 0, accuracy: 0.01)
        XCTAssertEqual(span.endFraction, 1, accuracy: 0.01)
        let fetchCount = await source.fetchCount
        XCTAssertEqual(fetchCount, chunks)
        await session.cleanup()
    }

    func testAheadByteBudgetUsesTimeThenSessionCap() {
        let total: Int64 = 10 * 1024 * 1024
        let underCap = PrefetchConfig.aheadByteBudget(totalSize: total, duration: 100)
        let expected = Int64((Double(total) / 100) * PrefetchConfig.aheadTargetSeconds)
        XCTAssertEqual(underCap, max(Int64(PrefetchConfig.chunkSize), expected))
        XCTAssertLessThan(underCap, PrefetchConfig.maxSessionCacheBytes)
        let overCap = PrefetchConfig.aheadByteBudget(
            totalSize: 512 * 1024 * 1024,
            duration: 200
        )
        XCTAssertEqual(overCap, PrefetchConfig.maxSessionCacheBytes)
        XCTAssertEqual(PrefetchConfig.aheadTargetSeconds, 180)
    }

    func testLookbehindByteBudgetIsFifteenSecondsCapped() {
        let total: Int64 = 10 * 1024 * 1024
        let budget = PrefetchConfig.lookbehindByteBudget(totalSize: total, duration: 100)
        let expected = Int64((Double(total) / 100) * PrefetchConfig.lookbehindTargetSeconds)
        XCTAssertEqual(budget, max(Int64(PrefetchConfig.chunkSize), expected))
        XCTAssertLessThan(budget, PrefetchConfig.maxLookbehindBytes)
        let capped = PrefetchConfig.lookbehindByteBudget(
            totalSize: 512 * 1024 * 1024,
            duration: 200
        )
        XCTAssertEqual(capped, PrefetchConfig.maxLookbehindBytes)
        XCTAssertEqual(PrefetchConfig.lookbehindTargetSeconds, 15)
    }

    func testLookbehindFillsBeforePlayheadInsideHalfBudget() async throws {
        let chunks = 32
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * chunks),
            pipelineDepth: 2
        )
        let session = try PrefetchSession(
            token: "lookbehind-\(UUID().uuidString)",
            source: source
        )
        session.notePlayhead(fraction: 2 / Double(chunks), duration: TimeInterval(chunks))
        try await waitUntil {
            let starts = await source.fetchedStarts
            return starts.contains(0)
        }
        let starts = await source.fetchedStarts
        XCTAssertTrue(starts.contains(0))
        await session.cleanup()
    }

    func testSteadyPlaybackDoesNotRepeatLookbehind() async throws {
        let chunks = 200
        let duration = 300.0
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * chunks),
            pipelineDepth: 2
        )
        let session = try PrefetchSession(
            token: "lookbehind-steady-\(UUID().uuidString)",
            source: source
        )
        session.notePlayhead(fraction: 50 / Double(chunks), duration: duration)
        let firstBehind = Int64(PrefetchConfig.chunkSize * 40)
        try await waitUntil {
            let starts = await source.fetchedStarts
            return starts.contains(firstBehind)
        }
        let before = await source.fetchedStarts.filter { $0 == firstBehind }.count
        session.notePlayhead(fraction: 58 / Double(chunks), duration: duration)
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await source.fetchedStarts.filter { $0 == firstBehind }.count
        XCTAssertEqual(after, before)
        session.notePlayhead(fraction: 20 / Double(chunks), duration: duration)
        let seekBehind = Int64(PrefetchConfig.chunkSize * 10)
        try await waitUntil {
            let starts = await source.fetchedStarts
            return starts.contains(seekBehind)
        }
        await session.cleanup()
    }

    func testRangeCacheEvictsChunksFarthestFromPlayhead() throws {
        let cache = try RangeCache(sessionId: "evict-\(UUID().uuidString)")
        let chunk = PrefetchConfig.chunkSize
        for index in 0..<6 {
            cache.write(globalOffset: Int64(index * chunk), data: Data(repeating: 1, count: chunk))
        }
        cache.evictFarthest(from: 0, maxBytes: Int64(chunk * 2))
        XCTAssertNotNil(cache.contiguousByteRange(containing: 0))
        XCTAssertNil(cache.contiguousByteRange(containing: Int64(chunk * 5)))
        cache.removeAll()
    }

    func testSessionHonorsSourcePipelineDepthWhileUsingMultipleChunks() async throws {
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * 4),
            pipelineDepth: 2,
            fetchDelayNanoseconds: 30_000_000
        )
        let session = try PrefetchSession(
            token: "pipeline-\(UUID().uuidString)",
            source: source
        )
        let lastByte = PrefetchConfig.chunkSize * 4 - 1

        let (_, body) = try await session.makeResponse(rangeHeader: "bytes=0-\(lastByte)")
        let data = try await collect(body)
        let maximumActiveFetches = await source.maximumActiveFetches

        XCTAssertEqual(data.count, PrefetchConfig.chunkSize * 4)
        XCTAssertEqual(maximumActiveFetches, 2)
        await session.cleanup()
    }

    func testSessionBodyAppliesBoundedBackpressure() async throws {
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * 4),
            pipelineDepth: 2
        )
        let session = try PrefetchSession(
            token: "backpressure-\(UUID().uuidString)",
            source: source
        )
        let lastByte = PrefetchConfig.chunkSize * 4 - 1

        let (_, body) = try await session.makeResponse(rangeHeader: "bytes=0-\(lastByte)")
        try await waitUntil { await source.fetchCount == 3 }
        try await Task.sleep(nanoseconds: 50_000_000)

        let fetchCount = await source.fetchCount
        XCTAssertEqual(fetchCount, 3)
        withExtendedLifetime(body) {}
        await session.cleanup()
    }

    func testConcreteSourcesDeclareConservativePipelineDepths() async {
        let http = HTTPPrefetchByteSource(url: URL(string: "https://example.com/video.mp4")!)
        let smb = SMBPrefetchByteSource(url: URL(string: "smb://example.com/share/video.mp4")!)
        let ftp = FTPPrefetchByteSource(url: URL(string: "ftp://example.com/video.mp4")!)
        let sftp = SFTPPrefetchByteSource(url: URL(string: "sftp://example.com/video.mp4")!)

        XCTAssertEqual(http.pipelineDepth, PrefetchConfig.httpPipelineDepth)
        XCTAssertEqual(smb.pipelineDepth, 1)
        XCTAssertEqual(ftp.pipelineDepth, 1)
        XCTAssertEqual(sftp.pipelineDepth, 1)
    }

    func testSessionCleanupWaitsForSourceClose() async throws {
        let closeGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: 1,
            pipelineDepth: 1,
            closeGate: closeGate
        )
        let session = try PrefetchSession(
            token: "cleanup-\(UUID().uuidString)",
            source: source
        )

        let cleanup = Task {
            await session.cleanup()
        }
        try await waitUntil { await source.closeStarted }
        let isClosedBeforeRelease = await source.isClosed
        XCTAssertFalse(isClosedBeforeRelease)

        await closeGate.open()
        await cleanup.value

        let isClosedAfterCleanup = await source.isClosed
        XCTAssertTrue(isClosedAfterCleanup)
    }

    func testSessionCleanupStopsWaitingForAHungSourceClose() async throws {
        let closeGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: 1,
            pipelineDepth: 1,
            closeGate: closeGate
        )
        let session = try PrefetchSession(
            token: "cleanup-hung-\(UUID().uuidString)",
            source: source,
            cleanupDrainTimeout: .milliseconds(100)
        )

        let startedAt = DispatchTime.now().uptimeNanoseconds
        await session.cleanup()
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000

        XCTAssertLessThan(elapsedMs, 1_000)
        let closeStarted = await source.closeStarted
        let isClosed = await source.isClosed
        XCTAssertTrue(closeStarted)
        XCTAssertFalse(isClosed)

        await session.cleanup()
        do {
            _ = try await session.makeResponse(rangeHeader: "bytes=0-0")
            XCTFail("Expected a timed-out cleanup to leave the session closed")
        } catch is CancellationError {
            // Expected.
        }

        await closeGate.open()
        try await waitUntil { await source.isClosed }
    }

    func testSessionCleanupRejectsLateProbeBodyAndDownloadWork() async throws {
        let probeGate = TestAsyncGate()
        let closeGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: 1_024,
            pipelineDepth: 1,
            probeGate: probeGate,
            closeGate: closeGate
        )
        let token = "closing-\(UUID().uuidString)"
        let session = try PrefetchSession(token: token, source: source)
        let directory = PrefetchTemporaryStore.sessionDirectory(sessionId: token)

        let response = Task {
            try await session.makeResponse(rangeHeader: "bytes=0-127")
        }
        try await waitUntil { await source.probeCount == 1 }

        let cleanup = Task {
            await session.cleanup()
        }
        try await waitUntil { await source.closeStarted }

        do {
            _ = try await session.makeResponse(rangeHeader: "bytes=128-255")
            XCTFail("Expected a closing session to reject a new response")
        } catch is CancellationError {
            // Expected.
        }

        await probeGate.open()
        do {
            _ = try await response.value
            XCTFail("Expected the stale probe result to be rejected")
        } catch is CancellationError {
            // Expected.
        }

        await closeGate.open()
        await cleanup.value

        do {
            _ = try await session.makeResponse(rangeHeader: "bytes=256-511")
            XCTFail("Expected a closed session to reject a new response")
        } catch is CancellationError {
            // Expected.
        }

        let probeCount = await source.probeCount
        let fetchCount = await source.fetchCount
        XCTAssertEqual(probeCount, 1)
        XCTAssertEqual(fetchCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRangeResponseRejects200AndRequiresMatching206ContentRange() throws {
        let url = URL(string: "https://example.com/video.mp4")!
        let requestedRange: ClosedRange<Int64> = 10...19
        let data = Data(repeating: 0x01, count: 10)
        let fullResponse = try XCTUnwrap(
            HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "100"]
            )
        )

        XCTAssertThrowsError(
            try RemoteFetcher.validateRangeResponse(
                data: Data(repeating: 0x01, count: 100),
                response: fullResponse,
                requestedRange: requestedRange
            )
        ) { error in
            guard case PrefetchError.badResponse = error else {
                return XCTFail("Expected badResponse, got \(error)")
            }
        }

        let validPartialResponse = try XCTUnwrap(
            HTTPURLResponse(
                url: url,
                statusCode: 206,
                httpVersion: nil,
                headerFields: ["Content-Range": "bytes 10-19/100"]
            )
        )
        XCTAssertEqual(
            try RemoteFetcher.validateRangeResponse(
                data: data,
                response: validPartialResponse,
                requestedRange: requestedRange
            ),
            100
        )

        let mismatchedPartialResponse = try XCTUnwrap(
            HTTPURLResponse(
                url: url,
                statusCode: 206,
                httpVersion: nil,
                headerFields: ["Content-Range": "bytes 0-9/100"]
            )
        )
        XCTAssertThrowsError(
            try RemoteFetcher.validateRangeResponse(
                data: data,
                response: mismatchedPartialResponse,
                requestedRange: requestedRange
            )
        ) { error in
            guard case PrefetchError.badResponse = error else {
                return XCTFail("Expected badResponse, got \(error)")
            }
        }
    }

    func testProbeRangeAcceptsAValidResponseClampedAtEndOfFile() throws {
        let url = URL(string: "https://example.com/video.mp4")!
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: url,
                statusCode: 206,
                httpVersion: nil,
                headerFields: ["Content-Range": "bytes 0-99/100"]
            )
        )

        XCTAssertEqual(
            try RemoteFetcher.validateProbeRangeResponse(
                data: Data(repeating: 0x01, count: 100),
                response: response,
                requestedRange: 0...1_023
            ),
            100
        )
    }

    func testHeaderFirstRangeReadCancelsIgnoredRangeBeforeCollectingBody() async throws {
        let state = StreamingURLProtocolState()
        StreamingURLProtocol.state = state
        defer { StreamingURLProtocol.state = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamingURLProtocol.self]
        let fetcher = RemoteFetcher(
            originalURL: URL(string: "https://example.com/video.mp4")!,
            sessionConfiguration: configuration
        )

        do {
            _ = try await fetcher.data(forInclusiveRange: 0...255)
            XCTFail("Expected a 200 response to be rejected")
        } catch PrefetchError.badResponse {
            // Expected.
        }

        try await waitUntil { state.isStopped }
        XCTAssertLessThanOrEqual(state.deliveredByteCount, 1_024)
    }

    func testHeaderFirstRangeReadRejectsBodyBeyondRequestedLength() async throws {
        let state = StreamingURLProtocolState(statusCode: 206, contentRange: "bytes 0-255/1024")
        StreamingURLProtocol.state = state
        defer { StreamingURLProtocol.state = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamingURLProtocol.self]
        let fetcher = RemoteFetcher(
            originalURL: URL(string: "https://example.com/video.mp4")!,
            sessionConfiguration: configuration
        )

        do {
            _ = try await fetcher.data(forInclusiveRange: 0...255)
            XCTFail("Expected an oversized Range body to be rejected")
        } catch PrefetchError.badResponse {
            // Expected.
        }

        try await waitUntil { state.isStopped }
        XCTAssertLessThanOrEqual(state.deliveredByteCount, 512)
    }

    func testAdaptivePipelineStartsConservativeAndReleasesCancelledConsumers() async throws {
        let chunkCount = 24
        let fetchGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * chunkCount),
            pipelineDepth: 16,
            fetchGate: fetchGate
        )
        let session = try PrefetchSession(
            token: "adaptive-\(UUID().uuidString)",
            source: source
        )
        let lastByte = PrefetchConfig.chunkSize * chunkCount - 1
        let (_, body) = try await session.makeResponse(rangeHeader: "bytes=0-\(lastByte)")

        // 尚未消费前，16 路并发仅以初始窗口 2 起步（加上 1 个 buffer 最多 2~3 个），不会一口气打满 16 路
        try await waitUntil { await source.fetchCount == 2 }
        try await Task.sleep(nanoseconds: 30_000_000)
        let initialFetches = await source.fetchCount
        XCTAssertLessThanOrEqual(initialFetches, 3)

        let consumer = Task {
            for try await _ in body {
                break
            }
        }
        await fetchGate.open()
        _ = try await consumer.value
        await session.cleanup()
    }

    func testBodyTerminationImmediatelyCancelsBlockedInflightDownload() async throws {
        let chunkCount = 8
        let source = FakePrefetchByteSource(
            totalSize: Int64(PrefetchConfig.chunkSize * chunkCount),
            pipelineDepth: 8,
            fetchDelayNanoseconds: 10_000_000_000
        )
        let session = try PrefetchSession(
            token: "cancel-blocked-\(UUID().uuidString)",
            source: source
        )
        let lastByte = PrefetchConfig.chunkSize * chunkCount - 1
        var stream: AsyncThrowingStream<Data, Error>? = try await session.makeResponse(
            rangeHeader: "bytes=0-\(lastByte)"
        ).1

        try await waitUntil { await source.fetchCount == 2 }
        let consumer = Task {
            guard let activeStream = stream else { return }
            for try await _ in activeStream {
                break
            }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        // 模拟客户端断开 socket（先取消读取任务并释放 stream 引用触发 onTermination）
        consumer.cancel()
        stream = nil
        _ = try? await consumer.value

        try await waitUntil {
            let cancelled = await source.cancelledFetchCount
            let active = await source.activeFetchCount
            return cancelled == 2 && active == 0
        }
        await session.cleanup()
    }

    func testHTTPByteSourceRetriesTransientTimeoutAndSucceeds() async throws {
        let state = FlakyURLProtocolState(failuresBeforeSuccess: 1, failureCode: NSURLErrorTimedOut)
        FlakyURLProtocol.state = state
        defer { FlakyURLProtocol.state = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FlakyURLProtocol.self]
        let fetcher = RemoteFetcher(
            originalURL: URL(string: "https://example.com/retry.mkv")!,
            sessionConfiguration: configuration
        )
        let byteSource = HTTPPrefetchByteSource(fetcher: fetcher, maxRetries: 2)
        let data = try await byteSource.data(forInclusiveRange: 0...255)
        XCTAssertEqual(data.count, 256)
        XCTAssertEqual(state.attemptCount, 2)
        await byteSource.close()
    }

    func testHTTPByteSourceDoesNotRetryPermanent404() async throws {
        let state = FlakyURLProtocolState(failuresBeforeSuccess: 5, httpStatusCode: 404)
        FlakyURLProtocol.state = state
        defer { FlakyURLProtocol.state = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FlakyURLProtocol.self]
        let fetcher = RemoteFetcher(
            originalURL: URL(string: "https://example.com/missing.mkv")!,
            sessionConfiguration: configuration
        )
        let byteSource = HTTPPrefetchByteSource(fetcher: fetcher, maxRetries: 2)
        do {
            _ = try await byteSource.data(forInclusiveRange: 0...255)
            XCTFail("Expected 404 to fail without retries")
        } catch PrefetchError.upstream(let code) {
            XCTAssertEqual(code, 404)
        }
        XCTAssertEqual(state.attemptCount, 1)
        await byteSource.close()
    }

    func testPrefetchProxyHandlesRapidSeekDisconnectAndResumeRead() async throws {
        let totalBytes = PrefetchConfig.chunkSize * 8
        let payload = Data((0..<totalBytes).map { UInt8($0 & 0xFF) })
        let server = try LocalRangeHTTPServer(payload: payload)
        defer { server.stop() }
        let sourceURL = try await server.start()

        guard let registration = await PrefetchProxy.shared.register(originalURL: sourceURL) else {
            return XCTFail("Expected PrefetchProxy registration")
        }

        // 模拟 FFmpeg 打开 MKV 时：先发 Range 0- 只读头 4KB 就直接断连（客户端关闭 socket）
        let config = URLSessionConfiguration.ephemeral
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }

        let probeTask = Task {
            var req = URLRequest(url: registration.url)
            req.setValue("bytes=0-", forHTTPHeaderField: "Range")
            let (bytes, _) = try await client.bytes(for: req)
            var collected = 0
            for try await byte in bytes {
                collected += 1
                _ = byte
                if collected >= 1_024 { break }
            }
            return collected
        }
        let readHeader = try await probeTask.value
        XCTAssertEqual(readHeader, 1_024)

        // 紧接着跳转到后段历史位置（chunk 5）继续拉流
        let targetStart = PrefetchConfig.chunkSize * 5
        let targetEnd = targetStart + 16_384 - 1
        var seekReq = URLRequest(url: registration.url)
        seekReq.setValue("bytes=\(targetStart)-\(targetEnd)", forHTTPHeaderField: "Range")
        let (seekData, seekResp) = try await client.data(for: seekReq)
        let httpResp = try XCTUnwrap(seekResp as? HTTPURLResponse)
        XCTAssertEqual(httpResp.statusCode, 206)
        XCTAssertEqual(seekData, payload.subdata(in: targetStart..<(targetEnd + 1)))

        // 通知播放头并验证本地缓存区间非空
        await PrefetchProxy.shared.notePlayhead(token: registration.token, fraction: 5.0 / 8.0, duration: 80)
        try await waitUntil {
            let span = await PrefetchProxy.shared.cacheSpan(for: registration.token)
            return span.endFraction > span.startFraction
        }

        await PrefetchProxy.shared.unregister(token: registration.token)
    }

    func testAheadFillAdvancesContinuouslyUnderHighBitrateWithoutRepeatingLookbehind() async throws {
        let chunks = 48
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let source = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4,
            fetchDelayNanoseconds: 15_000_000
        )
        let session = try PrefetchSession(
            token: "high-bitrate-\(UUID().uuidString)",
            source: source
        )

        session.notePlayhead(fraction: 18.0 / Double(chunks), duration: 24.0)
        // 模拟高码率顺播推进（每次前推 3 个 chunk > 旧 2*chunkSize 阈值）
        for step in [21.0, 24.0, 27.0] {
            try await Task.sleep(nanoseconds: 25_000_000)
            session.notePlayhead(fraction: step / Double(chunks), duration: 24.0)
        }

        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            let span = session.cacheSpan()
            return span.endFraction >= 0.98 && span.startFraction <= 27.0 / Double(chunks)
        }

        let lookbehindStart = chunkSize * 12
        let lookbehindCount = await source.fetchedStarts.filter { $0 == lookbehindStart }.count
        XCTAssertLessThanOrEqual(lookbehindCount, 1)
        let maxFetches = await source.maximumActiveFetches
        XCTAssertLessThanOrEqual(maxFetches, 4)
        await session.cleanup()
    }

    func testAheadFillAndCacheSpanTrackActiveStreamOffsetAcrossVBRSkew() async throws {
        let chunks = 20
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let source = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4
        )
        let session = try PrefetchSession(
            token: "vbr-stream-\(UUID().uuidString)",
            source: source
        )

        let streamStart = chunkSize * 12
        let streamEnd = chunkSize * Int64(chunks) - 1
        let (_, body) = try await session.makeResponse(rangeHeader: "bytes=\(streamStart)-\(streamEnd)")

        var iterator = body.makeAsyncIterator()
        let firstSlice = try await iterator.next()
        XCTAssertEqual(firstSlice?.count, Int(chunkSize))

        // 模拟 VBR 偏移差异：时间比例估算在 chunk 2 (0.10)，真实流在 chunk 12+
        let estimatedFraction = 2.0 / Double(chunks)
        session.notePlayhead(fraction: estimatedFraction, duration: 100.0)

        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            let span = session.cacheSpan()
            return span.startFraction <= estimatedFraction && span.endFraction >= estimatedFraction + 0.3
        }

        let span = session.cacheSpan()
        XCTAssertLessThanOrEqual(span.startFraction, estimatedFraction)
        XCTAssertGreaterThanOrEqual(span.endFraction, estimatedFraction + 0.3)

        let fetchesBeforeRead = await source.fetchCount
        let (_, tailBody) = try await session.makeResponse(
            rangeHeader: "bytes=\(chunkSize * 18)-\(chunkSize * 19 - 1)"
        )
        let tailData = try await collect(tailBody)
        XCTAssertEqual(tailData.count, Int(chunkSize))
        let fetchesAfterRead = await source.fetchCount
        XCTAssertEqual(fetchesAfterRead, fetchesBeforeRead)

        await session.cleanup()
    }

    func testNewStreamCreatedBeforeAsyncJumpNotePlayheadRemainsTracked() async throws {
        let chunks = 24
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let source = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4
        )
        let session = try PrefetchSession(
            token: "new-stream-jump-\(UUID().uuidString)",
            source: source
        )

        // 先在 0.10 处建立旧流并让 notePlayhead 记录它
        let oldStart = chunkSize * 2
        let oldEnd = chunkSize * Int64(chunks) - 1
        let (_, oldBody) = try await session.makeResponse(rangeHeader: "bytes=\(oldStart)-\(oldEnd)")
        var oldIter = oldBody.makeAsyncIterator()
        _ = try await oldIter.next()
        session.notePlayhead(fraction: 2.0 / Double(chunks), duration: 100.0)

        // Seek 到后半段：播放器先打开新流并交付首个 chunk，然后异步的 notePlayhead(0.75) 才到达
        let newStart = chunkSize * 16
        let (_, newBody) = try await session.makeResponse(rangeHeader: "bytes=\(newStart)-\(oldEnd)")
        var newIter = newBody.makeAsyncIterator()
        let firstNewChunk = try await newIter.next()
        XCTAssertEqual(firstNewChunk?.count, Int(chunkSize))

        let jumpedFraction = 0.75
        session.notePlayhead(fraction: jumpedFraction, duration: 100.0)

        // 继续从同一新流消费下一个 chunk（落在 chunk 17，而估算位置 0.75 * 24 = chunk 18）
        let secondNewChunk = try await newIter.next()
        XCTAssertEqual(secondNewChunk?.count, Int(chunkSize))

        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            let span = session.cacheSpan()
            return span.startFraction <= jumpedFraction && span.endFraction >= jumpedFraction + 0.2
        }

        let span = session.cacheSpan()
        XCTAssertLessThanOrEqual(span.startFraction, jumpedFraction)
        XCTAssertGreaterThanOrEqual(span.endFraction, jumpedFraction + 0.2)

        await session.cleanup()
    }

    func testAheadFillCoalescesFarForwardChunksIntoMultiChunkBatch() async throws {
        let chunks = 16
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let source = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4
        )
        let session = try PrefetchSession(
            token: "coalesce-\(UUID().uuidString)",
            source: source
        )

        session.notePlayhead(fraction: 0, duration: 20.0)
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            session.cacheSpan().endFraction >= 0.99
        }

        // 前 4 个 chunk 走单块（4 次）+ 后 12 个 chunk 按最多 4 块合并（3 次）= 7 次请求（远小于 16 次）
        let fetchCount = await source.fetchCount
        XCTAssertLessThanOrEqual(fetchCount, 9)
        let ranges = await source.fetchedRanges
        let nearRanges = ranges.filter { $0.lowerBound < chunkSize * 4 }
        XCTAssertEqual(nearRanges.count, 4)
        XCTAssertTrue(nearRanges.allSatisfy { ($0.upperBound - $0.lowerBound + 1) == chunkSize })
        let hasMultiChunkBatch = ranges.contains { ($0.upperBound - $0.lowerBound + 1) > chunkSize }
        XCTAssertTrue(hasMultiChunkBatch)

        let (_, tailBody) = try await session.makeResponse(
            rangeHeader: "bytes=\(chunkSize * 10)-\(chunkSize * 12 - 1)"
        )
        let tailData = try await collect(tailBody)
        XCTAssertEqual(tailData.count, Int(chunkSize * 2))
        let fetchCountAfterHit = await source.fetchCount
        XCTAssertEqual(fetchCountAfterHit, fetchCount)

        await session.cleanup()
    }

    func testBatchFetchSurvivesAheadCancellationWhileBodyConsumesAndCancelsOnLastRelease() async throws {
        let chunks = 16
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let fetchGate = TestAsyncGate()
        let source = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4,
            fetchGate: fetchGate,
            fetchGateMinOffset: chunkSize * 4
        )
        let session = try PrefetchSession(
            token: "batch-cancel-\(UUID().uuidString)",
            source: source
        )

        // 前 4 个单块快速通过，进入 chunk 4..7 的合并批次时精准被 fetchGate 拦截
        session.notePlayhead(fraction: 0, duration: 20.0)
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            await source.fetchedRanges.contains { ($0.upperBound - $0.lowerBound + 1) > chunkSize }
        }
        let rangesSnapshot = await source.fetchedRanges
        let batchRange = try XCTUnwrap(
            rangesSnapshot.first { ($0.upperBound - $0.lowerBound + 1) > chunkSize }
        )
        let batchMidStart = batchRange.lowerBound + chunkSize

        // bodyStream 订阅该合并批次中间的某一个 chunk
        var body: AsyncThrowingStream<Data, Error>? = try await session.makeResponse(
            rangeHeader: "bytes=\(batchMidStart)-\(batchMidStart + 1_023)"
        ).1
        let bodyConsumer = Task {
            guard let stream = body else { return 0 }
            var total = 0
            for try await slice in stream {
                total += slice.count
            }
            return total
        }

        // 触发大跨度前跳使 ahead 放弃旧区间，但由于 bodyStream 仍在等批次子块，batchTask 应保持存活
        session.notePlayhead(fraction: 0.9, duration: 20.0)
        try await Task.sleep(nanoseconds: 50_000_000)
        let cancelledBeforeBodyDrops = await source.cancelledFetchCount
        let activeBeforeBodyDrops = await source.activeFetchCount
        XCTAssertGreaterThan(activeBeforeBodyDrops, 0)
        XCTAssertEqual(cancelledBeforeBodyDrops, 0)

        // 放行并断开 bodyConsumer 后再测试全取消链路：先放行当前门以完成其余任务，再另建全取消场景
        bodyConsumer.cancel()
        body = nil
        _ = try? await bodyConsumer.value
        await fetchGate.open()
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            await source.activeFetchCount == 0
        }
        await session.cleanup()

        // 验证无任何其他订阅者时，ahead 被 cleanup 取消会立即取消在途合并 batchTask
        let blockedSource = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4,
            fetchDelayNanoseconds: 10_000_000_000,
            fetchDelayMinOffset: chunkSize * 4
        )
        let blockedSession = try PrefetchSession(
            token: "batch-all-cancel-\(UUID().uuidString)",
            source: blockedSource,
            cleanupDrainTimeout: .milliseconds(200)
        )
        blockedSession.notePlayhead(fraction: 0, duration: 20.0)
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            await blockedSource.fetchedRanges.contains { ($0.upperBound - $0.lowerBound + 1) > chunkSize }
        }
        await blockedSession.cleanup()
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            let cancelled = await blockedSource.cancelledFetchCount
            let active = await blockedSource.activeFetchCount
            return cancelled >= 1 && active == 0
        }
    }

    func testInitialStreamAlignmentSkipsLookbehindAndJumpResetsIt() async throws {
        let chunks = 40
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let source = FakePrefetchByteSource(
            totalSize: chunkSize * Int64(chunks),
            pipelineDepth: 4
        )
        let session = try PrefetchSession(
            token: "align-skip-lookbehind-\(UUID().uuidString)",
            source: source
        )

        // 先打开一条长流并交付 >= 256 KiB，建立 activeStreamCursorOffset（位于 chunk 21~22）
        let streamStart = chunkSize * 20
        let streamEnd = chunkSize * Int64(chunks) - 1
        let (_, body) = try await session.makeResponse(rangeHeader: "bytes=\(streamStart)-\(streamEnd)")
        var iterator = body.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first?.count, Int(chunkSize))

        // 初次通知 playhead（已有活跃长流）：应跳过 chunk 20 之前的 lookbehind，直拉前向到结尾 (0.5 + 18/40 = 0.95)
        session.notePlayhead(fraction: 0.5, duration: 120.0)
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            session.cacheSpan().endFraction >= 0.94
        }
        let initialRanges = await source.fetchedRanges
        XCTAssertFalse(initialRanges.contains { $0.lowerBound < streamStart })

        // 发生大跨度回退 Seek 到 chunk 8（lookbehind = 15/120 * 40 = 5 chunks -> chunk 3..8）：应重置对齐标志并补齐 lookbehind
        session.notePlayhead(fraction: 8.0 / Double(chunks), duration: 120.0)
        try await waitUntil(timeoutNanoseconds: 2_000_000_000) {
            let starts = await source.fetchedStarts
            return starts.contains(chunkSize * 4)
        }
        await session.cleanup()
    }

    func testNonAlignedForwardBudgetAllowsConcurrentFullChunkBodyRead() async throws {
        // totalSize 不是 chunkSize 整数倍，且 budget 按时间算也会落在某块内部；验证全块对齐与并发读不抛 badResponse
        let chunkSize = Int64(PrefetchConfig.chunkSize)
        let totalSize = chunkSize * 12 + 123_456
        let fetchDelay: UInt64 = 30_000_000
        let source = FakePrefetchByteSource(
            totalSize: totalSize,
            pipelineDepth: 4,
            fetchDelayNanoseconds: fetchDelay
        )
        let session = try PrefetchSession(
            token: "non-aligned-\(UUID().uuidString)",
            source: source
        )

        session.notePlayhead(fraction: 0.25, duration: 60.0)
        try await Task.sleep(nanoseconds: 15_000_000)

        let bodyStart = chunkSize * 6
        let bodyEnd = min(totalSize - 1, bodyStart + chunkSize * 4 - 1)
        let (_, body) = try await session.makeResponse(rangeHeader: "bytes=\(bodyStart)-\(bodyEnd)")
        let collected = try await collect(body)
        XCTAssertEqual(collected.count, Int(bodyEnd - bodyStart + 1))

        await session.cleanup()
    }

    private func collect(
        _ stream: AsyncThrowingStream<Data, Error>
    ) async throws -> Data {
        var result = Data()
        for try await chunk in stream {
            result.append(chunk)
        }
        return result
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        condition: @escaping () async -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !(await condition()) {
            if DispatchTime.now().uptimeNanoseconds - start > timeoutNanoseconds {
                XCTFail("Timed out waiting for asynchronous condition")
                return
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

private actor FakePrefetchByteSource: PrefetchByteSource {
    nonisolated let pipelineDepth: Int

    private let totalSize: Int64
    private let probeGate: TestAsyncGate?
    private let fetchGate: TestAsyncGate?
    private let fetchGateMinOffset: Int64
    private let closeGate: TestAsyncGate?
    private let fetchDelayNanoseconds: UInt64
    private let fetchDelayMinOffset: Int64
    private var probeFailuresRemaining: Int

    private(set) var probeCount = 0
    private(set) var fetchCount = 0
    private(set) var cancelledFetchCount = 0
    private(set) var fetchedStarts: [Int64] = []
    private(set) var fetchedRanges: [ClosedRange<Int64>] = []
    private(set) var maximumActiveFetches = 0
    private(set) var closeStarted = false
    private(set) var isClosed = false
    private var activeFetches = 0

    var activeFetchCount: Int {
        activeFetches
    }

    init(
        totalSize: Int64,
        pipelineDepth: Int,
        probeGate: TestAsyncGate? = nil,
        fetchGate: TestAsyncGate? = nil,
        fetchGateMinOffset: Int64 = 0,
        closeGate: TestAsyncGate? = nil,
        fetchDelayNanoseconds: UInt64 = 0,
        fetchDelayMinOffset: Int64 = 0,
        probeFailuresBeforeSuccess: Int = 0
    ) {
        self.totalSize = totalSize
        self.pipelineDepth = pipelineDepth
        self.probeGate = probeGate
        self.fetchGate = fetchGate
        self.fetchGateMinOffset = fetchGateMinOffset
        self.closeGate = closeGate
        self.fetchDelayNanoseconds = fetchDelayNanoseconds
        self.fetchDelayMinOffset = fetchDelayMinOffset
        self.probeFailuresRemaining = probeFailuresBeforeSuccess
    }

    func probeTotalSize() async throws -> Int64 {
        probeCount += 1
        if let probeGate {
            await probeGate.wait()
        }
        if probeFailuresRemaining > 0 {
            probeFailuresRemaining -= 1
            throw PrefetchError.unknownSize
        }
        return totalSize
    }

    func data(forInclusiveRange range: ClosedRange<Int64>) async throws -> Data {
        fetchCount += 1
        fetchedStarts.append(range.lowerBound)
        fetchedRanges.append(range)
        activeFetches += 1
        maximumActiveFetches = max(maximumActiveFetches, activeFetches)
        defer { activeFetches -= 1 }

        if let fetchGate, range.lowerBound >= fetchGateMinOffset {
            await fetchGate.wait()
        }
        do {
            if fetchDelayNanoseconds > 0, range.lowerBound >= fetchDelayMinOffset {
                try await Task.sleep(nanoseconds: fetchDelayNanoseconds)
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            cancelledFetchCount += 1
            throw CancellationError()
        }

        let count = Int(range.upperBound - range.lowerBound + 1)
        return Data(repeating: UInt8(truncatingIfNeeded: range.lowerBound), count: count)
    }

    func close() async {
        closeStarted = true
        if let closeGate {
            await closeGate.wait()
        }
        isClosed = true
    }
}

private actor TestAsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }
}

private final class StreamingURLProtocolState: @unchecked Sendable {
    let statusCode: Int
    let contentRange: String?

    private let lock = NSLock()
    private var stopped = false
    private var byteCount = 0

    init(statusCode: Int = 200, contentRange: String? = nil) {
        self.statusCode = statusCode
        self.contentRange = contentRange
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    var deliveredByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return byteCount
    }

    func markStopped() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func recordDelivery(count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return false }
        byteCount += count
        return true
    }
}

private final class StreamingURLProtocol: URLProtocol {
    nonisolated(unsafe) static var state: StreamingURLProtocolState?

    private let queue = DispatchQueue(label: "com.vanmo.tests.streaming-url-protocol")

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let state = Self.state,
              let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: state.statusCode,
                  httpVersion: nil,
                  headerFields: state.contentRange.map { ["Content-Range": $0] }
              ) else {
            client?.urlProtocol(self, didFailWithError: PrefetchError.badResponse)
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        queue.async { [weak self] in
            guard let self else { return }
            for _ in 0..<1_024 {
                guard state.recordDelivery(count: 256) else { return }
                self.client?.urlProtocol(self, didLoad: Data(repeating: 0xAB, count: 256))
                Thread.sleep(forTimeInterval: 0.001)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        Self.state?.markStopped()
    }
}

private final class FlakyURLProtocolState: @unchecked Sendable {
    let failuresBeforeSuccess: Int
    let failureCode: Int
    let httpStatusCode: Int?
    private let lock = NSLock()
    private var attempts = 0

    init(failuresBeforeSuccess: Int, failureCode: Int = NSURLErrorTimedOut, httpStatusCode: Int? = nil) {
        self.failuresBeforeSuccess = failuresBeforeSuccess
        self.failureCode = failureCode
        self.httpStatusCode = httpStatusCode
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    func nextAttempt() -> Int {
        lock.lock()
        defer { lock.unlock() }
        attempts += 1
        return attempts
    }
}

private final class FlakyURLProtocol: URLProtocol {
    nonisolated(unsafe) static var state: FlakyURLProtocolState?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let state = Self.state, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: PrefetchError.badResponse)
            return
        }
        let attempt = state.nextAttempt()
        if attempt <= state.failuresBeforeSuccess {
            if let status = state.httpStatusCode,
               let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: state.failureCode))
            return
        }

        let payload = Data(repeating: 0x5A, count: 256)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: nil,
            headerFields: [
                "Content-Range": "bytes 0-255/1024",
                "Content-Length": "256"
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LocalRangeHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let payload: Data
    private let queue = DispatchQueue(label: "com.vanmo.tests.local-range-http")

    init(payload: Data) throws {
        self.payload = payload
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        self.listener = try NWListener(using: params, on: .any)
    }

    func start() async throws -> URL {
        final class ResumeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private let continuation: CheckedContinuation<URL, Error>

            init(_ continuation: CheckedContinuation<URL, Error>) {
                self.continuation = continuation
            }

            func finish(_ result: Result<URL, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let box = ResumeBox(cont)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let port = self.listener.port?.rawValue ?? 0
                    box.finish(.success(URL(string: "http://127.0.0.1:\(port)/movie.mkv")!))
                case .failed(let error):
                    box.finish(.failure(error))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let lines = text.components(separatedBy: "\r\n")
            let first = lines.first ?? ""
            let isHead = first.hasPrefix("HEAD ")
            let total = self.payload.count

            var rangeHeader: String?
            for line in lines where line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            }

            if isHead {
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(header.utf8), completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            var start = 0
            var end = total - 1
            if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
                let spec = rh.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if spec.count == 2, let s = Int(spec[0]) {
                    start = max(0, s)
                    if !spec[1].isEmpty, let e = Int(spec[1]) {
                        end = min(total - 1, e)
                    }
                }
            }
            let slice = self.payload.subdata(in: start..<(end + 1))
            let header = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(end)/\(total)\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
            var full = Data(header.utf8)
            full.append(slice)
            conn.send(content: full, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}
