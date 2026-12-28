import SwiftUI
import SwiftData
import Combine
import VanmoCore

enum ConnectionStatus {
    case idle
    case connecting
    case connected
    case failed
}

struct FolderBookmarkNavigationRequest: Identifiable, Equatable {
    let id = UUID()
    let connectionId: UUID
    let path: String
    let title: String
}

struct ManualSyncSessionRequest: Identifiable {
    let id = UUID()
    let connection: SavedConnection
    let initialPath: String
    let isFirstSync: Bool
}

@MainActor
final class ConnectionsViewModel: ObservableObject {
    @Published private(set) var savedConnections: [SavedConnection] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadingMessage = "连接中..."
    @Published private(set) var librarySyncMessage: String?
    @Published private(set) var librarySyncCompletionID = 0
    @Published private(set) var activeMediaServerConnectionID: UUID?
    @Published private(set) var connectionErrorMessages: [UUID: String] = [:]
    @Published private(set) var selectedConnectionID: UUID?
    @Published private(set) var currentPath = "/"
    @Published private(set) var pathStack: [String] = []
    /// 目录路径 -> 展示名。Box/OneDrive/Google Drive 的 path 是 `/item/{id}`，直接用 lastPathComponent 会把 id 当标题。
    @Published private(set) var directoryDisplayNames: [String: String] = [:]
    @Published private(set) var files: [RemoteFile] = [] {
        didSet { refreshLibraryStates() }
    }
    /// 当前目录视频在本地媒体库中的海报 / 背景图 / 进度，键为 `RemoteFile.path`。
    @Published private(set) var libraryStates: [String: FileLibraryState] = [:]
    @Published private(set) var isBrowsingFiles = false
    @Published private(set) var epgGuide = EPGGuide(programsByChannel: [:])
    @Published private(set) var isLoadingEPG = false
    @Published private(set) var failedChannelPaths: Set<String> = []
    @Published private(set) var fileBrowserErrorMessage: String?
    @Published private(set) var pendingFolderBookmarkNavigation: FolderBookmarkNavigationRequest?
    @Published var showAddConnection = false
    @Published var showError = false
    @Published var errorMessage = ""
    @Published var pendingMissingCredentialConnection: SavedConnection?
    @Published var activeManualSyncRequest: ManualSyncSessionRequest?
    private var pendingFirstSyncRequest: ManualSyncSessionRequest?
    @Published private(set) var scanCoordinator = ScanCoordinator()
    @Published var scanToastMessage: String?

    private var connectionStatuses: [UUID: ConnectionStatus] = [:]
    private var lastSavedConnectionDigests: [SavedConnectionDigest] = []
    private var modelContext: ModelContext?
    private var didAttemptAutoReconnect = false
    private var selectedConnectionFallback: SavedConnection?
    private var isActivatingSyncedConnections = false
    private var browserService: RemoteFileService?
    private var browserServiceConnectionID: UUID?
    private var epgLoadID: UUID?
    /// 仅 localFolder 用：保留正在持有 security-scoped access 的 service 实例，
    /// 让 App 生命周期内 file:// URL 始终可读，避免播放时权限失效。
    private var activeLocalServices: [UUID: LocalFolderService] = [:]

    private static let activeMediaServerKey = "activeMediaServerConnectionID"

    private struct SavedConnectionDigest: Equatable {
        let id: UUID
        let name: String
        let typeRawValue: String
        let host: String
        let port: Int
        let path: String?
        let username: String?
        let accountKey: String?
        let bookmarkData: Data?
        let lastConnectedAt: Date?
        let lastSyncedAt: Date?
        let addedAt: Date
        let updatedAt: Date
        let isFavorite: Bool
        let deletedAt: Date?
        let lastModifiedDeviceId: String?

