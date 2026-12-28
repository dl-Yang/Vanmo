import Foundation
import SwiftData
import VanmoCore

enum MacConnectionStatus {
    case idle
    case connecting
    case connected
    case failed
}

struct MacFolderBookmarkNavigationRequest: Identifiable, Equatable {
    let id = UUID()
    let connectionId: UUID
    let path: String
    let title: String
}

struct MacManualSyncSessionRequest: Identifiable {
    let id = UUID()
    let connection: SavedConnection
    let initialPath: String
    let isFirstSync: Bool
}

@MainActor
final class MacConnectionsViewModel: ObservableObject {
    @Published private(set) var savedConnections: [SavedConnection] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadingMessage = ""
    @Published private(set) var librarySyncMessage: String?
    @Published private(set) var librarySyncCompletionID = 0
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
    @Published private(set) var fileBrowserErrorMessage: String?
    @Published private(set) var failedChannelPaths: Set<String> = []
    @Published private(set) var pendingFolderBookmarkNavigation: MacFolderBookmarkNavigationRequest?
    @Published var showError = false
    @Published var errorMessage = ""
    @Published private(set) var scanCoordinator = ScanCoordinator()
    @Published var scanToastMessage: String?
    @Published var pendingMissingCredentialConnection: SavedConnection?
    @Published var activeManualSyncRequest: MacManualSyncSessionRequest?
    private var pendingFirstSyncRequest: MacManualSyncSessionRequest?

    @Published private(set) var connectionStatuses: [UUID: MacConnectionStatus] = [:]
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

