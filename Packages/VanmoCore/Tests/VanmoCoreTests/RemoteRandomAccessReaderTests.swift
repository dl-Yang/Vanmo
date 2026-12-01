import Foundation
import XCTest
@testable import VanmoCore

final class RemoteRandomAccessReaderTests: XCTestCase {
    func testSequentialSmallReadsCoalesceIntoSingleChunkFetch() throws {
        let payload = Data((0..<(300 * 1024)).map { UInt8($0 % 251) })
        let mock = MockPrefetchByteSource(payload: payload)
        let reader = RemoteRandomAccessReader(source: mock)
        defer { reader.close() }

        XCTAssertEqual(reader.totalSize, Int64(payload.count))

        let first = try reader.read(at: 0, count: 4096)
        let second = try reader.read(at: 4096, count: 8192)
        let third = try reader.read(at: 16384, count: 1024)

        XCTAssertEqual(first, payload.subdata(in: 0..<4096))
        XCTAssertEqual(second, payload.subdata(in: 4096..<12288))
        XCTAssertEqual(third, payload.subdata(in: 16384..<17408))
        XCTAssertEqual(mock.rangeCallCount, 1, "consecutive reads inside 256KiB window must hit the cache")
    }

    func testReadPastEOFReturnsEmptyData() throws {
        let payload = Data(repeating: 0x5A, count: 1024)
        let mock = MockPrefetchByteSource(payload: payload)
        let reader = RemoteRandomAccessReader(source: mock)
        defer { reader.close() }

        let tail = try reader.read(at: 1000, count: 128)
        XCTAssertEqual(tail.count, 24)

        let eof = try reader.read(at: 1024, count: 128)
        XCTAssertTrue(eof.isEmpty)
    }

    func testCrossChunkBoundaryReadReturnsExactBytes() throws {
        let payload = Data((0..<(320 * 1024)).map { UInt8($0 & 0xFF) })
        let mock = MockPrefetchByteSource(payload: payload)
        let reader = RemoteRandomAccessReader(source: mock)
        defer { reader.close() }

        let boundaryOffset = Int64(PrefetchConfig.chunkSize) - 128
        let span = try reader.read(at: boundaryOffset, count: 512)
        XCTAssertEqual(span, payload.subdata(in: Int(boundaryOffset)..<Int(boundaryOffset + 512)))
    }

    func testInterruptAbortsBlockedReadPromptly() throws {
        let mock = HangingPrefetchByteSource()
        let reader = RemoteRandomAccessReader(source: mock)
        defer { reader.close() }

        let expectation = expectation(description: "blocked read cancelled")
        var capturedError: Error?

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try reader.read(at: 0, count: 1024)
            } catch {
                capturedError = error
            }
            expectation.fulfill()
        }

        Thread.sleep(forTimeInterval: 0.05)
        reader.interrupt()

        wait(for: [expectation], timeout: 2.0)
        XCTAssertNotNil(capturedError)
    }

    func testSupportsRecognizesRemoteSchemesAndRejectsFile() {
        XCTAssertTrue(RemoteRandomAccessReader.supports(url: URL(string: "smb://host/share/a.mkv")!))
        XCTAssertTrue(RemoteRandomAccessReader.supports(url: URL(string: "ftp://host/a.mkv")!))
        XCTAssertTrue(RemoteRandomAccessReader.supports(url: URL(string: "sftp://host/a.mkv")!))
        XCTAssertTrue(RemoteRandomAccessReader.supports(url: URL(string: "https://example.com/a.mkv")!))
        XCTAssertFalse(RemoteRandomAccessReader.supports(url: URL(fileURLWithPath: "/tmp/a.mkv")))
    }
}

private final class MockPrefetchByteSource: PrefetchByteSource, @unchecked Sendable {
    let pipelineDepth = 1
    private let payload: Data
    private let lock = NSLock()
    private var _rangeCallCount = 0

    var rangeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _rangeCallCount
    }

    init(payload: Data) {
        self.payload = payload
    }

    func probeTotalSize() async throws -> Int64 {
        Int64(payload.count)
    }

    func data(forInclusiveRange range: ClosedRange<Int64>) async throws -> Data {
        lock.lock()
        _rangeCallCount += 1
        lock.unlock()
        let lower = max(0, Int(range.lowerBound))
        let upper = min(payload.count - 1, Int(range.upperBound))
        guard lower <= upper else { return Data() }
        return payload.subdata(in: lower..<(upper + 1))
    }

    func close() async {}
}

private final class HangingPrefetchByteSource: PrefetchByteSource, @unchecked Sendable {
    let pipelineDepth = 1

    func probeTotalSize() async throws -> Int64 {
        1_048_576
    }

    func data(forInclusiveRange range: ClosedRange<Int64>) async throws -> Data {
        try await Task.sleep(for: .seconds(30))
        return Data()
    }

    func close() async {}
}