        init(_ connection: SavedConnection) {
            id = connection.id
            name = connection.name
            typeRawValue = connection.typeRawValue
            host = connection.host
            port = connection.port
            path = connection.path
            username = connection.username
            accountKey = connection.accountKey
            bookmarkData = connection.bookmarkData
            lastConnectedAt = connection.lastConnectedAt
            lastSyncedAt = connection.lastSyncedAt
            addedAt = connection.addedAt
            updatedAt = connection.updatedAt
            isFavorite = connection.isFavorite
            deletedAt = connection.deletedAt
            lastModifiedDeviceId = connection.lastModifiedDeviceId
        }
    }

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.activeMediaServerKey),
           let id = UUID(uuidString: raw) {
            activeMediaServerConnectionID = id
        }
    }

    func setModelContext(_ context: ModelContext) {
        self.modelContext = context
        configureMediaProbeQueue(context: context)
    }

    private func configureMediaProbeQueue(context: ModelContext) {
        MediaProbeBootstrap.configure()
        Task {
            await MediaProbeQueue.shared.setURLResolver { item in
                try await Self.resolveProbeURL(for: item, context: context)
            }
            await MediaProbeQueue.shared.setHeaderResolver { connectionId in
                await Self.streamingHeaderProvider(connectionId: connectionId, context: context)
            }
            await VideoThumbnailQueue.shared.setURLResolver { item in
                try await Self.resolveProbeURL(for: item, context: context)
            }
            await VideoThumbnailQueue.shared.setHeaderResolver { connectionId in
                await Self.streamingHeaderProvider(connectionId: connectionId, context: context)
            }
            await VideoThumbnailQueue.shared.setOfficialPosterResolver { connectionId, path in
                await Self.officialPoster(connectionId: connectionId, path: path, context: context)
            }
        }
    }

    private static func resolveProbeURL(for item: MediaItem, context: ModelContext) async throws -> URL {
        if !PlaybackURLResolver.isPlaceholder(item.fileURL) {
            return item.fileURL
        }
        guard let connectionId = item.sourceConnectionId else {
            throw NetworkError.invalidURL
        }
        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        let connection: SavedConnection? = await MainActor.run {
            try? context.fetch(descriptor).first
        }
        guard let connection else {
            throw NetworkError.notConnected
        }
        let service = RemoteServiceFactory.create(for: connection.type)
        let password = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
        try await service.connect(config: ConnectionConfig(from: connection, password: password))
        defer { Task { await service.disconnect() } }
        return try await PlaybackURLResolver.resolvePlaybackURL(item: item, service: service)
    }

    private static func streamingHeaderProvider(
        connectionId: UUID,
        context: ModelContext
    ) async -> (() async -> [String: String])? {
        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        let connection: SavedConnection? = await MainActor.run {
            try? context.fetch(descriptor).first
        }
        guard let connection else { return nil }
        return StreamingRequestHeaders.provider(for: connection.type, connectionId: connectionId)
    }

    private static func officialPoster(
        connectionId: UUID,
        path: String,
        context: ModelContext
    ) async -> ThumbnailOfficialPoster {
        let descriptor = FetchDescriptor<SavedConnection>(
            predicate: #Predicate { $0.id == connectionId }
        )
        let connection: SavedConnection? = await MainActor.run {
            try? context.fetch(descriptor).first
        }
        guard let connection else { return .useKeyframe }
        let password = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
        return await OfficialPosterSource.resolve(
            type: connection.type,
            connectionId: connection.id,
            path: path,
            password: password
        )
    }

    private func isMediaServer(_ type: ConnectionType) -> Bool {
        type == .emby || type == .jellyfin || type == .plex
    }

    private func persistActiveMediaServerID() {
        if let id = activeMediaServerConnectionID {
            UserDefaults.standard.set(id.uuidString, forKey: Self.activeMediaServerKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.activeMediaServerKey)
        }
    }

    /// 兼容旧版本的最近媒体服务器记录；媒体库展示不再依赖单一 active server。
    private func setActiveMediaServer(_ connection: SavedConnection) {
        activeMediaServerConnectionID = connection.id
        persistActiveMediaServerID()
    }

    func connectionStatus(for connection: SavedConnection) -> ConnectionStatus {
        connectionStatuses[connection.id] ?? .idle
    }

    func connectionErrorMessage(for connection: SavedConnection) -> String? {
        connectionErrorMessages[connection.id]
    }

    var selectedConnection: SavedConnection? {
        guard let selectedConnectionID else { return nil }
        return savedConnections.first { $0.id == selectedConnectionID }
            ?? selectedConnectionFallback
    }

    var canBookmarkFoldersInSelectedConnection: Bool {
        guard let selectedConnection else { return false }
        switch selectedConnection.type {
        case .localFolder, .smb, .webdav, .alist, .fnos:
            return true
        case .googleDrive, .oneDrive, .box, .pCloudDrive, .yandexDisk, .baiduNetdisk:
            return true
        default:
            return false
        }
    }

    func loadSavedConnections() async {
        guard let context = modelContext else { return }
        do {
            let descriptor = FetchDescriptor<SavedConnection>(
                sortBy: [SortDescriptor(\.lastConnectedAt, order: .reverse)]
            )
            let hiddenIDs = ConnectionVisibility.hiddenConnectionIDs(in: context)
            let visible = ConnectionVisibility.visibleConnections(
                from: try context.fetch(descriptor),
                hiddenIDs: hiddenIDs
            )
            let nextConnections = ConnectionIdentity.hideDuplicates(visible, in: context)
            let nextDigests = nextConnections.map(SavedConnectionDigest.init)
            if nextDigests != lastSavedConnectionDigests {
                lastSavedConnectionDigests = nextDigests
                savedConnections = nextConnections
            }
            await reconcileActiveMediaServer()
            reconcileSelectedConnection()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    func loadSelectedConnectionRootIfNeeded() async {
        guard !savedConnections.isEmpty else {
            resetFileBrowser()
            return
        }
        guard files.isEmpty, fileBrowserErrorMessage == nil else { return }
        await loadDirectory(path: "/")
    }

    /// 应用启动时尝试自动重连最近一次成功连接过的服务。
    /// 在整个 App 生命周期内只会触发一次。失败时静默处理，不打扰用户。
    func attemptAutoReconnectIfNeeded() async {
        guard !didAttemptAutoReconnect else { return }
        didAttemptAutoReconnect = true

        if savedConnections.isEmpty {
            await loadSavedConnections()
        }

        // 优先恢复所有本地文件夹的 security-scoped access，让媒体库里的本地视频
        // 在 App 启动后无需用户重新进入L10n.tr("连接")页就能直接播放。
        await restoreLocalFolderAccess()

        // 优先重连上次激活的媒体服务器；否则回退到 lastConnectedAt 最近的连接。
        let target: SavedConnection?
        if let activeID = activeMediaServerConnectionID,
           let active = savedConnections.first(where: { $0.id == activeID }) {
            target = active
        } else {
            // savedConnections 已按 lastConnectedAt 倒序排列。
            target = savedConnections.first(where: { $0.lastConnectedAt != nil })
        }

        guard let target else {
            VanmoLogger.network.info("[Connections] Auto-reconnect skipped: no previous connection")
            return
        }

        guard UserDefaults.standard.object(forKey: "library.autoScan") as? Bool ?? true else {
            VanmoLogger.network.info("[Connections] Auto-reconnect skipped: library.autoScan disabled")
            return
        }

        VanmoLogger.network.info("[Connections] Auto-reconnect to \(target.name)")
        await connectAndScan(target, showErrorAlert: false)
    }

    /// 仅打开本地文件夹的 bookmark 并保持 access，不触发扫描。
    private func restoreLocalFolderAccess() async {
        for connection in savedConnections where connection.type == .localFolder {
            guard activeLocalServices[connection.id] == nil else { continue }
            guard connection.bookmarkData != nil else { continue }

            let service = LocalFolderService()
            let config = ConnectionConfig(from: connection)
            do {
                try await service.connect(config: config)
                activeLocalServices[connection.id] = service
                VanmoLogger.network.info("[Connections] Restored local access: \(connection.name)")
            } catch {
                VanmoLogger.network.error("[Connections] Restore local access failed for \(connection.name): \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func connectAndScan(
        _ connection: SavedConnection,
        showErrorAlert: Bool = true,
        forceFullScan: Bool = false,
        scanPath: String? = nil,
        isPartialScan: Bool = false
    ) async -> Bool {
        connectionStatuses[connection.id] = .connecting
        isLoading = true
        loadingMessage = forceFullScan ? "全量重扫 \(connection.name)..." : "连接到 \(connection.name)..."
        librarySyncMessage = "正在连接 \(connection.name)..."

        VanmoLogger.network.info("[Connections] Connecting to \(connection.name) (\(connection.type.rawValue)://\(connection.host):\(connection.port)) fullScan=\(forceFullScan)")

        let isLocal = connection.type == .localFolder

        do {
            let service: RemoteFileService
            if isLocal {
                if let cached = activeLocalServices[connection.id] {
                    service = cached
                } else {
                    let local = LocalFolderService()
                    let config = ConnectionConfig(from: connection)
                    try await local.connect(config: config)
                    activeLocalServices[connection.id] = local
                    service = local
                }
            } else {
                let password = try KeychainManager.shared.loadString(for: "conn_\(connection.id)")
                let config = ConnectionConfig(from: connection, password: password)
                let remote = RemoteServiceFactory.create(for: connection.type)
                try await remote.connect(config: config)
                service = remote
            }

            connectionStatuses[connection.id] = .connected
            connectionErrorMessages.removeValue(forKey: connection.id)
            connection.lastConnectedAt = Date()
            try? modelContext?.save()

            // 记录最近同步的媒体服务器用于旧版本兼容；首页会聚合所有已保存媒体服务器。
            if isMediaServer(connection.type) {
                setActiveMediaServer(connection)
            }

            guard let context = modelContext else {
                isLoading = false
                librarySyncMessage = nil
                librarySyncCompletionID += 1
                return true
            }

            let hasLocalMediaItems = ScanLibraryQueries.hasMediaItems(
                connectionId: connection.id,
                in: context
            )
            let missingPosterCount = ScanLibraryQueries.itemsMissingPosters(
                connectionId: connection.id,
                in: context
            ).count
            let shouldScanRemoteFiles = LibraryScanTrigger.shouldScanRemoteFiles(
                type: connection.type,
                scanPath: scanPath,
                hasLocalMediaItems: hasLocalMediaItems
            )
            LibraryScanDebugLog.scan(
                "decide platform=ios type=\(connection.type.rawValue) conn=\(LibraryScanDebugLog.shortID(connection.id)) hasLocal=\(hasLocalMediaItems) missingPosters=\(missingPosterCount) scanPath=\(scanPath == nil ? "nil" : "set") partial=\(isPartialScan) shouldScan=\(shouldScanRemoteFiles)"
            )

            let scanner = MediaScanner(modelContainer: context.container)
            var shouldRefreshLibrary = true
            var partialSyncNotice: String?

            if shouldScanRemoteFiles {
                loadingMessage = forceFullScan ? "全量重扫 \(connection.name)..." : L10n.tr("扫描媒体文件...")
                librarySyncMessage = L10n.tr("正在同步数据...")
            } else {
                loadingMessage = "已连接 \(connection.name)"
                librarySyncMessage = nil
                shouldRefreshLibrary = false
                enqueueMissingPostersIfNeeded(
                    connection: connection,
                    context: context,
                    platform: "ios"
                )
            }

            if let mediaServer = service as? MediaServerService,
               connection.type != .emby,
               connection.type != .jellyfin {
                let since: Date? = forceFullScan ? nil : connection.lastSyncedAt
                let syncStart = Date()
                var totalImported = 0
                for try await page in mediaServer.streamMediaItems(since: since, pageSize: 500) {
                    let inserted = try await scanner.importServerMediaItems(
                        page,
                        connectionId: connection.id,
                        in: context
                    )
                    totalImported += inserted.count
                    let message = "已同步 \(totalImported) 项..."
                    loadingMessage = message
                    librarySyncMessage = message
                }
                connection.lastSyncedAt = syncStart
                try? modelContext?.save()
            } else if connection.type != .emby && connection.type != .jellyfin, shouldScanRemoteFiles {
                let scope = LibraryScanTrigger.fileScanScope(
                    type: connection.type,
                    scanPath: scanPath,
                    isPartialScan: isPartialScan,
                    hasLocalMediaItems: hasLocalMediaItems
                )
                guard let scope else {
                    isLoading = false
                    librarySyncMessage = nil
                    if !isLocal { await service.disconnect() }
                    return true
                }
                LibraryScanDebugLog.scan("scope=\(scope.debugName) platform=ios")
                isLoading = false

                let scanResult = await performCoordinatorScan(
                    connection: connection,
                    service: service,
                    scope: scope,
                    forceFullScan: forceFullScan,
                    context: context
                )
                if scanResult.status == .completed || scanResult.status == .partial {
                    connection.lastSyncedAt = Date()
                    try? modelContext?.save()
                }
                publishScanFeedback(scanResult, showErrorAlert: showErrorAlert, partialSyncNotice: &partialSyncNotice)
                shouldRefreshLibrary = scanResult.hasLibraryChanges
            }

            // 本地文件夹保持 access，让媒体库里的视频后续可直接播放；
            // 远端协议照常释放连接。
            if !isLocal {
                await service.disconnect()
            }

            VanmoLogger.network.info("[Connections] Scan complete for \(connection.name)")
            isLoading = false
            if let partialSyncNotice {
                errorMessage = partialSyncNotice
                showError = true
            }
            librarySyncMessage = nil
            if shouldRefreshLibrary {
                librarySyncCompletionID += 1
            }
            return true
        } catch {
            VanmoLogger.network.error("[Connections] Connection failed: \(error.localizedDescription)")
            connectionStatuses[connection.id] = .failed
            connectionErrorMessages[connection.id] = error.localizedDescription
            if showErrorAlert {
                errorMessage = error.localizedDescription
                showError = true
            }
            isLoading = false
            librarySyncMessage = nil
            if connection.type.isMediaServer {
                librarySyncCompletionID += 1
            }
            return false
        }
    }

    @discardableResult
    func saveConnection(
        name: String,
        type: ConnectionType,
        host: String,
        port: Int,
        username: String?,
        password: String?,
        path: String?,
        bookmarkData: Data? = nil
    ) async -> Bool {
        let candidate = SavedConnection(
            name: name,
            type: type,
            host: host,
            port: port,
            username: username,
            path: path,
            bookmarkData: bookmarkData
        )

        do {
            try await verifyConnectionAccess(candidate, password: password)
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }

        if Task.isCancelled { return false }
        guard let context = modelContext else { return false }

        let resolved = ConnectionIdentity.resolveForSave(
            name: name,
            type: type,
            host: host,
            port: port,
            username: username,
            path: path,
            bookmarkData: bookmarkData,
            in: context
        )
        let connection = resolved.connection

        do {
            try CloudSyncedConnectionActivation.persistLocalPassword(
                password,
                for: connection,
                replaceExisting: !resolved.reused
            )
            CloudSyncCoordinator.shared.markConnectionChanged(connection)
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }

        CloudSyncCoordinator.shared.requestSync(
            reason: resolved.reused ? "connection-updated" : "connection-created",
            context: context
        )
        await loadSavedConnections()
        if let saved = savedConnections.first(where: { $0.id == connection.id }) {
            CloudSyncedConnectionActivation.markProcessed([saved.id])
            await selectConnection(saved, promptForMissingCredential: false)
            // 地址和凭据已通过；扫描失败不回退入库，也不把「无法保存」回给添加页。
            _ = await connectAndScan(saved, showErrorAlert: false)
        }
        return true
    }

    /// 先验证地址可达且凭据有效，不写入 SwiftData。
    private func verifyConnectionAccess(_ connection: SavedConnection, password: String?) async throws {
        if Task.isCancelled { throw CancellationError() }

        if connection.type == .localFolder {
            let local = LocalFolderService()
            try await local.connect(config: ConnectionConfig(from: connection))
            await local.disconnect()
            return
        }

        let config = ConnectionConfig(from: connection, password: password)
        let remote = RemoteServiceFactory.create(for: connection.type)
        try await remote.connect(config: config)
        await remote.disconnect()
        if Task.isCancelled { throw CancellationError() }
    }

    @discardableResult
    func updateConnection(
        _ connection: SavedConnection,
        name: String,
        host: String,
        port: Int,
        username: String?,
        password: String?,
        path: String?,
        bookmarkData: Data? = nil
    ) async -> Bool {
        guard let context = modelContext else { return false }

        do {
            try CloudSyncedConnectionActivation.persistLocalPassword(
                password,
                for: connection,
                replaceExisting: false
            )
        } catch {
            errorMessage = "保存密码失败: \(error.localizedDescription)"
            showError = true
            return false
        }

        connection.name = name
        connection.host = host
        connection.port = port
        connection.username = username
        connection.path = path
        connection.bookmarkData = bookmarkData
        CloudSyncCoordinator.shared.markConnectionChanged(connection)
        updateFolderBookmarkConnectionNames(for: connection.id, to: name, in: context)

        do {
            try context.save()
            CloudSyncCoordinator.shared.requestSync(reason: "connection-updated", context: context)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }

        await resetCachedServiceAfterEditing(connection)
        resetBrowserStateAfterEditing(connection)
        connectionStatuses[connection.id] = .idle
        connectionErrorMessages.removeValue(forKey: connection.id)

        let didConnect = await connectAndScan(connection)
        if didConnect {
            await loadSavedConnections()
            if selectedConnectionID == connection.id {
                await loadDirectory(path: currentPath)
            }
        }
        return didConnect
    }

    /// 发起 OAuth 网盘登录：授权成功后落地连接并进入浏览；入库须用户在目录内手动「同步当前目录」。
    @discardableResult
    func beginOAuthConnection(type: ConnectionType, name: String?) async -> Bool {
        guard type.supportsOAuthLogin else { return false }
        guard let context = modelContext else { return false }

        let credential: OAuthCredential
        do {
            credential = try await OAuthCoordinator.shared.authenticate(type: type)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }

        let displayName = (name?.isEmpty == false ? name! : type.displayName)
        let saved: (connection: SavedConnection, reused: Bool)
        do {
            saved = try await AccountBackedConnectionSave.saveOAuthConnection(
                name: displayName,
                type: type,
                credential: credential,
                in: context
            )
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        CloudSyncCoordinator.shared.requestSync(
            reason: saved.reused ? "oauth-connection-updated" : "oauth-connection-created",
            context: context
        )
        await loadSavedConnections()

        guard let row = savedConnections.first(where: { $0.id == saved.connection.id }) else {
            return false
        }
        CloudSyncedConnectionActivation.markProcessed([row.id])
        await selectConnection(row, promptForMissingCredential: false)
        return await connectAndScan(row, showErrorAlert: true)
    }

    // MARK: - Plex PIN sign-in

    /// 新建 Plex 连接：先按连接 UUID 写入 X-Plex-Token，再落库、选中并连接扫描。
    /// `name` 为空时使用 Plex 服务器名；连接凭据只进 Keychain，`SavedConnection` 与 CloudKit 不含 token。
    @discardableResult
    func savePlexConnection(
        name: String?,
        token: String,
        server: PlexServerResource,
        endpoint: PlexServerConnection,
        account: PlexAccount?
    ) async -> Bool {
        // modelContext 缺失 / 落库后取不到行都不是网络问题，用通用的连接失败文案。
        guard let context = modelContext else {
            errorMessage = L10n.tr("连接失败")
            return false
        }

        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayName = trimmedName.isEmpty ? server.name : trimmedName

        let savedResult: (connection: SavedConnection, reused: Bool)
        do {
            savedResult = try AccountBackedConnectionSave.savePlexConnection(
                name: displayName,
                serverClientIdentifier: server.clientIdentifier,
                endpointURI: endpoint.uri,
                port: endpoint.port,
                username: account?.username,
                token: token,
                alternateEndpoints: server.connections.map { (uri: $0.uri, port: $0.port) },
                in: context
            )
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
        CloudSyncCoordinator.shared.requestSync(
            reason: savedResult.reused ? "plex-connection-updated" : "plex-connection-created",
            context: context
        )

        await loadSavedConnections()
        guard let saved = savedConnections.first(where: { $0.id == savedResult.connection.id }) else {
            errorMessage = L10n.tr("连接失败")
            return false
        }
        CloudSyncedConnectionActivation.markProcessed([saved.id])
        await selectConnection(saved, promptForMissingCredential: false)
        let didConnect = await connectAndScan(saved, showErrorAlert: false)
        if !didConnect {
            errorMessage = connectionErrorMessages[saved.id] ?? L10n.tr("服务器不可达，请检查网络后重试。")
        }
        return didConnect
    }

    /// 重新登录已有 Plex 连接：更新 token、服务器地址与账号，保留连接名称和 id。
    @discardableResult
    func reloginPlexConnection(
        _ connection: SavedConnection,
        token: String,
        server: PlexServerResource,
        endpoint: PlexServerConnection,
        account: PlexAccount?
    ) async -> Bool {
        guard let context = modelContext else {
            errorMessage = L10n.tr("连接失败")
            return false
        }

        let savedResult: (connection: SavedConnection, reused: Bool)
        do {
            savedResult = try AccountBackedConnectionSave.savePlexConnection(
                name: connection.name,
                serverClientIdentifier: server.clientIdentifier,
                endpointURI: endpoint.uri,
                port: endpoint.port,
                username: account?.username,
                token: token,
                alternateEndpoints: server.connections.map { (uri: $0.uri, port: $0.port) },
                editing: connection,
                in: context
            )
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
        CloudSyncCoordinator.shared.requestSync(reason: "plex-connection-relogin", context: context)

        await resetCachedServiceAfterEditing(savedResult.connection)
        resetBrowserStateAfterEditing(savedResult.connection)
        connectionStatuses[savedResult.connection.id] = .idle
        connectionErrorMessages.removeValue(forKey: savedResult.connection.id)
        errorMessage = ""

        await loadSavedConnections()
        guard let saved = savedConnections.first(where: { $0.id == savedResult.connection.id }) else {
            errorMessage = L10n.tr("连接失败")
            return false
        }
        await selectConnection(saved, promptForMissingCredential: false)
        let didConnect = await connectAndScan(saved, showErrorAlert: false)
        if !didConnect {
            errorMessage = connectionErrorMessages[saved.id] ?? L10n.tr("服务器不可达，请检查网络后重试。")
        }
        return didConnect
    }

    /// Plex 连接的凭据是否只剩 Plex 账号 token（无本机密码）。
    /// 这种行不能弹密码输入，应走「重新登录 Plex」。
    func plexConnectionNeedsReauthentication(_ connection: SavedConnection) -> Bool {
        guard connection.type == .plex else { return false }
        if PlexCredentialStore.token(forConnectionId: connection.id) != nil {
            return false
        }
        let legacyPassword = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
        return CloudSyncedConnectionActivation.isMissingLocalPassword(legacyPassword)
    }

    /// 仅重命名已有连接（Plex 编辑页的「保存」不重新授权、不重新扫描）。
    @discardableResult
    func renameConnection(_ connection: SavedConnection, name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let context = modelContext else { return false }

        connection.name = trimmed
        CloudSyncCoordinator.shared.markConnectionChanged(connection)
        updateFolderBookmarkConnectionNames(for: connection.id, to: trimmed, in: context)

        do {
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
        CloudSyncCoordinator.shared.requestSync(reason: "connection-renamed", context: context)
        await loadSavedConnections()
        return true
    }

    /// 重新走一遍 OAuth 授权码流程，覆盖写入已有连接的凭据（用于 refresh token 失效等场景）。
    @discardableResult
    func reauthenticateOAuthConnection(_ connection: SavedConnection) async -> Bool {
        guard connection.type.supportsOAuthLogin else { return false }

        guard let context = modelContext else { return false }
        let credential: OAuthCredential
        do {
            credential = try await OAuthCoordinator.shared.authenticate(type: connection.type)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }

        let saved: (connection: SavedConnection, reused: Bool)
        do {
            saved = try await AccountBackedConnectionSave.saveOAuthConnection(
                name: connection.name,
                type: connection.type,
                credential: credential,
                editing: connection,
                in: context
            )
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        CloudSyncCoordinator.shared.requestSync(reason: "oauth-connection-updated", context: context)
        await loadSavedConnections()
        guard let row = savedConnections.first(where: { $0.id == saved.connection.id }) else {
            return false
        }
        connectionStatuses[row.id] = .idle
        connectionErrorMessages.removeValue(forKey: row.id)
        errorMessage = ""
        return await connectAndScan(row, showErrorAlert: true)
    }

    func deleteConnection(_ connection: SavedConnection) {
        let connectionId = connection.id
        scanCoordinator.cancel()
        NotificationCenter.default.post(name: .connectionLocalMediaWillDelete, object: connectionId)
        Task { @MainActor in
            await VideoThumbnailQueue.shared.cancelPending()
            await Task.yield()
            self.performDeleteConnection(connection)
            await VideoThumbnailQueue.shared.resume()
        }
    }

    private func performDeleteConnection(_ connection: SavedConnection) {
        let connectionId = connection.id

        try? KeychainManager.shared.delete(for: "conn_\(connection.id)")
        if connection.type.supportsOAuthLogin {
            try? OAuthCredentialStore.delete(connectionId: connection.id)
        }
        if connection.type == .plex {
            // Plex 的 X-Plex-Token 按连接 UUID 单独存 Keychain，删除连接时同步清理。
            try? PlexCredentialStore.deleteToken(forConnectionId: connection.id)
        }

        let deletedActiveMediaServer = activeMediaServerConnectionID == connection.id && isMediaServer(connection.type)
        if deletedActiveMediaServer {
            activeMediaServerConnectionID = nil
            persistActiveMediaServerID()
        }

        if let active = activeLocalServices.removeValue(forKey: connection.id) {
            Task { await active.disconnect() }
        }

        if browserServiceConnectionID == connection.id {
            let service = browserService
            browserService = nil
            browserServiceConnectionID = nil
            if !(service is LocalFolderService) {
                Task { await service?.disconnect() }
            }
        }

        if let context = modelContext {
            ConnectionVisibility.upsertTombstone(for: connectionId, in: context)
            ConnectionLocalCleanup.deleteLocalMedia(for: connectionId, in: context)
            try? context.save()
        }
        CloudSyncCoordinator.shared.requestSync(reason: "connection-deleted", context: modelContext)
        CloudSyncedConnectionActivation.removeProcessed(connectionId)
        connectionStatuses.removeValue(forKey: connectionId)
        connectionErrorMessages.removeValue(forKey: connectionId)
        savedConnections.removeAll { $0.id == connectionId }
        let deletedSelectedConnection = selectedConnectionID == connectionId
        if deletedSelectedConnection {
            resetFileBrowser()
        }
        Task {
            await HomeCollectionCache.shared.removeConnection(connectionId)
            await loadSavedConnections()
            if deletedSelectedConnection {
                await loadSelectedConnectionRootIfNeeded()
            }
            librarySyncCompletionID += 1
        }
    }

    private func resetCachedServiceAfterEditing(_ connection: SavedConnection) async {
        if let active = activeLocalServices.removeValue(forKey: connection.id) {
            await active.disconnect()
        }

        if browserServiceConnectionID == connection.id {
            await disconnectBrowserServiceIfNeeded()
        }
    }

    private func resetBrowserStateAfterEditing(_ connection: SavedConnection) {
        guard selectedConnectionID == connection.id else { return }
        currentPath = connection.browserRootPath
        pathStack = []
        directoryDisplayNames = [:]
        files = []
        isBrowsingFiles = false
        fileBrowserErrorMessage = nil
        resetIPTVState()
    }

    private func updateFolderBookmarkConnectionNames(
        for connectionId: UUID,
        to connectionName: String,
        in context: ModelContext
    ) {
        let targetConnectionId = connectionId
        let descriptor = FetchDescriptor<FolderBookmark>(
            predicate: #Predicate<FolderBookmark> { bookmark in
                bookmark.connectionId == targetConnectionId
            }
        )

        do {
            let bookmarks = try context.fetch(descriptor)
            for bookmark in bookmarks {
                bookmark.connectionName = connectionName
            }
        } catch {
            VanmoLogger.library.error("[Connections] Update folder bookmark names failed: \(error.localizedDescription)")
        }
    }

    func isFolderBookmarked(_ file: RemoteFile) -> Bool {
        guard file.isDirectory,
              let connectionId = selectedConnectionID else {
            return false
        }
        return folderBookmark(connectionId: connectionId, path: file.path) != nil
    }

    func toggleFolderBookmark(_ file: RemoteFile) {
        guard file.isDirectory,
              canBookmarkFoldersInSelectedConnection,
              let context = modelContext,
              let connection = selectedConnection else {
            return
        }

        if let existing = folderBookmark(connectionId: connection.id, path: file.path) {
            context.delete(existing)
        } else {
            let bookmark = FolderBookmark(
                title: folderBookmarkTitle(for: file),
                connectionId: connection.id,
                connectionName: connection.name,
                path: file.path
            )
            context.insert(bookmark)
            CloudSyncCoordinator.shared.markFolderBookmarkChanged(bookmark)
        }
        do {
            try context.save()
            CloudSyncCoordinator.shared.requestSync(reason: "folder-bookmark", context: context)
        } catch {
            VanmoLogger.library.error("[FolderBookmark] Save failed: \(error.localizedDescription)")
        }
    }

    func requestOpenFolderBookmark(_ bookmark: FolderBookmark) {
        pendingFolderBookmarkNavigation = FolderBookmarkNavigationRequest(
            connectionId: bookmark.connectionId,
            path: bookmark.path,
            title: bookmark.title
        )
    }

    func openFolderBookmarkRequest(_ request: FolderBookmarkNavigationRequest) async -> Bool {
        if savedConnections.isEmpty {
            await loadSavedConnections()
        }

        guard let connection = savedConnections.first(where: { $0.id == request.connectionId }) else {
            if pendingFolderBookmarkNavigation?.id == request.id {
                pendingFolderBookmarkNavigation = nil
            }
            return false
        }

        if selectedConnectionID != connection.id {
            selectedConnectionID = connection.id
            currentPath = "/"
            pathStack = []
            directoryDisplayNames = [:]
            files = []
            fileBrowserErrorMessage = nil
            await disconnectBrowserServiceIfNeeded()
        }

        pathStack = []
        directoryDisplayNames = [:]
        let didLoad = await loadDirectory(path: request.path)
        if didLoad, request.path != "/", !request.title.isEmpty {
            directoryDisplayNames[request.path] = request.title
        }
        if pendingFolderBookmarkNavigation?.id == request.id {
            pendingFolderBookmarkNavigation = nil
        }
        return didLoad
    }

    private func folderBookmark(connectionId: UUID, path: String) -> FolderBookmark? {
        guard let context = modelContext else { return nil }
        let targetConnectionId = connectionId
        let targetPath = path
        let descriptor = FetchDescriptor<FolderBookmark>(
            predicate: #Predicate<FolderBookmark> { bookmark in
                bookmark.connectionId == targetConnectionId && bookmark.path == targetPath && bookmark.deletedAt == nil
            }
        )
        return try? context.fetch(descriptor).first
    }

    private func folderBookmarkTitle(for file: RemoteFile) -> String {
        let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let last = (file.path as NSString).lastPathComponent
        return last.isEmpty ? file.path : last
    }

    func selectConnection(_ connection: SavedConnection, promptForMissingCredential: Bool = true) async {
        await ensureSavedConnectionVisible(connection)
        let isSameConnection = selectedConnectionID == connection.id
        if !isSameConnection {
            selectedConnectionID = connection.id
            currentPath = connection.browserRootPath
            pathStack = []
            directoryDisplayNames = [:]
            files = []
            fileBrowserErrorMessage = nil
            resetIPTVState()
            await disconnectBrowserServiceIfNeeded()
        }
        if promptForMissingCredential, promptIfMissingLocalCredential(connection) {
            fileBrowserErrorMessage = connectionErrorMessages[connection.id]
            files = []
            return
        }
        await loadDirectory(path: currentPath)
    }

    @discardableResult
    func loadDirectory(path: String) async -> Bool {
        guard let connection = selectedConnection else {
            resetFileBrowser()
            return false
        }

        isBrowsingFiles = true
        fileBrowserErrorMessage = nil
        connectionStatuses[connection.id] = .connecting

        do {
            let service = try await browserFileService(for: connection)
            let normalizedPath = resolvedBrowserPath(path, for: connection)
            let listedFiles = try await service.listDirectory(path: normalizedPath)
            files = listedFiles.sorted(by: fileSortPredicate)
            currentPath = normalizedPath
            connectionStatuses[connection.id] = .connected
            connection.lastConnectedAt = Date()
            try? modelContext?.save()
            isBrowsingFiles = false
            if connection.type == .iptv {
                await loadEPGGuide(from: service, connectionID: connection.id)
            } else {
                resetIPTVState()
            }
            return true
        } catch {
            VanmoLogger.network.error("[Files] Failed to browse \(connection.name): \(error.localizedDescription)")
            files = []
            fileBrowserErrorMessage = userFacingFileBrowserMessage(for: error, connection: connection)
            if case NetworkError.sharePathRequired = error {
                connectionStatuses[connection.id] = .connected
            } else {
                connectionStatuses[connection.id] = .failed
            }
            isBrowsingFiles = false
            return false
        }
    }

    func openDirectory(_ file: RemoteFile) async {
        guard file.isDirectory else { return }
        let previousPath = currentPath
        if await loadDirectory(path: file.path) {
            pathStack.append(previousPath)
            directoryDisplayNames[currentPath] = file.name
        }
    }

    /// 目录在界面上的展示名；未知路径返回 nil，由调用方回退到路径末段。
    func displayName(forPath path: String) -> String? {
        directoryDisplayNames[path]
    }

    func goBackDirectory() async {
        guard let previousPath = pathStack.popLast() else { return }
        if !(await loadDirectory(path: previousPath)) {
            pathStack.append(previousPath)
        }
    }

    func refreshLibraryStates() {
        guard let context = modelContext,
              let connection = selectedConnection,
              connection.type != .iptv else {
            if !libraryStates.isEmpty { libraryStates = [:] }
            return
        }
        let paths = Set(files.lazy.filter(\.isVideo).map(\.path))
        libraryStates = FileBrowserLibrary.states(connectionId: connection.id, paths: paths, in: context)
    }

    /// Files 页播放复用或写入媒体库条目，播放器写回的进度才能持久化并显示在卡片上。
    /// 扫描进行中不插入，避免与扫描器按快照插入的同路径条目重复。
    func persistentPlaybackItem(for file: RemoteFile, candidate: MediaItem) -> MediaItem {
        guard let context = modelContext,
              let connection = selectedConnection,
              connection.type != .iptv,
              !candidate.isLiveStream else { return candidate }
        if scanCoordinator.isActive {
            return FileBrowserLibrary.existingItem(connectionId: connection.id, path: file.path, in: context) ?? candidate
        }
        return FileBrowserLibrary.persistentItem(
            for: file,
            candidate: candidate,
            connectionId: connection.id,
            connectionType: connection.type,
            in: context
        )
    }

    func thumbnailURL(for file: RemoteFile) async -> URL? {
        // Emby/Jellyfin 条目指向服务器原始流（常为 4K remux），不做本地抽帧。
        guard file.isVideo, let connection = selectedConnection,
              connection.type != .emby, connection.type != .jellyfin else { return nil }
        let cacheKey = VideoThumbnailCacheKey.make(
            connectionId: connection.id,
            path: file.path,
            fileSize: file.size,
            modifiedAt: file.modifiedDate
        )
        if let cached = await VideoThumbnailQueue.shared.cachedURL(for: cacheKey) {
            LibraryScanDebugLog.thumbnail("files cacheHit file=\(LibraryScanDebugLog.leaf(file.path)) platform=ios")
            return cached
        }
        let sourceURL: URL
        if connection.type.usesOfficialDownloadLink {
            sourceURL = connection.type.catalogPlaybackURL(serverPath: file.path)
        } else if let service = try? await browserFileService(for: connection),
                  let streamURL = try? await service.streamURL(for: file) {
            sourceURL = streamURL
        } else {
            LibraryScanDebugLog.thumbnail("files streamFail file=\(LibraryScanDebugLog.leaf(file.path)) platform=ios")
            return nil
        }
        let request = VideoThumbnailRequest(
            connectionId: connection.id,
            path: file.path,
            fileSize: file.size,
            modifiedAt: file.modifiedDate,
            sourceURL: sourceURL
        )
        let url = await VideoThumbnailQueue.shared.thumbnail(for: request)
        LibraryScanDebugLog.thumbnail(
            "files result file=\(LibraryScanDebugLog.leaf(file.path)) ok=\(url != nil) platform=ios"
        )
        return url
    }

    func refreshCurrentDirectory() async {
        // IPTV 频道列表在 connect() 时一次性下载解析并缓存在 service 内存中，
        // 普通 listDirectory 不会重新拉取 M3U；刷新时强制重建 service 以重新下载播放列表。
        if selectedConnection?.type == .iptv {
            resetIPTVState()
            await disconnectBrowserServiceIfNeeded()
        }
        await loadDirectory(path: currentPath)
    }

    func scanSelectedConnection(forceFullScan: Bool = false) async -> Bool {
        guard let selectedConnection else { return false }
        if selectedConnection.type.requiresManualDirectorySync {
            return await connectAndScan(
                selectedConnection,
                forceFullScan: forceFullScan,
                scanPath: currentPath,
                isPartialScan: true
            )
        }
        return await connectAndScan(selectedConnection, forceFullScan: forceFullScan)
    }

    func scanCurrentDirectory(forceFullScan: Bool = false) async -> Bool {
        guard let selectedConnection else { return false }
        return await connectAndScan(
            selectedConnection,
            forceFullScan: forceFullScan,
            scanPath: currentPath,
            isPartialScan: true
        )
    }

    func streamURL(for file: RemoteFile) async throws -> URL {
        guard let connection = selectedConnection else {
            throw NetworkError.notConnected
        }
        let service = try await browserFileService(for: connection)
        return try await service.streamURL(for: file)
    }

    func markChannelPlaybackFailed(_ file: RemoteFile) {
        failedChannelPaths.insert(file.path)
    }

    func isChannelPlaybackFailed(_ file: RemoteFile) -> Bool {
        failedChannelPaths.contains(file.path)
    }

    private func reconcileSelectedConnection() {
        if savedConnections.isEmpty {
            if selectedConnectionFallback == nil {
                resetFileBrowser()
            }
            return
        }

        if let selectedConnectionID,
           savedConnections.contains(where: { $0.id == selectedConnectionID }) {
            selectedConnectionFallback = nil
            return
        }

        if let selectedConnectionID,
           selectedConnectionFallback?.id == selectedConnectionID {
            return
        }

        selectedConnectionID = savedConnections.first?.id
        currentPath = savedConnections.first?.browserRootPath ?? "/"
        pathStack = []
        directoryDisplayNames = [:]
        files = []
        fileBrowserErrorMessage = nil
    }

    private func ensureSavedConnectionVisible(_ connection: SavedConnection) async {
        if savedConnections.contains(where: { $0.id == connection.id }) {
            selectedConnectionFallback = nil
            return
        }
        await loadSavedConnections()
        if savedConnections.contains(where: { $0.id == connection.id }) {
            selectedConnectionFallback = nil
            return
        }
        selectedConnectionFallback = connection
    }

    @discardableResult
    func promptIfMissingLocalCredential(_ connection: SavedConnection, presentEditor: Bool = true) -> Bool {
        // Plex 走 PIN token：本机没有 token 时提示重新登录 Plex，而不是要求输入密码。
        if connection.type == .plex {
            guard plexConnectionNeedsReauthentication(connection) else { return false }
            let message = L10n.tr("Plex 登录状态已失效，请重新登录。")
            connectionStatuses[connection.id] = .failed
            connectionErrorMessages[connection.id] = message
            if presentEditor, pendingMissingCredentialConnection == nil {
                pendingMissingCredentialConnection = connection
            }
            return true
        }
        guard CloudSyncedConnectionActivation.needsLocalCredential(connection) else {
            return false
        }
        let message = L10n.tr("此设备还没有密码，iCloud 不同步凭据。")
        connectionStatuses[connection.id] = .failed
        connectionErrorMessages[connection.id] = message
        if presentEditor, pendingMissingCredentialConnection == nil {
            pendingMissingCredentialConnection = connection
        }
        #if DEBUG
        let connectionType = connection.type.rawValue
        VanmoLogger.storage.info("[Debug][CloudKit] missingCredential type=\(connectionType, privacy: .public) presentEditor=\(presentEditor, privacy: .public)")
        #endif
        return true
    }

    /// Connects CloudKit-imported connections that this device has not handled yet.
    /// Returns true when a media server connected so the home live refresh can run.
    @discardableResult
    func activateNewlySyncedConnections() async -> Bool {
        guard !isActivatingSyncedConnections else { return false }
        isActivatingSyncedConnections = true
        defer { isActivatingSyncedConnections = false }

        if let context = modelContext {
            let filled = await AccountKeyBackfill.fillMissingAccountKeys(in: context)
            if filled > 0 {
                try? context.save()
                await loadSavedConnections()
            }
        }

        let hiddenIDs = modelContext.map { ConnectionVisibility.hiddenConnectionIDs(in: $0) } ?? []
        let newcomers = CloudSyncedConnectionActivation.unprocessedConnections(
            from: savedConnections,
            hiddenIDs: hiddenIDs
        )
        guard !newcomers.isEmpty else { return false }

        var didConnectMediaServer = false
        if let context = modelContext {
            let removedIDs = ConnectionIdentity.collapseDuplicates(in: context)
            if !removedIDs.isEmpty {
                try? context.save()
                savedConnections.removeAll { removedIDs.contains($0.id) }
            }
        }

        for connection in newcomers {
            if !savedConnections.contains(where: { $0.id == connection.id }) {
                #if DEBUG
                let connectionType = connection.type.rawValue
                VanmoLogger.storage.info("[Debug][CloudKit] skipDuplicate type=\(connectionType, privacy: .public)")
                #endif
                continue
            }

            CloudSyncedConnectionActivation.markProcessed([connection.id])
            #if DEBUG
            let connectionType = connection.type.rawValue
            let missingCredential = CloudSyncedConnectionActivation.needsLocalCredential(connection)
            VanmoLogger.storage.info("[Debug][CloudKit] activate type=\(connectionType, privacy: .public) missingCredential=\(missingCredential, privacy: .public)")
            #endif

            if connection.type == .localFolder {
                await restoreLocalFolderAccess()
                continue
            }

            if promptIfMissingLocalCredential(connection, presentEditor: false) {
                continue
            }

            let connected = await connectAndScan(connection, showErrorAlert: false)
            if connected, connection.type.requiresManualDirectorySync {
                _ = await syncAllBookmarks(for: connection)
            }
            if connected, connection.type.isMediaServer {
                didConnectMediaServer = true
            }
        }
        return didConnectMediaServer
    }

    private func reconcileActiveMediaServer() async {
        guard let activeMediaServerConnectionID else { return }
        guard savedConnections.contains(where: { $0.id == activeMediaServerConnectionID && isMediaServer($0.type) }) else {
            self.activeMediaServerConnectionID = nil
            persistActiveMediaServerID()
            return
        }
    }

    private func loadEPGGuide(from service: RemoteFileService, connectionID: UUID) async {
        guard let iptvService = service as? IPTVService else {
            epgGuide = EPGGuide(programsByChannel: [:])
            isLoadingEPG = false
            return
        }

        let loadID = UUID()
        epgLoadID = loadID
        isLoadingEPG = true
        let guide = await iptvService.fetchEPGGuide()
        guard epgLoadID == loadID,
              selectedConnectionID == connectionID,
              selectedConnection?.type == .iptv else {
            return
        }
        epgGuide = guide
        isLoadingEPG = false
    }

    private func resetIPTVState() {
        epgLoadID = nil
        epgGuide = EPGGuide(programsByChannel: [:])
        isLoadingEPG = false
        failedChannelPaths = []
    }

    private func resetFileBrowser() {
        selectedConnectionID = nil
        selectedConnectionFallback = nil
        currentPath = "/"
        pathStack = []
        directoryDisplayNames = [:]
        files = []
        isBrowsingFiles = false
        fileBrowserErrorMessage = nil
        resetIPTVState()
    }

    private func browserFileService(for connection: SavedConnection) async throws -> RemoteFileService {
        if browserServiceConnectionID == connection.id, let browserService {
            return browserService
        }

        await disconnectBrowserServiceIfNeeded()

        let service: RemoteFileService
        if connection.type == .localFolder {
            if let cached = activeLocalServices[connection.id] {
                service = cached
            } else {
                let local = LocalFolderService()
                try await local.connect(config: ConnectionConfig(from: connection))
                activeLocalServices[connection.id] = local
                service = local
            }
        } else {
            let password = try KeychainManager.shared.loadString(for: "conn_\(connection.id)")
            let remote = RemoteServiceFactory.create(for: connection.type)
            try await remote.connect(config: ConnectionConfig(from: connection, password: password))
            service = remote
        }

        browserService = service
        browserServiceConnectionID = connection.id
        return service
    }

    private func disconnectBrowserServiceIfNeeded() async {
        guard let browserService else { return }
        if !(browserService is LocalFolderService) {
            await browserService.disconnect()
        }
        self.browserService = nil
        browserServiceConnectionID = nil
    }

    private func normalizedDirectoryPath(_ path: String) -> String {
        path.isEmpty ? "/" : path
    }

    private func resolvedBrowserPath(_ path: String, for connection: SavedConnection) -> String {
        let normalized = normalizedDirectoryPath(path)
        if normalized == "/" {
            return connection.browserRootPath
        }
        return normalized
    }

    private func fileSortPredicate(_ lhs: RemoteFile, _ rhs: RemoteFile) -> Bool {
        if lhs.isDirectory != rhs.isDirectory {
            return lhs.isDirectory && !rhs.isDirectory
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    func pauseScan() {
        scanCoordinator.pause()
    }

    func resumeScan() {
        scanCoordinator.resume()
    }

    func cancelScan() {
        scanCoordinator.cancel()
    }

    func syncAllBookmarks(for connection: SavedConnection) async -> Bool {
        guard let context = modelContext else { return false }
        let targetConnectionId = connection.id
        let descriptor = FetchDescriptor<FolderBookmark>(
            predicate: #Predicate<FolderBookmark> { bookmark in
                bookmark.connectionId == targetConnectionId && bookmark.deletedAt == nil
            }
        )
        guard let bookmarks = try? context.fetch(descriptor), !bookmarks.isEmpty else { return false }
        return await syncBookmarks(connection: connection, bookmarks: bookmarks)
    }

    func syncBookmark(_ bookmark: FolderBookmark) async -> Bool {
        await syncBookmarks(connection: nil, bookmarks: [bookmark], explicitConnectionId: bookmark.connectionId)
    }

    private func syncBookmarks(
        connection: SavedConnection?,
        bookmarks: [FolderBookmark],
        explicitConnectionId: UUID? = nil
    ) async -> Bool {
        guard let context = modelContext else { return false }
        let connectionId = connection?.id ?? explicitConnectionId
        guard let connectionId,
              let resolvedConnection = connection ?? savedConnections.first(where: { $0.id == connectionId }) else {
            return false
        }

        do {
            let service = try await browserFileService(for: resolvedConnection)
            let result = await performCoordinatorScan(
                connection: resolvedConnection,
                service: service,
                scope: .bookmarks(paths: bookmarks.map(\.path)),
                forceFullScan: false,
                context: context
            )
            var notice: String?
            publishScanFeedback(result, showErrorAlert: true, partialSyncNotice: &notice)
            return result.status == .completed || result.status == .partial
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            return false
        }
    }

    func presentManualSync(
        for connection: SavedConnection,
        initialPath: String? = nil,
        isFirstSync: Bool = false
    ) {
        guard connection.type.requiresManualDirectorySync else { return }
        let request = ManualSyncSessionRequest(
            connection: connection,
            initialPath: initialPath ?? connection.browserRootPath,
            isFirstSync: isFirstSync
        )
        if isFirstSync && showAddConnection {
            pendingFirstSyncRequest = request
        } else {
            activeManualSyncRequest = request
        }
    }

    func consumePendingFirstSync() {
        guard let pending = pendingFirstSyncRequest else { return }
        pendingFirstSyncRequest = nil
        guard savedConnections.contains(where: { $0.id == pending.connection.id }) else { return }
        activeManualSyncRequest = pending
    }

    func openManualSyncService(for connection: SavedConnection) async throws -> RemoteFileService {
        if connection.type == .localFolder {
            if let cached = activeLocalServices[connection.id] {
                return cached
            }
            let local = LocalFolderService()
            try await local.connect(config: ConnectionConfig(from: connection))
            activeLocalServices[connection.id] = local
            return local
        }
        let password = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
        let remote = RemoteServiceFactory.create(for: connection.type)
        try await remote.connect(config: ConnectionConfig(from: connection, password: password))
        return remote
    }

    func completeManualSync(connection: SavedConnection, message: String) {
        connection.lastSyncedAt = Date()
        try? modelContext?.save()
        scanToastMessage = message
        librarySyncCompletionID += 1
        refreshLibraryStates()
    }

    private func enqueueMissingPostersIfNeeded(
        connection: SavedConnection,
        context: ModelContext,
        platform: String
    ) {
        guard connection.type.requiresManualDirectorySync else {
            LibraryScanDebugLog.scan("skipScan reason=connectOnly missing=0 platform=\(platform)")
            return
        }

        let missing = ScanLibraryQueries.itemsMissingPosters(
            connectionId: connection.id,
            in: context
        )
        guard LibraryScanTrigger.shouldResumeCovers(
            hasLocalMediaItems: true,
            hasMissingPosters: !missing.isEmpty
        ) else {
            LibraryScanDebugLog.scan("skipScan reason=connectOnly missing=\(missing.count) platform=\(platform)")
            return
        }

        LibraryScanDebugLog.scan(
            "skipScan reason=resumeCovers missing=\(missing.count) platform=\(platform)"
        )
        Task {
            await VideoThumbnailQueue.shared.enqueue(items: missing, in: context)
            await MainActor.run {
                self.librarySyncCompletionID += 1
            }
        }
    }

    private func performCoordinatorScan(
        connection: SavedConnection,
        service: RemoteFileService,
        scope: ScanScope,
        forceFullScan: Bool,
        context: ModelContext
    ) async -> ScanResult {
        await withCheckedContinuation { continuation in
            scanCoordinator.start(
                connection: connection,
                service: service,
                scope: scope,
                forceFullScan: forceFullScan,
                modelContainer: context.container,
                context: context
            ) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private func publishScanFeedback(
        _ result: ScanResult,
        showErrorAlert: Bool,
        partialSyncNotice: inout String?
    ) {
        switch result.status {
        case .completed:
            scanToastMessage = result.stats.lowConfidenceCount > 0
                ? "同步完成，\(result.stats.lowConfidenceCount) 项待确认"
                : ScanProgress(
                    scannedDirectories: 0,
                    discoveredVideos: 0,
                    insertedCount: result.insertedItems.count,
                    updatedCount: result.updatedCount,
                    unchangedCount: result.unchangedCount,
                    prunedCount: result.prunedCount,
                    currentDirectory: "",
                    stats: result.stats
                ).completionSummary
        case .partial:
            partialSyncNotice = "同步部分完成，\(result.issues.count) 个问题"
            if showErrorAlert {
                scanToastMessage = partialSyncNotice
            }
        case .cancelled:
            scanToastMessage = "同步已取消，已保留 \(result.insertedItems.count + result.updatedCount) 项变更"
        case .failed:
            partialSyncNotice = result.issues.last?.message ?? L10n.tr("同步失败")
            if showErrorAlert {
                scanToastMessage = partialSyncNotice
            }
        }
        #if os(iOS)
        if result.status != .failed {
            ScanBackgroundTask.scheduleIfNeeded()
        }
        #endif
    }

    private func userFacingFileBrowserMessage(for error: Error, connection: SavedConnection) -> String {
        if connection.type == .mega {
            return "MEGA 完整接入需要官方 SDK（端到端加密）支持，当前仅保留入口，暂不可浏览。"
        }
        if connection.type.isOfficialCloudDrive {
            return "\(connection.type.displayName) 官方接入仍在合规调研中，当前不会使用非官方接口。可先通过 AList/WebDAV 间接连接。"
        }
        if connection.type.supportsOAuthLogin {
            return "\(connection.type.displayName) 接入尚未就绪：\(error.localizedDescription)"
        }
        if connection.type == .nfs || connection.type == .dlna {
            return "\(connection.type.displayName) 文件浏览暂不可用或该目录为空"
        }
        return error.localizedDescription
    }
}

typealias BrowserViewModel = ConnectionsViewModel