    func setModelContext(_ context: ModelContext) {
        modelContext = context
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

    func connectionStatus(for connection: SavedConnection) -> MacConnectionStatus {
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

    // MARK: - Load & Auto-Reconnect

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
            let fetched = ConnectionIdentity.hideDuplicates(visible, in: context)
            // 内容未变化时跳过赋值，避免无谓的 objectWillChange 引发整树重绘。
            guard !savedConnectionsUnchanged(fetched) else { return }
            savedConnections = fetched
            reconcileSelectedConnection()
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    /// 比较 id/name/lastConnectedAt/type，忽略其它瞬时字段；仅凭是否相等决定是否需要发布。
    private func savedConnectionsUnchanged(_ fetched: [SavedConnection]) -> Bool {
        guard fetched.count == savedConnections.count else { return false }
        return zip(fetched, savedConnections).allSatisfy { new, old in
            new.id == old.id
                && new.name == old.name
                && new.type == old.type
                && new.lastConnectedAt == old.lastConnectedAt
        }
    }

    /// 应用启动时尝试自动重连最近一次成功连接过的服务。
    /// 在整个 App 生命周期内只会触发一次。失败时静默处理，不打扰用户。
    func attemptAutoReconnectIfNeeded() async {
        guard !didAttemptAutoReconnect else { return }
        didAttemptAutoReconnect = true

        if savedConnections.isEmpty {
            await loadSavedConnections()
        }

        await restoreLocalFolderAccess()

        guard let target = savedConnections.first(where: { $0.lastConnectedAt != nil }) else {
            VanmoLogger.network.info("[MacConnections] Auto-reconnect skipped: no previous connection")
            return
        }

        guard UserDefaults.standard.object(forKey: "library.autoScan") as? Bool ?? true else {
            VanmoLogger.network.info("[MacConnections] Auto-reconnect skipped: library.autoScan disabled")
            return
        }

        VanmoLogger.network.info("[MacConnections] Auto-reconnect to \(target.name)")
        await connectAndScan(target, showErrorAlert: false)
    }

    /// 仅打开本地文件夹的 bookmark 并保持 access，不触发扫描。
    private func restoreLocalFolderAccess() async {
        for connection in savedConnections where connection.type == .localFolder {
            await ensureLocalFolderAccess(for: connection.id)
        }
    }

    /// 确保指定本地文件夹连接已恢复 security-scoped 访问。
    func ensureLocalFolderAccess(for connectionId: UUID) async {
        guard activeLocalServices[connectionId] == nil else { return }
        guard let connection = savedConnections.first(where: { $0.id == connectionId }) else {
            return
        }
        await ensureLocalFolderAccess(for: connection)
    }

    func ensureLocalFolderAccess(for connection: SavedConnection) async {
        guard activeLocalServices[connection.id] == nil else { return }
        guard connection.type == .localFolder, connection.bookmarkData != nil else { return }

        let service = LocalFolderService()
        let config = ConnectionConfig(from: connection)
        do {
            try await service.connect(config: config)
            activeLocalServices[connection.id] = service
            VanmoLogger.network.info("[MacConnections] Restored local access: \(connection.name)")
        } catch {
            VanmoLogger.network.error(
                "[MacConnections] Restore local access failed for \(connection.name): \(error.localizedDescription)"
            )
        }
    }

    /// 播放前解析/刷新可访问的 stream URL（本地文件夹权限、远程凭据等）。
    func resolvePlaybackURL(for item: MediaItem, modelContext: ModelContext) async throws -> URL {
        guard let connectionId = item.sourceConnectionId,
              let serverPath = item.serverId else {
            let prepared = MacLocalFilePlayback.prepareLocalFileURL(item.fileURL)
            try MacLocalFilePlayback.verifyReadableFile(at: prepared)
            return prepared
        }

        let connection = savedConnections.first(where: { $0.id == connectionId })
            ?? (try? modelContext.fetch(
                FetchDescriptor<SavedConnection>(
                    predicate: #Predicate { $0.id == connectionId }
                )
            ).first)

        guard let connection else {
            let prepared = MacLocalFilePlayback.prepareLocalFileURL(item.fileURL)
            try MacLocalFilePlayback.verifyReadableFile(at: prepared)
            return prepared
        }

        if connection.type.usesEphemeralStreamURLs {
            return connection.type.catalogPlaybackURL(serverPath: serverPath)
        }

        // Plex 的 serverId 是 ratingKey，不是文件路径；可播放的 part 路径在入库时写进了 fileURL。
        let remotePath = connection.type == .plex && item.fileURL.path.hasPrefix("/library/parts/")
            ? item.fileURL.path
            : serverPath

        let service = try await playbackFileService(for: connection)
        let playbackFileName = resolvedPlaybackFileName(for: item, connectionType: connection.type)
        let remoteFile = RemoteFile(
            name: playbackFileName,
            path: remotePath,
            size: item.fileSize,
            isDirectory: false,
            modifiedDate: nil,
            type: .video
        )
        let url = try await service.streamURL(for: remoteFile)

        if connection.type == .localFolder {
            let prepared = MacLocalFilePlayback.prepareLocalFileURL(url)
            try MacLocalFilePlayback.verifyReadableFile(at: prepared)
            return prepared
        }

        return url
    }

    private func resolvedPlaybackFileName(for item: MediaItem, connectionType: ConnectionType) -> String {
        let candidate = item.originalFileName ?? item.fileURL.lastPathComponent
        guard (candidate as NSString).pathExtension.isEmpty,
              let resolvedContainer = resolvedPlaybackContainer(for: item, connectionType: connectionType) else {
            return candidate
        }

        return "\(candidate).\(resolvedContainer)"
    }

    private func resolvedPlaybackContainer(for item: MediaItem, connectionType: ConnectionType) -> String? {
        if let container = item.container?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let sanitized = container.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            if !sanitized.isEmpty {
                return sanitized
            }
        }

        switch connectionType {
        case .emby, .jellyfin:
            return "mkv"
        default:
            return nil
        }
    }

    private func playbackFileService(for connection: SavedConnection) async throws -> RemoteFileService {
        if connection.type == .localFolder {
            await ensureLocalFolderAccess(for: connection)
            guard let service = activeLocalServices[connection.id] else {
                throw NetworkError.connectionFailed(L10n.tr("本地文件夹访问未恢复，请在连接页重新选择文件夹"))
            }
            return service
        }
        return try await browserFileService(for: connection)
    }

    // MARK: - Delete

    func deleteConnection(_ connection: SavedConnection) {
        let connectionId = connection.id
        scanCoordinator.cancel()

        try? KeychainManager.shared.delete(for: "conn_\(connection.id)")
        if connection.type.supportsOAuthLogin {
            try? OAuthCredentialStore.delete(connectionId: connection.id)
        }
        if connection.type == .plex {
            // Plex 的 X-Plex-Token 按连接 UUID 单独存 Keychain，删除连接时同步清理。
            try? PlexCredentialStore.deleteToken(forConnectionId: connection.id)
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
            await MacHomeCollectionCache.shared.removeConnection(connectionId)
            await loadSavedConnections()
        }
    }

    // MARK: - Save / Update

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
        guard let saved = savedConnections.first(where: { $0.id == connection.id }) else {
            return false
        }
        CloudSyncedConnectionActivation.markProcessed([saved.id])
        await selectConnection(saved, promptForMissingCredential: false)
        return await connectAndScan(saved)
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

    @discardableResult
    func beginOAuthConnection(type: ConnectionType, name: String?) async -> Bool {
        guard type.supportsOAuthLogin else { return false }
        guard let context = modelContext else { return false }

        let credential: OAuthCredential
        do {
            credential = try await OAuthCoordinator.shared.authenticate(type: type)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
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
            showError = true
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
        return await connectAndScan(row)
    }

    @discardableResult
    func reauthenticateOAuthConnection(_ connection: SavedConnection) async -> Bool {
        guard connection.type.supportsOAuthLogin else { return false }

        guard let context = modelContext else { return false }
        let credential: OAuthCredential
        do {
            credential = try await OAuthCoordinator.shared.authenticate(type: connection.type)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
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
            showError = true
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
        showError = false
        return await connectAndScan(row)
    }

    // MARK: - Plex PIN Sign-In

    /// 新建 Plex 连接：先按连接 UUID 写入 X-Plex-Token，再落库、选中并连接扫描。
    /// `name` 为空时使用 Plex 服务器名；连接凭据只进 Keychain，`SavedConnection`、CloudKit 与日志不含 token。
    @discardableResult
    func savePlexConnection(
        name: String?,
        token: String,
        server: PlexServerResource,
        endpoint: PlexServerConnection,
        account: PlexAccount?
    ) async -> Bool {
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
        guard let context = modelContext else { return false }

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

    /// Plex 连接的凭据是否只剩 Plex 账号 token（本机没有 token 也没有密码）。
    /// 这种行不能弹密码输入，应走「重新登录 Plex」。
    func plexConnectionNeedsReauthentication(_ connection: SavedConnection) -> Bool {
        guard connection.type == .plex else { return false }
        if PlexCredentialStore.token(forConnectionId: connection.id) != nil {
            return false
        }
        let legacyPassword = try? KeychainManager.shared.loadString(for: "conn_\(connection.id)")
        return CloudSyncedConnectionActivation.isMissingLocalPassword(legacyPassword)
    }

    /// 仅重命名已有连接（Plex 编辑页的「保存」不重新授权、不重新连接扫描）。
    @discardableResult
    func renameConnection(_ connection: SavedConnection, name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let context = modelContext else { return false }

        connection.name = trimmed
        CloudSyncCoordinator.shared.markConnectionChanged(connection)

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

    // MARK: - File Browsing

    func enterConnection(_ connection: SavedConnection) async {
        await selectConnection(connection)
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
            connectionErrorMessages.removeValue(forKey: connection.id)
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
            VanmoLogger.network.error("[MacConnections] Failed to browse \(connection.name): \(error.localizedDescription)")
            files = []
            fileBrowserErrorMessage = userFacingFileBrowserMessage(for: error, connection: connection)
            if case NetworkError.sharePathRequired = error {
                connectionStatuses[connection.id] = .connected
                connectionErrorMessages.removeValue(forKey: connection.id)
            } else {
                connectionStatuses[connection.id] = .failed
                connectionErrorMessages[connection.id] = error.localizedDescription
            }
            isBrowsingFiles = false
            return false
        }
    }

    func navigateTo(_ file: RemoteFile) async {
        await openDirectory(file)
    }

    func openDirectory(_ file: RemoteFile) async {
        guard file.isDirectory, !isBrowsingFiles else { return }
        let targetPath = normalizedDirectoryPath(file.path)
        guard targetPath != currentPath else { return }
        let previousPath = currentPath
        if await loadDirectory(path: targetPath) {
            pathStack.append(previousPath)
            directoryDisplayNames[currentPath] = file.name
        }
    }

    /// 目录在界面上的展示名；未知路径返回 nil，由调用方回退到路径末段。
    func displayName(forPath path: String) -> String? {
        directoryDisplayNames[path]
    }

    func navigateUp() async {
        await goBackDirectory()
    }

    func goBackDirectory() async {
        guard let previousPath = pathStack.popLast() else { return }
        if !(await loadDirectory(path: previousPath)) {
            pathStack.append(previousPath)
        }
    }

    func navigateToDirectory(_ targetPath: String) async {
        let normalized = normalizedDirectoryPath(targetPath)
        guard normalized != currentPath else { return }
        // 点面包屑祖先时按已记录的 pathStack 截断，不能把 `/item/{id}` 拆成 "/item" 假层级。
        if let ancestorIndex = pathStack.firstIndex(of: normalized) {
            if await loadDirectory(path: normalized) {
                pathStack = Array(pathStack.prefix(ancestorIndex))
            }
            return
        }
        if await loadDirectory(path: normalized) {
            pathStack = parentPathsLeading(to: normalized)
        }
    }

    func refreshCurrentDirectory() async {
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
            LibraryScanDebugLog.thumbnail("files cacheHit file=\(LibraryScanDebugLog.leaf(file.path)) platform=mac")
            return cached
        }
        let sourceURL: URL
        if connection.type.usesOfficialDownloadLink {
            sourceURL = connection.type.catalogPlaybackURL(serverPath: file.path)
        } else if let streamURL = try? await streamURL(for: file) {
            sourceURL = streamURL
        } else {
            LibraryScanDebugLog.thumbnail("files streamFail file=\(LibraryScanDebugLog.leaf(file.path)) platform=mac")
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
            "files result file=\(LibraryScanDebugLog.leaf(file.path)) ok=\(url != nil) platform=mac"
        )
        return url
    }

    func streamURL(for file: RemoteFile) async throws -> URL {
        guard let connection = selectedConnection else {
            throw NetworkError.notConnected
        }
        let service = try await browserFileService(for: connection)
        return try await service.streamURL(for: file)
    }

    func previewURL(for file: RemoteFile) async -> URL? {
        guard selectedConnection?.type == .localFolder, file.isVideo else { return nil }
        let url = try? await streamURL(for: file)
        guard let url, url.isFileURL else { return nil }
        return url
    }

    func play(_ file: RemoteFile, via appState: MacAppState) async {
        guard let connection = selectedConnection else { return }

        do {
            let url: URL
            if connection.type.usesEphemeralStreamURLs {
                url = connection.type.catalogPlaybackURL(serverPath: file.path)
            } else {
                url = try await streamURL(for: file)
            }

            let item: MediaItem
            if connection.type == .iptv {
                item = MediaItem(title: file.name, fileURL: url, mediaType: .movie, fileSize: file.size)
                item.isLiveStream = true
            } else if let factoryItem = MediaItemFactory.makeMediaItem(
                from: file,
                streamURL: url,
                connectionId: connection.id,
                directoryPath: currentPath
            ) {
                item = factoryItem
            } else {
                item = MediaItem(title: file.name, fileURL: url, mediaType: .movie, fileSize: file.size)
                item.serverId = file.path
                item.sourceConnectionId = connection.id
                item.originalFileName = file.name
            }
            if item.serverId == nil { item.serverId = file.path }
            if item.sourceConnectionId == nil { item.sourceConnectionId = connection.id }
            if item.originalFileName == nil { item.originalFileName = file.name }
            if item.container == nil {
                let ext = (file.name as NSString).pathExtension
                item.container = ext.isEmpty ? nil : ext.lowercased()
            }
            appState.play(persistentPlaybackItem(for: file, candidate: item, connection: connection))
        } catch {
            if connection.type == .iptv {
                markChannelPlaybackFailed(file)
            }
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    /// Files 页播放复用或写入媒体库条目，播放器写回的进度才能持久化并显示在卡片上。
    /// 扫描进行中不插入，避免与扫描器按快照插入的同路径条目重复。
    private func persistentPlaybackItem(
        for file: RemoteFile,
        candidate: MediaItem,
        connection: SavedConnection
    ) -> MediaItem {
        guard let context = modelContext,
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

    func markChannelPlaybackFailed(_ file: RemoteFile) {
        failedChannelPaths.insert(file.path)
    }

    func isChannelPlaybackFailed(_ file: RemoteFile) -> Bool {
        failedChannelPaths.contains(file.path)
    }

    // MARK: - Folder Bookmarks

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
            VanmoLogger.library.error("[MacConnections] Folder bookmark save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Connect & Scan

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
        loadingMessage = forceFullScan
            ? "全量重扫 \(connection.name)..."
            : "连接到 \(connection.name)..."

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
                "decide platform=mac type=\(connection.type.rawValue) conn=\(LibraryScanDebugLog.shortID(connection.id)) hasLocal=\(hasLocalMediaItems) missingPosters=\(missingPosterCount) scanPath=\(scanPath == nil ? "nil" : "set") partial=\(isPartialScan) shouldScan=\(shouldScanRemoteFiles)"
            )

            let scanner = MediaScanner(modelContainer: context.container)
            var shouldRefreshLibrary = true
            var partialSyncNotice: String?

            if shouldScanRemoteFiles {
                loadingMessage = forceFullScan
                    ? "全量重扫 \(connection.name)..."
                    : L10n.tr("扫描媒体文件...")
                librarySyncMessage = L10n.tr("正在同步数据...")
            } else {
                loadingMessage = "已连接 \(connection.name)"
                librarySyncMessage = nil
                shouldRefreshLibrary = false
                enqueueMissingPostersIfNeeded(
                    connection: connection,
                    context: context,
                    platform: "mac"
                )
            }

            if let mediaServer = service as? MediaServerService,
               connection.type != .emby,
               connection.type != .jellyfin {
                let since: Date? = forceFullScan ? nil : connection.lastSyncedAt
                let syncStart = Date()
                for try await page in mediaServer.streamMediaItems(since: since, pageSize: 500) {
                    _ = try await scanner.importServerMediaItems(
                        page,
                        connectionId: connection.id,
                        in: context
                    )
                }
                connection.lastSyncedAt = syncStart
                try? modelContext?.save()
            } else if connection.type != .emby && connection.type != .jellyfin, shouldScanRemoteFiles {
                let scope = LibraryScanTrigger.fileScanScope(
                    type: connection.type,
                    scanPath: scanPath,
                    isPartialScan: isPartialScan,
                    hasLocalMediaItems: hasLocalMediaItems
                ) ?? .shallowRoot
                LibraryScanDebugLog.scan("scope=\(scope.debugName) platform=mac")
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

            if !isLocal {
                await service.disconnect()
            }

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

    func requestOpenFolderBookmark(_ bookmark: FolderBookmark) {
        pendingFolderBookmarkNavigation = MacFolderBookmarkNavigationRequest(
            connectionId: bookmark.connectionId,
            path: bookmark.path,
            title: bookmark.title
        )
    }

    func openFolderBookmarkRequest(_ request: MacFolderBookmarkNavigationRequest) async -> Bool {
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

    // MARK: - Private Helpers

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
                await ensureLocalFolderAccess(for: connection.id)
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

    private func loadEPGGuide(from service: RemoteFileService, connectionID: UUID) async {
        guard let iptvService = service as? IPTVService else {
            resetIPTVState()
            return
        }

        let loadID = UUID()
        epgLoadID = loadID
        _ = await iptvService.fetchEPGGuide()
        guard epgLoadID == loadID,
              selectedConnectionID == connectionID,
              selectedConnection?.type == .iptv else {
            return
        }
        epgLoadID = nil
    }

    private func resetIPTVState() {
        epgLoadID = nil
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

    private func parentPathsLeading(to path: String) -> [String] {
        let normalized = normalizedDirectoryPath(path)
        guard normalized != "/" else { return [] }

        var segments = normalized.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return [] }
        // `/item/{id}` 是不透明 id 路径，唯一天然祖先是根，不能再造 `/item` 面包屑。
        if segments.first == "item" { return ["/"] }
        segments.removeLast()

        guard !segments.isEmpty else { return ["/"] }

        var stack: [String] = ["/"]
        var current = ""
        for segment in segments {
            current = current.isEmpty ? "/\(segment)" : (current as NSString).appendingPathComponent(segment)
            stack.append(current)
        }
        return stack
    }

    private func folderBookmark(connectionId: UUID, path: String) -> FolderBookmark? {
        guard let context = modelContext else { return nil }
        let targetConnectionId = connectionId
        let targetPath = path
        let descriptor = FetchDescriptor<FolderBookmark>(
            predicate: #Predicate<FolderBookmark> { bookmark in
                bookmark.connectionId == targetConnectionId
                    && bookmark.path == targetPath
                    && bookmark.deletedAt == nil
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

    private func fileSortPredicate(_ lhs: RemoteFile, _ rhs: RemoteFile) -> Bool {
        if lhs.isDirectory != rhs.isDirectory {
            return lhs.isDirectory && !rhs.isDirectory
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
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
        let request = MacManualSyncSessionRequest(
            connection: connection,
            initialPath: initialPath ?? connection.browserRootPath,
            isFirstSync: isFirstSync
        )
        if isFirstSync {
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
            if showErrorAlert { scanToastMessage = partialSyncNotice }
        case .cancelled:
            scanToastMessage = "同步已取消，已保留 \(result.insertedItems.count + result.updatedCount) 项变更"
        case .failed:
            partialSyncNotice = result.issues.last?.message ?? L10n.tr("同步失败")
            if showErrorAlert { scanToastMessage = partialSyncNotice }
        }
    }
}

@MainActor
enum MacConnectionDeletion {
    static func delete(
        _ connection: SavedConnection,
        appState: MacAppState,
        libraryViewModel: MacLibraryViewModel,
        connectionsViewModel: MacConnectionsViewModel,
        searchViewModel: MacSearchViewModel
    ) {
        let connectionId = connection.id
        // 先清 UI 引用，再删库，避免 SwiftData detach 后读 mediaType 崩溃。
        appState.purgeMediaState(for: connectionId)
        libraryViewModel.removeItems(forConnectionId: connectionId)
        searchViewModel.removeResults(forConnectionId: connectionId)

        Task { @MainActor in
            // 让 SwiftUI 先卸掉仍持有 MediaItem 的子路由/详情/播放器视图，再 hard-delete。
            await VideoThumbnailQueue.shared.cancelPending()
            await Task.yield()
            connectionsViewModel.deleteConnection(connection)
            await VideoThumbnailQueue.shared.resume()
            let remainingConnections = connectionsViewModel.savedConnections.filter {
                $0.id != connectionId
            }
            await libraryViewModel.refreshAfterLibrarySync(
                connections: remainingConnections,
                refreshEmbyLive: false
            )
            libraryViewModel.reload(filter: appState.selectedFilter, section: appState.selectedSection)
            // 库已物理删除：广播历史变更，让 History 页从 offset 0 整体重载，避免分页空洞。
            appState.notifyWatchHistoryDidChange()
        }
    }
}
