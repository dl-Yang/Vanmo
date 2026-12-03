import Foundation
import Network

public struct PrefetchRegistration {
    public let url: URL
    public let token: String
}

/// 本地 HTTP 代理：将远程 URL 映射为 `http://127.0.0.1:<port>/stream/<token>`。
public actor PrefetchProxy {
    public static let shared = PrefetchProxy()

    private nonisolated static let listenerQueue = DispatchQueue(label: "com.vanmo.prefetch.listener")
    private nonisolated static let connectionQueue = DispatchQueue(label: "com.vanmo.prefetch.connections")

    private var sessions: [String: PrefetchSession] = [:]
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var listenerStartTask: Task<UInt16, Error>?

    private init() {}

    public func register(
        originalURL: URL,
        headerProvider: (() async -> [String: String])? = nil
    ) async -> PrefetchRegistration? {
        let port: UInt16
        do {
            port = try await startListenerIfNeeded()
        } catch {
            VanmoLogger.prefetch.error("[Prefetch] listener start failed: \(error.localizedDescription)")
            return nil
        }

        let token = UUID().uuidString
        guard let session = try? PrefetchSession(token: token, originalURL: originalURL, headerProvider: headerProvider) else {
            return nil
        }

        sessions[token] = session

        var comp = URLComponents()
        comp.scheme = "http"
        comp.host = "127.0.0.1"
        comp.port = Int(port)
        comp.path = PrefetchConfig.streamPathPrefix + token

        guard let url = comp.url else {
            await unregister(token: token)
            return nil
        }

        let source: String
        if originalURL.usesSMBScheme {
            source = "smb"
        } else if originalURL.usesFTPScheme {
            source = "ftp"
        } else if originalURL.usesSFTPScheme {
            source = "sftp"
        } else {
            source = "http"
        }
        VanmoLogger.prefetch.info("[Prefetch] registered session token=\(token.prefix(8))… port=\(port) source=\(source)")
        return PrefetchRegistration(url: url, token: token)
    }

    public func notePlayhead(token: String, fraction: Double, duration: TimeInterval) {
        sessions[token]?.notePlayhead(fraction: fraction, duration: duration)
    }

    public func cacheSpan(for token: String) -> MediaCacheSpan {
        sessions[token]?.cacheSpan() ?? .empty
    }

    public func unregister(token: String) async {
        let session = sessions[token]
        sessions[token] = nil
        await session?.cleanup()
        VanmoLogger.prefetch.info("[Prefetch] unregistered token=\(token.prefix(8))…")
    }

    // MARK: - Listener

    private func startListenerIfNeeded() async throws -> UInt16 {
        if let boundPort {
            return boundPort
        }
        if let listenerStartTask {
            return try await listenerStartTask.value
        }

        let task = Task<UInt16, Error> {
            try await self.performStartListener()
        }
        listenerStartTask = task

        do {
            let port = try await task.value
            listenerStartTask = nil
            return port
        } catch {
            listenerStartTask = nil
            throw error
        }
    }

    private func performStartListener() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true

            let nwListener: NWListener
            do {
                nwListener = try NWListener(using: parameters, on: NWEndpoint.Port.any)
            } catch {
                cont.resume(throwing: error)
                return
            }

            final class ResumeGate: @unchecked Sendable {
                var resumed = false
                let lock = NSLock()
                func tryResume(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    body()
                }
            }
            let gate = ResumeGate()

            nwListener.stateUpdateHandler = { [weak nwListener] state in
                guard let nwListener else { return }
                switch state {
                case .ready:
                    gate.tryResume {
                        guard let portValue = nwListener.port?.rawValue else {
                            cont.resume(throwing: PrefetchError.listenerFailed)
                            return
                        }
                        Task {
                            await self.storeListener(nwListener, port: portValue)
                            VanmoLogger.prefetch.info("[Prefetch] listener ready on port \(portValue)")
                            cont.resume(returning: portValue)
                        }
                    }
                case .failed(let error):
                    gate.tryResume {
                        cont.resume(throwing: error)
                    }
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { connection in
                connection.start(queue: Self.connectionQueue)
                Task {
                    await Self.handleIncoming(connection)
                }
            }

            nwListener.start(queue: Self.listenerQueue)
        }
    }

    private func storeListener(_ nwListener: NWListener, port: UInt16) {
        listener = nwListener
        boundPort = port
    }

    // MARK: - Connections

    private func prepareResponse(
        token: String,
        rangeHeader: String?
    ) async throws -> (Data, AsyncThrowingStream<Data, Error>)? {
        guard let session = sessions[token] else {
            return nil
        }
        return try await session.makeResponse(rangeHeader: rangeHeader)
    }

    private nonisolated static func handleIncoming(_ connection: NWConnection) async {
        final class StreamCancellationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<Void, Never>?
            private var cancelled = false

            func attach(_ task: Task<Void, Never>) {
                lock.lock()
                self.task = task
                let shouldCancel = cancelled
                lock.unlock()
                if shouldCancel {
                    task.cancel()
                }
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let task = self.task
                lock.unlock()
                task?.cancel()
            }
        }

        let box = StreamCancellationBox()
        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                box.cancel()
            default:
                break
            }
        }

        let transferTask = Task<Void, Never> {
            var disconnectWatcher: Task<Void, Never>?
            defer {
                disconnectWatcher?.cancel()
                connection.stateUpdateHandler = nil
                connection.cancel()
            }

            do {
                let headerOnly = try await readHTTPHeader(on: connection)
                guard let parsed = HTTPProtocolHandler.parseRequest(headerOnly) else {
                    try await send(connection, HTTPProtocolHandler.build400())
                    return
                }

                guard parsed.method.uppercased() == "GET" else {
                    try await send(connection, HTTPProtocolHandler.build400())
                    return
                }

                guard let token = HTTPProtocolHandler.streamToken(from: parsed.path) else {
                    try await send(connection, HTTPProtocolHandler.build400())
                    return
                }

                guard let (header, body) = try await PrefetchProxy.shared.prepareResponse(
                    token: token,
                    rangeHeader: parsed.headers["range"]
                ) else {
                    VanmoLogger.prefetch.error("[Prefetch] handleIncoming 404 session not found token=\(token.prefix(8)) path=\(parsed.path)")
                    try await send(connection, HTTPProtocolHandler.build404())
                    return
                }

                try await send(connection, header)

                // 客户端（FFmpeg）读取完需要的头/seek片段后会直接关闭 socket。
                // 挂一个轻量 receive 监听对端 EOF，立刻中止还在等远端回源的 body 消费。
                disconnectWatcher = Task {
                    while !Task.isCancelled {
                        do {
                            let extra = try await receiveOnce(on: connection)
                            if extra.isEmpty { break }
                        } catch {
                            break
                        }
                    }
                    if !Task.isCancelled {
                        box.cancel()
                    }
                }

                for try await chunk in body {
                    try Task.checkCancellation()
                    try await send(connection, chunk)
                }
            } catch is CancellationError {
                // 客户端断开或会话注销属于预期行为
            } catch {
                if Self.isExpectedDisconnect(error) {
                    VanmoLogger.prefetch.debug("[Prefetch] handleIncoming connection ended: \(error.localizedDescription)")
                } else {
                    VanmoLogger.prefetch.error("[Prefetch] handleIncoming connection ended: \(error.localizedDescription)")
                }
            }
        }

        box.attach(transferTask)
        await transferTask.value
    }

    private nonisolated static func isExpectedDisconnect(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case PrefetchError.connectionClosed = error { return true }
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return code == .ENOTCONN || code == .ECANCELED || code == .ECONNRESET || code == .EPIPE
        }
        return false
    }

    // MARK: - NW helpers

    private nonisolated static func readHTTPHeader(on connection: NWConnection) async throws -> Data {
        var buffer = Data()
        while true {
            let chunk = try await receiveOnce(on: connection)
            if chunk.isEmpty {
                throw PrefetchError.connectionClosed
            }
            buffer.append(chunk)
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                if let r = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    return Data(buffer[..<r.lowerBound])
                }
                return buffer
            }
            if buffer.count > 256 * 1024 {
                throw PrefetchError.badRequest
            }
        }
    }

    private nonisolated static func receiveOnce(on connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                if let error {
                    cont.resume(throwing: error)
                    return
                }
                cont.resume(returning: data ?? Data())
            }
        }
    }

    private nonisolated static func send(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }
}
