import SwiftUI
import SwiftData
import VanmoCore

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published private(set) var recentlyPlayed: [MediaItem] = []
    @Published private(set) var continueWatchingPosterURLs: [UUID: URL] = [:]
    @Published private(set) var continueWatchingLogoURLs: [UUID: URL] = [:]
    @Published private(set) var favorites: [MediaItem] = []
    @Published private(set) var totalFavoritesCount = 0
    @Published private(set) var favoriteMovieCount = 0
    @Published private(set) var favoriteTVShowCount = 0

    @Published private(set) var serverCollectionFolders: [UUID: [CollectionFolder]] = [:]
    @Published private(set) var embyConnectionsById: [UUID: SavedConnection] = [:]
    @Published private(set) var folderPreviews: [String: [MediaItem]] = [:]
    @Published private(set) var folderTotalCounts: [String: Int] = [:]
    @Published private(set) var hasConfiguredEmbyConnections = false
    @Published private(set) var isLoadingEmbyHome = false
    @Published private(set) var embyHomeError: String?
    @Published private(set) var serverConnectionErrors: [UUID: String] = [:]
    @Published private(set) var scannedLibraryFolders: [UUID: [CollectionFolder]] = [:]
    @Published private(set) var scannedConnectionsById: [UUID: SavedConnection] = [:]
    @Published private(set) var scannedFolderPreviews: [String: [MediaItem]] = [:]
    @Published private(set) var scannedFolderTotalCounts: [String: Int] = [:]
    @Published private(set) var folderBookmarks: [FolderBookmark] = []

    @Published private(set) var isLoading = false
    @Published private(set) var isLibraryEmpty = true

    @Published var viewMode: LibraryViewMode = .grid
    @Published var sortOption: LibrarySortOption = .addedDate
    @Published var selectedGenres: Set<String> = []
    @Published var selectedRegions: Set<String> = []

    @Published var showError = false
    @Published var errorMessage = ""

    private let highlightSectionLimit = 20
    private let folderPreviewPageSize = 12
    private let homeCollectionCache = HomeCollectionCache.shared
    private var modelContext: ModelContext?
    private(set) var hasLoadedInitial = false
    /// App 启动后是否已经向 Emby 拉过一次 live 数据并写入 SwiftData。
    /// 真值表示后续进入首页 / 切 tab 时不再触发网络请求。
    private var hasRefreshedLiveThisLaunch = false
    private var hasRestoredHomeCacheThisLaunch = false
    static let continueWatchingPreviewLimit = 5

    private var resolvedEpisodePosterCache: [UUID: URL] = [:]
    private var missingEpisodePosterIDs: Set<UUID> = []
    private var resolvedEpisodeLogoCache: [UUID: URL] = [:]
    private var missingEpisodeLogoIDs: Set<UUID> = []
    private var diskLogoCache: [UUID: URL] = [:]
    private var checkedDiskLogoIDs: Set<UUID> = []
    private var mediaCacheGeneration: UInt64 = 0

    var orderedEmbyConnections: [SavedConnection] {
        embyConnectionsById.values.sorted {
            ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast)
        }
    }

    var orderedScannedConnections: [SavedConnection] {
        scannedConnectionsById.values.sorted {
            ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast)
        }
    }

    var recentlyAddedItems: [MediaItem] {
        var seenKeys = Set<String>()
        var result: [MediaItem] = []

        let allOrderedFolders = orderedEmbyConnections.flatMap {
            homeVisibleFolders(for: $0.id)
        } + orderedScannedConnections.flatMap {
            homeVisibleScannedFolders(for: $0.id)
        }

        for folder in allOrderedFolders {
            for item in previewItems(for: folder) where !item.isDeleted && item.isInLibrary {
                let key = "\(item.sourceConnectionId?.uuidString ?? "local")::\(item.serverId ?? item.id.uuidString)"
                if seenKeys.insert(key).inserted {
                    result.append(item)
                }
            }
        }

        result.sort { $0.addedAt > $1.addedAt }
        return Array(result.prefix(12))
    }

    var recentlyAddedBadgeText: String? {
        var sources: [String] = []
        if !orderedEmbyConnections.isEmpty {
            sources.append(contentsOf: orderedEmbyConnections.prefix(2).map(\.type.displayName))
        }
        if !orderedScannedConnections.isEmpty {
            sources.append(contentsOf: orderedScannedConnections.prefix(1).map(\.name))
        }
        var seen = Set<String>()
        let uniqueSources = sources.filter { seen.insert($0).inserted }
        let embyCount = folderTotalCounts.values.reduce(0, +)
        let scannedCount = scannedFolderTotalCounts.values.reduce(0, +)
        let total = max(embyCount + scannedCount, recentlyAddedItems.count)
        var parts = uniqueSources
        if total > 0 {
            parts.append(L10n.tr("%d 项", total))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func connectionName(for item: MediaItem) -> String? {
        guard let id = item.sourceConnectionId else { return nil }
        return embyConnectionsById[id]?.name ?? scannedConnectionsById[id]?.name
    }

    func resolvedPortraitPosterURL(for item: MediaItem, in context: ModelContext?) -> URL? {
        if item.mediaType != .tvEpisode {
            return item.portraitPosterURL
        }
        if let seriesPoster = item.seriesPosterURL {
            return seriesPoster
        }
        if let cached = resolvedEpisodePosterCache[item.id] {
            return cached
        }
        if missingEpisodePosterIDs.contains(item.id) {
            return item.portraitPosterURL
        }
        if let seriesId = item.seriesId,
           let connectionId = item.sourceConnectionId {
            for items in folderPreviews.values {
                if let match = items.first(where: { $0.mediaType == .tvShow && $0.serverId == seriesId && $0.sourceConnectionId == connectionId }),
                   let url = match.posterURL {
                    resolvedEpisodePosterCache[item.id] = url
                    return url
                }
            }
            if let context {
                let descriptor = FetchDescriptor<MediaItem>(
                    predicate: #Predicate {
                        $0.serverId == seriesId && $0.sourceConnectionId == connectionId
                    }
                )
                if let match = (try? context.fetch(descriptor))?.first(where: { $0.mediaType == .tvShow && $0.posterURL != nil }),
                   let url = match.posterURL {
                    resolvedEpisodePosterCache[item.id] = url
                    return url
                }
            }
        }
        if let showTitle = item.showTitle,
           let connectionId = item.sourceConnectionId {
            for items in scannedFolderPreviews.values {
                if let match = items.first(where: { $0.showTitle == showTitle && $0.sourceConnectionId == connectionId && $0.posterURL != nil }),
                   let url = match.posterURL {
                    resolvedEpisodePosterCache[item.id] = url
                    return url
                }
            }
        }
        missingEpisodePosterIDs.insert(item.id)
        return item.portraitPosterURL
    }

    func resolvedLogoURL(for item: MediaItem, in context: ModelContext?) -> URL? {
        if let logo = item.logoURL {
            return logo
        }
        if let cached = resolvedEpisodeLogoCache[item.id] {
            return cached
        }
        if missingEpisodeLogoIDs.contains(item.id) {
            return nil
        }
        guard item.mediaType == .tvEpisode,
              let seriesId = item.seriesId,
              let connectionId = item.sourceConnectionId else {
            missingEpisodeLogoIDs.insert(item.id)
            return nil
        }
        for items in folderPreviews.values {
            if let match = items.first(where: { $0.mediaType == .tvShow && $0.serverId == seriesId && $0.sourceConnectionId == connectionId }),
               let url = match.logoURL {
                resolvedEpisodeLogoCache[item.id] = url
                return url
            }
        }
        if let context {
            let descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate {
                    $0.serverId == seriesId && $0.sourceConnectionId == connectionId
                }
            )
            if let match = (try? context.fetch(descriptor))?.first(where: { $0.mediaType == .tvShow && $0.logoURL != nil }),
               let url = match.logoURL {
                resolvedEpisodeLogoCache[item.id] = url
                return url
            }
        }
        missingEpisodeLogoIDs.insert(item.id)
        return nil
    }

    func loadCachedLogoURL(for item: MediaItem) async -> URL? {
        if let preResolved = continueWatchingLogoURLs[item.id] {
            return preResolved
        }
        if let syncLogo = resolvedLogoURL(for: item, in: modelContext) {
            return syncLogo
        }
        if let cached = diskLogoCache[item.id] {
            return cached
        }
        if checkedDiskLogoIDs.contains(item.id) {
            return nil
        }
        // 在首个 await 前同步构造好 Sendable key，避免跨挂起点访问可能被删除的 @Model。
        let generation = mediaCacheGeneration
        let itemID = item.id
        let itemKey = MetadataCacheKey.from(item)
        let seriesKey: MetadataCacheKey? = {
            guard item.mediaType == .tvEpisode, let seriesId = item.seriesId else { return nil }
            let seriesProbe = MediaItem(
                title: item.showTitle ?? item.title,
                fileURL: URL(string: "vanmo://series/\(seriesId)") ?? item.fileURL,
                mediaType: .tvShow
            )
            seriesProbe.serverId = seriesId
            seriesProbe.sourceConnectionId = item.sourceConnectionId
            return MetadataCacheKey.from(seriesProbe)
        }()

        let cache = MetadataCache.shared
        guard let rootDir = try? await cache.rootDirectoryURL() else {
            return nil
        }
        guard generation == mediaCacheGeneration,
              recentlyPlayed.prefix(Self.continueWatchingPreviewLimit).contains(where: { $0.id == itemID }) else {
            return nil
        }
        if let record = await cache.load(for: itemKey),
           let url = record.resolvedLogoURL(rootDirectory: rootDir) {
            guard generation == mediaCacheGeneration,
                  recentlyPlayed.prefix(Self.continueWatchingPreviewLimit).contains(where: { $0.id == itemID }) else {
                return nil
            }
            diskLogoCache[itemID] = url
            checkedDiskLogoIDs.insert(itemID)
            continueWatchingLogoURLs[itemID] = url
            return url
        }
        if let seriesKey,
           let record = await cache.load(for: seriesKey),
           let url = record.resolvedLogoURL(rootDirectory: rootDir) {
            guard generation == mediaCacheGeneration,
                  recentlyPlayed.prefix(Self.continueWatchingPreviewLimit).contains(where: { $0.id == itemID }) else {
                return nil
            }
            diskLogoCache[itemID] = url
            checkedDiskLogoIDs.insert(itemID)
            continueWatchingLogoURLs[itemID] = url
            return url
        }
        guard generation == mediaCacheGeneration else { return nil }
        checkedDiskLogoIDs.insert(itemID)
        return nil
    }

    private func invalidateEpisodeMediaMissCaches(includeDiskLogos: Bool = false) {
        missingEpisodePosterIDs.removeAll()
        missingEpisodeLogoIDs.removeAll()
        if includeDiskLogos {
            mediaCacheGeneration &+= 1
            checkedDiskLogoIDs.removeAll()
        }
    }

    private func refreshResolvedContinueWatchingMedia(in context: ModelContext?) {
        let visibleItems = recentlyPlayed.prefix(Self.continueWatchingPreviewLimit)
        var posters: [UUID: URL] = [:]
        var logos: [UUID: URL] = [:]
        posters.reserveCapacity(visibleItems.count)
        logos.reserveCapacity(visibleItems.count)

        for item in visibleItems {
            if let poster = resolvedPortraitPosterURL(for: item, in: context) {
                posters[item.id] = poster
            }
            if let logo = resolvedLogoURL(for: item, in: context) ?? diskLogoCache[item.id] {
                logos[item.id] = logo
            }
        }

        if continueWatchingPosterURLs != posters {
            continueWatchingPosterURLs = posters
        }
        if continueWatchingLogoURLs != logos {
            continueWatchingLogoURLs = logos
        }
    }

    var hasActiveFilters: Bool {
        !selectedGenres.isEmpty || !selectedRegions.isEmpty
    }

    func setModelContext(_ context: ModelContext) {
        self.modelContext = context
    }

    func connection(for folder: CollectionFolder) -> SavedConnection? {
        embyConnectionsById[folder.serverConnectionId] ?? scannedConnectionsById[folder.serverConnectionId]
    }

    func isFolderPreviewLoaded(_ folder: CollectionFolder) -> Bool {
        let key = folderCacheKey(for: folder)
        return folderPreviews.keys.contains(key) || scannedFolderPreviews.keys.contains(key)
    }

    func previewItems(for folder: CollectionFolder) -> [MediaItem] {
        let key = folderCacheKey(for: folder)
        return folderPreviews[key] ?? scannedFolderPreviews[key] ?? []
    }

    /// Drop in-memory MediaItem references before `modelContext.delete`, matching macOS.
    func removeItems(forConnectionId connectionId: UUID) {
        recentlyPlayed.removeAll { item in
            guard !item.isDeleted else { return true }
            return item.sourceConnectionId == connectionId
        }
        favorites.removeAll { item in
            guard !item.isDeleted else { return true }
            return item.sourceConnectionId == connectionId
        }

        let keyPrefix = "\(connectionId.uuidString)::"
        folderPreviews = folderPreviews.filter { !$0.key.hasPrefix(keyPrefix) }
        folderTotalCounts = folderTotalCounts.filter { !$0.key.hasPrefix(keyPrefix) }
        scannedFolderPreviews = scannedFolderPreviews.filter { !$0.key.hasPrefix(keyPrefix) }
        scannedFolderTotalCounts = scannedFolderTotalCounts.filter { !$0.key.hasPrefix(keyPrefix) }

        serverCollectionFolders[connectionId] = nil
        embyConnectionsById[connectionId] = nil
        scannedLibraryFolders[connectionId] = nil
        scannedConnectionsById[connectionId] = nil
        serverConnectionErrors[connectionId] = nil
        folderBookmarks.removeAll { $0.connectionId == connectionId }
        resolvedEpisodePosterCache.removeAll()
        resolvedEpisodeLogoCache.removeAll()
        diskLogoCache.removeAll()
        invalidateEpisodeMediaMissCaches(includeDiskLogos: true)
        refreshResolvedContinueWatchingMedia(in: modelContext)
    }

    /// 首页展示的媒体库：仅保留电影 / 电视剧类型，并隐藏确定为空的媒体库。
    /// 其它类型（如播放列表）仍保留在 `serverCollectionFolders` 中，只是不在首页渲染。
    func homeVisibleFolders(for connectionId: UUID) -> [CollectionFolder] {
        (serverCollectionFolders[connectionId] ?? []).filter(isFolderVisibleOnHome)
    }

    func homeVisibleScannedFolders(for connectionId: UUID) -> [CollectionFolder] {
        (scannedLibraryFolders[connectionId] ?? []).filter(isFolderVisibleOnHome)
    }

    private func isFolderVisibleOnHome(_ folder: CollectionFolder) -> Bool {
        guard folder.collectionType == .movies || folder.collectionType == .tvshows else {
            return false
        }
        // 已知总数为 0，或预览已加载但为空，视为空库并隐藏；尚未加载时先保留以展示骨架。
        let key = folderCacheKey(for: folder)
        if let total = folderTotalCounts[key] {
            return total > 0
        }
        if let total = scannedFolderTotalCounts[key] {
            return total > 0
        }
        if let preview = folderPreviews[key] {
            return !preview.isEmpty
        }
        if let preview = scannedFolderPreviews[key] {
            return !preview.isEmpty
        }
        return true
    }

    // MARK: - Initial Load

    /// 首页进入时调用。首次启动会拉一次 live 数据写入 SwiftData，再读 SwiftData；
    /// 之后切 tab 重新进入会立即返回，避免重复刷新闪烁。
    func loadInitialSections(connections: [SavedConnection]) async {
        guard let context = modelContext else { return }

        if hasLoadedInitial {
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            await restoreHomeCacheIfNeeded(connections: connections)
            let playedChanged = try await reloadHighlights(in: context, connections: connections)
            try await loadScannedLibraries(connections: connections, in: context)
            try loadFolderBookmarks(connections: connections, in: context)
            invalidateEpisodeMediaMissCaches()
            if !playedChanged {
                refreshResolvedContinueWatchingMedia(in: context)
            }
            updateLibraryEmptyState(connections: connections)

            if !hasRefreshedLiveThisLaunch {
                hasRefreshedLiveThisLaunch = true
                refreshEmbyHomeInBackground(
                    connections: connections,
                    in: context,
                    refreshFolderPreviews: !hasRestoredHomeCacheThisLaunch
                )
            }

            hasLoadedInitial = true
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    /// 数据同步完成后（用户新连接服务器）重读 SwiftData，并对 Emby 服务器再做一次 live 刷新。
    func refreshAfterLibrarySync(connections: [SavedConnection]) async {
        guard let context = modelContext else { return }

        do {
            invalidateEpisodeMediaMissCaches(includeDiskLogos: true)
            await refreshEmbyAndPersist(
                connections: connections,
                in: context,
                refreshFolderPreviews: true
            )
            let playedChanged = try await reloadHighlights(in: context, connections: connections)
            try await loadScannedLibraries(connections: connections, in: context)
            try loadFolderBookmarks(connections: connections, in: context)
            invalidateEpisodeMediaMissCaches()
            if !playedChanged {
                refreshResolvedContinueWatchingMedia(in: context)
            }
            updateLibraryEmptyState(connections: connections)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    /// 首页服务器状态胶囊手动触发：强制重新拉取 live 数据并刷新 SwiftData。
    func refreshEmbyHome(connections: [SavedConnection]) async {
        guard let context = modelContext else { return }
        invalidateEpisodeMediaMissCaches(includeDiskLogos: true)
        await refreshEmbyAndPersist(
            connections: connections,
            in: context,
            refreshFolderPreviews: true
        )
        do {
            let playedChanged = try await reloadHighlights(in: context, connections: connections)
            try await loadScannedLibraries(connections: connections, in: context)
            try loadFolderBookmarks(connections: connections, in: context)
            invalidateEpisodeMediaMissCaches()
            if !playedChanged {
                refreshResolvedContinueWatchingMedia(in: context)
            }
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
        updateLibraryEmptyState(connections: connections)
    }

    func refreshFolderBookmarks(connections: [SavedConnection]) {
        guard let context = modelContext else { return }
        do {
            try loadFolderBookmarks(connections: connections, in: context)
            updateLibraryEmptyState(connections: connections)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    /// 收藏变化后轻量刷新：仅重读 SwiftData 高亮数据（继续观看 / 收藏分区），
    /// 不触发 Emby 网络请求。收藏/取消收藏已同步服务端并落盘，本地重读即可，
    /// 避免全量刷新带来的延迟，也不受「Emby 刷新中直接丢弃」的影响。
    func refreshFavoritesAfterChange(connections: [SavedConnection]) async {
        guard let context = modelContext else { return }
        do {
            try await reloadHighlights(in: context, connections: connections)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
        updateLibraryEmptyState(connections: connections)
    }

    /// 退出全屏播放器后立即刷新本地「继续观看」列表及首页预览缓存中的播放进度。
    func refreshPlaybackProgressAfterDismiss(connections: [SavedConnection]) async {
        guard let context = modelContext else { return }
        var previewItemsToSync: [MediaItem] = []
        for items in folderPreviews.values {
            previewItemsToSync.append(contentsOf: items)
        }
        for items in scannedFolderPreviews.values {
            previewItemsToSync.append(contentsOf: items)
        }
        PlaybackProgressPersistence.syncStates(for: previewItemsToSync, in: context)
        do {
            try await reloadHighlights(in: context, connections: connections)
        } catch {
            VanmoLogger.library.error("[LibraryHome] refresh highlights after player dismiss failed: \(error.localizedDescription)")
        }
        updateLibraryEmptyState(connections: connections)
        await persistHomeCache()
    }

    // MARK: - Emby Live Refresh + Persist

    private func refreshEmbyAndPersist(
        connections: [SavedConnection],
        in context: ModelContext,
        refreshFolderPreviews: Bool = true
    ) async {
        let embyConnections = embyLikeConnections(from: connections)
        hasConfiguredEmbyConnections = !embyConnections.isEmpty
        guard !embyConnections.isEmpty else {
            serverCollectionFolders = [:]
            embyConnectionsById = [:]
            folderPreviews = [:]
            folderTotalCounts = [:]
            serverConnectionErrors = [:]
            await homeCollectionCache.clear()
            return
        }

        if isLoadingEmbyHome {
            return
        }

        isLoadingEmbyHome = true
        embyHomeError = nil
        defer { isLoadingEmbyHome = false }

        let activeConnectionIds = Set(embyConnections.map(\.id))
        var foldersByServer = serverCollectionFolders.filter { activeConnectionIds.contains($0.key) }
        var connectionsById = Dictionary(uniqueKeysWithValues: embyConnections.map { ($0.id, $0) })
        var errorsByServer = serverConnectionErrors.filter { activeConnectionIds.contains($0.key) }
        var firstError: String?

        for connection in embyConnections {
            do {
                let service = try await EmbyConnectionHelper.connect(connection)
                defer { Task { await service.disconnect() } }

                let folders = try await service.fetchVirtualFolders(
                    connectionId: connection.id,
                    connectionName: connection.name
                )
                let resume = try await service.fetchResumeItems(limit: highlightSectionLimit)
                let serverFavorites = try await service.fetchFavoriteItems()

                connectionsById[connection.id] = connection
                foldersByServer[connection.id] = folders
                errorsByServer.removeValue(forKey: connection.id)

                // 增量：先让该服务器的媒体库区块出现（骨架），预览随后逐个填充。
                serverCollectionFolders[connection.id] = folders
                embyConnectionsById[connection.id] = connection
                serverConnectionErrors.removeValue(forKey: connection.id)

                let liveItems = resume + serverFavorites
                if !liveItems.isEmpty {
                    do {
                        let scanner = MediaScanner(modelContainer: context.container)
                        _ = try await scanner.importServerMediaItems(
                            liveItems,
                            connectionId: connection.id,
                            in: context
                        )
                    } catch {
                        VanmoLogger.network.error(
                            "[LibraryHome] persist live items failed for \(connection.name): \(error.localizedDescription)"
                        )
                    }
                }

                if refreshFolderPreviews {
                    await fetchFolderPreviewsConcurrently(
                        folders: folders,
                        connection: connection,
                        service: service
                    )
                } else {
                    syncFolderPreviewProgress(from: liveItems, connectionId: connection.id)
                }
            } catch {
                firstError = firstError ?? error.localizedDescription
                connectionsById[connection.id] = connection
                foldersByServer.removeValue(forKey: connection.id)
                errorsByServer[connection.id] = error.localizedDescription
                serverCollectionFolders.removeValue(forKey: connection.id)
                embyConnectionsById[connection.id] = connection
                serverConnectionErrors[connection.id] = error.localizedDescription
                VanmoLogger.network.error("[LibraryHome] refresh failed for \(connection.name): \(error.localizedDescription)")
            }
        }

        let activeFolderKeys = Set(foldersByServer.values.flatMap { folders in
            folders.map { folderCacheKey(for: $0) }
        })
        folderPreviews = folderPreviews.filter { activeFolderKeys.contains($0.key) }
        folderTotalCounts = folderTotalCounts.filter { activeFolderKeys.contains($0.key) }

        serverCollectionFolders = foldersByServer
        embyConnectionsById = connectionsById
        serverConnectionErrors = errorsByServer
        embyHomeError = firstError
        await persistHomeCache()
    }

    /// 并发拉取媒体库文件夹预览（并发上限 6），每个文件夹完成即增量刷新 UI。
    /// 网络请求在并发子任务中进行，返回 Sendable 的 `ServerItemsPage`；
    /// `MediaItem`（SwiftData `@Model`）统一在 MainActor 上创建，避免跨线程。
    private func fetchFolderPreviewsConcurrently(
        folders: [CollectionFolder],
        connection: SavedConnection,
        service: EmbyService,
        maxConcurrent: Int = 6
    ) async {
        let connectionId = connection.id
        let pageSize = folderPreviewPageSize

        await withTaskGroup(of: (String, String, ServerItemsPage?).self) { group in
            var iterator = folders.makeIterator()

            func submit(_ folder: CollectionFolder) {
                let key = folderCacheKey(for: folder)
                let folderId = folder.id
                let folderName = folder.name
                let collectionType = folder.collectionType
                group.addTask {
                    let page = try? await service.fetchCollectionFolderItems(
                        parentId: folderId,
                        collectionType: collectionType,
                        startIndex: 0,
                        pageSize: pageSize,
                        sortBy: "DateCreated",
                        sortOrder: "Descending"
                    )
                    return (key, folderName, page)
                }
            }

            var inFlight = 0
            while inFlight < maxConcurrent, let folder = iterator.next() {
                submit(folder)
                inFlight += 1
            }

            var pendingPreviews: [String: [MediaItem]] = [:]
            var pendingCounts: [String: Int] = [:]
            var lastFlushAt = CFAbsoluteTimeGetCurrent()

            @MainActor func flushPendingIfNeeded(force: Bool) {
                guard !pendingPreviews.isEmpty || !pendingCounts.isEmpty else { return }
                let elapsed = CFAbsoluteTimeGetCurrent() - lastFlushAt
                guard force || pendingPreviews.count >= 3 || elapsed >= 0.12 else { return }
                var nextPreviews = folderPreviews
                var nextCounts = folderTotalCounts
                for (key, value) in pendingPreviews {
                    nextPreviews[key] = value
                }
                for (key, value) in pendingCounts {
                    nextCounts[key] = value
                }
                pendingPreviews.removeAll(keepingCapacity: true)
                pendingCounts.removeAll(keepingCapacity: true)
                lastFlushAt = CFAbsoluteTimeGetCurrent()
                folderPreviews = nextPreviews
                folderTotalCounts = nextCounts
                invalidateEpisodeMediaMissCaches()
                refreshResolvedContinueWatchingMedia(in: modelContext)
            }

            for await (key, folderName, page) in group {
                inFlight -= 1
                if let page {
                    let mapped = page.items.map { serverItem in
                        let item = ServerMediaItemMapper.makeMediaItem(from: serverItem)
                        item.sourceConnectionId = connectionId
                        return item
                    }
                    pendingPreviews[key] = sortedByNewestFirst(mapped)
                    pendingCounts[key] = page.totalRecordCount
                } else {
                    pendingPreviews[key] = []
                    VanmoLogger.network.error("[LibraryHome] folder preview failed for \(folderName)")
                }
                flushPendingIfNeeded(force: false)

                if let folder = iterator.next() {
                    submit(folder)
                    inFlight += 1
                }
            }
            flushPendingIfNeeded(force: true)
        }
    }

    // MARK: - Home Collection Cache

    private func restoreHomeCacheIfNeeded(connections: [SavedConnection]) async {
        let embyConnections = embyLikeConnections(from: connections)
        hasConfiguredEmbyConnections = !embyConnections.isEmpty
        guard !embyConnections.isEmpty else {
            await homeCollectionCache.clear()
            return
        }

        guard let snapshot = await homeCollectionCache.load() else { return }
        let activeConnectionsById = Dictionary(uniqueKeysWithValues: embyConnections.map { ($0.id, $0) })

        var restoredFoldersByServer: [UUID: [CollectionFolder]] = [:]
        var restoredConnectionsById: [UUID: SavedConnection] = [:]
        var restoredPreviewsByFolder: [String: [MediaItem]] = [:]
        var restoredTotalCountsByFolder: [String: Int] = [:]

        for connectionCache in snapshot.connections {
            guard let connection = activeConnectionsById[connectionCache.connectionId] else { continue }

            let folders = connectionCache.folders.map { folderCache in
                CollectionFolder(
                    id: folderCache.id,
                    name: folderCache.name,
                    collectionType: folderCache.collectionType,
                    posterURL: folderCache.posterURL,
                    serverConnectionId: connection.id,
                    serverConnectionName: connection.name
                )
            }

            guard !folders.isEmpty else { continue }
            restoredFoldersByServer[connection.id] = folders
            restoredConnectionsById[connection.id] = connection

            for folderCache in connectionCache.folders {
                let key = folderCacheKey(connectionId: connection.id, folderId: folderCache.id)
                let mapped = folderCache.preview.map { cache in
                    let item = makePreviewItem(from: cache)
                    item.sourceConnectionId = connection.id
                    return item
                }
                restoredPreviewsByFolder[key] = sortedByNewestFirst(mapped)
                if let totalCount = folderCache.totalCount {
                    restoredTotalCountsByFolder[key] = totalCount
                }
            }
        }

        guard !restoredFoldersByServer.isEmpty else { return }
        serverCollectionFolders = restoredFoldersByServer
        embyConnectionsById = restoredConnectionsById
        folderPreviews = restoredPreviewsByFolder
        folderTotalCounts = restoredTotalCountsByFolder
        hasRestoredHomeCacheThisLaunch = true
    }

    private func makePreviewItem(from cache: HomePreviewItemCache) -> MediaItem {
        let item = MediaItem(
            title: cache.title,
            fileURL: cache.streamURL,
            mediaType: MediaType(rawValue: cache.mediaType) ?? .other,
            duration: cache.duration
        )
        item.serverId = cache.serverId
        item.showTitle = cache.showTitle
        item.seasonNumber = cache.seasonNumber
        item.episodeNumber = cache.episodeNumber
        item.posterURL = cache.posterURL
        item.year = cache.year
        item.rating = cache.rating
        item.lastPlaybackPosition = cache.lastPlaybackPosition
        return item
    }

    private func syncFolderPreviewProgress(from liveItems: [ServerMediaItem], connectionId: UUID) {
        guard !liveItems.isEmpty else { return }
        let byServerId = Dictionary(
            liveItems.map { ($0.serverId, $0) },
            uniquingKeysWith: { first, second in
                first.lastPlaybackPosition >= second.lastPlaybackPosition ? first : second
            }
        )
        let prefix = "\(connectionId.uuidString)::"
        for (key, items) in folderPreviews where key.hasPrefix(prefix) {
            for preview in items {
                guard let serverId = preview.serverId, let live = byServerId[serverId] else { continue }
                if live.lastPlaybackPosition > 0 || preview.lastPlaybackPosition > 0 {
                    preview.lastPlaybackPosition = live.lastPlaybackPosition
                }
                if let lastPlayedAt = live.lastPlayedAt {
                    preview.lastPlayedAt = lastPlayedAt
                }
            }
        }
    }

    private func persistHomeCache() async {
        let snapshot = makeHomeCacheSnapshot()
        guard !snapshot.connections.isEmpty else {
            await homeCollectionCache.clear()
            return
        }
        await homeCollectionCache.save(snapshot)
    }

    private func makeHomeCacheSnapshot() -> HomeCollectionCacheSnapshot {
        let connectionCaches = orderedEmbyConnections.compactMap { connection -> HomeConnectionCache? in
            guard let folders = serverCollectionFolders[connection.id], !folders.isEmpty else {
                return nil
            }

            let folderCaches = folders.map { folder in
                let key = folderCacheKey(for: folder)
                return HomeFolderCache(
                    id: folder.id,
                    name: folder.name,
                    collectionType: folder.collectionType,
                    posterURL: folder.posterURL,
                    totalCount: folderTotalCounts[key],
                    preview: (folderPreviews[key] ?? []).map(makePreviewCache)
                )
            }

            return HomeConnectionCache(
                connectionId: connection.id,
                connectionName: connection.name,
                folders: folderCaches
            )
        }

        return HomeCollectionCacheSnapshot(connections: connectionCaches)
    }

    private func makePreviewCache(from item: MediaItem) -> HomePreviewItemCache {
        HomePreviewItemCache(
            serverId: item.serverId,
            title: item.title,
            showTitle: item.showTitle,
            seasonNumber: item.seasonNumber,
            episodeNumber: item.episodeNumber,
            mediaType: item.mediaType.rawValue,
            posterURL: item.posterURL,
            year: item.year,
            rating: item.rating,
            lastPlaybackPosition: item.lastPlaybackPosition,
            duration: item.duration,
            streamURL: item.fileURL
        )
    }

    private func refreshEmbyHomeInBackground(
        connections: [SavedConnection],
        in context: ModelContext,
        refreshFolderPreviews: Bool
    ) {
        Task { [weak self] in
            guard let self else { return }
            await self.refreshEmbyAndPersist(
                connections: connections,
                in: context,
                refreshFolderPreviews: refreshFolderPreviews
            )
            do {
                try await self.reloadHighlights(in: context, connections: connections)
                try await self.loadScannedLibraries(connections: connections, in: context)
                self.invalidateEpisodeMediaMissCaches()
                self.refreshResolvedContinueWatchingMedia(in: context)
            } catch {
                self.errorMessage = error.localizedDescription
                self.showError = true
            }
            self.updateLibraryEmptyState(connections: connections)
        }
    }

    // MARK: - Item Actions

    func toggleFavorite(_ item: MediaItem) {
        item.isFavorite.toggle()
        if item.isFavoriteCloudSynced, let context = modelContext {
            CloudSyncCoordinator.shared.markMediaFavoriteChanged(item, in: context)
            try? context.save()
            CloudSyncCoordinator.shared.requestSync(reason: "favorite", context: context)
        } else {
            try? modelContext?.save()
        }
        updateFavoriteSnapshot(afterToggling: item)
    }

    func markAsWatched(_ item: MediaItem) {
        item.isWatched = true
        if item.isProgressCloudSynced, let context = modelContext {
            CloudSyncCoordinator.shared.markMediaProgressChanged(item, in: context)
            try? context.save()
            CloudSyncCoordinator.shared.requestSync(reason: "watched", context: context)
        } else {
            try? modelContext?.save()
        }

        guard item.serverId != nil else { return }
        let snapshot = try? MediaServerConnectionResolver.snapshot(for: item, in: modelContext)
        Task {
            do {
                try await EmbyPlayedUpdater.setPlayed(
                    item,
                    isPlayed: true,
                    connection: snapshot
                )
            } catch {
                VanmoLogger.network.error(
                    "[EmbyPlayback] mark watched failed: \(error.localizedDescription)"
                )
            }
        }
    }

    func deleteItem(_ item: MediaItem) {
        let wasFavorite = item.isFavorite
        modelContext?.delete(item)
        try? modelContext?.save()

        recentlyPlayed.removeAll { $0.id == item.id }
        favorites.removeAll { $0.id == item.id }
        if wasFavorite {
            totalFavoritesCount = max(0, totalFavoritesCount - 1)
            if item.mediaType == .movie {
                favoriteMovieCount = max(0, favoriteMovieCount - 1)
            } else if item.mediaType == .tvShow {
                favoriteTVShowCount = max(0, favoriteTVShowCount - 1)
            }
        }
    }

    // MARK: - SwiftData Read

    private struct ScannedShowPreviewDTO: Sendable {
        let title: String
        let fileURL: URL
        let fileSize: Int64
        let duration: TimeInterval
        let posterURL: URL?
        let backdropURL: URL?
        let year: Int?
        let rating: Double?
        let showTitle: String?
        let sourceConnectionId: UUID?
        let serverId: String?
        let addedAt: Date
    }

    private struct ScannedConnectionSnapshot: Sendable {
        let connectionId: UUID
        let moviePreviewIDs: [PersistentIdentifier]
        let movieTotalCount: Int
        let showPreviews: [ScannedShowPreviewDTO]
        let showTotalCount: Int
    }

    private func loadScannedLibraries(
        connections: [SavedConnection],
        in context: ModelContext
    ) async throws {
        let scannedConnections = scannableConnections(from: connections)
        guard !scannedConnections.isEmpty else {
            if !scannedLibraryFolders.isEmpty { scannedLibraryFolders = [:] }
            if !scannedConnectionsById.isEmpty { scannedConnectionsById = [:] }
            if !scannedFolderPreviews.isEmpty { scannedFolderPreviews = [:] }
            if !scannedFolderTotalCounts.isEmpty { scannedFolderTotalCounts = [:] }
            return
        }

        let container = context.container
        let connectionIDs = scannedConnections.map(\.id)
        let previewLimit = folderPreviewPageSize

        let snapshots = try await Task.detached(priority: .userInitiated) {
            let bgCtx = ModelContext(container)
            var results: [ScannedConnectionSnapshot] = []
            results.reserveCapacity(connectionIDs.count)

            for connectionId in connectionIDs {
                let descriptor = FetchDescriptor<MediaItem>(
                    predicate: #Predicate<MediaItem> {
                        $0.sourceConnectionId == connectionId && $0.isInLibrary
                    },
                    sortBy: [SortDescriptor(\.addedAt, order: .reverse)]
                )
                let items = try bgCtx.fetch(descriptor)
                guard !items.isEmpty else {
                    results.append(ScannedConnectionSnapshot(
                        connectionId: connectionId,
                        moviePreviewIDs: [],
                        movieTotalCount: 0,
                        showPreviews: [],
                        showTotalCount: 0
                    ))
                    continue
                }

                let movieItems = items.filter { $0.mediaType == .movie }
                let showItems = ScannedShowGrouping.previewItems(from: items)
                    .sorted { $0.addedAt > $1.addedAt }
                // `ScannedShowGrouping.previewItems` 返回未插入 context 的临时对象，
                // 不可跨线程传递 `persistentModelID`，改用 Sendable DTO 带回主线程实例化。
                let showDTOs = showItems.prefix(previewLimit).map { item in
                    ScannedShowPreviewDTO(
                        title: item.title,
                        fileURL: item.fileURL,
                        fileSize: item.fileSize,
                        duration: item.duration,
                        posterURL: item.posterURL,
                        backdropURL: item.backdropURL,
                        year: item.year,
                        rating: item.rating,
                        showTitle: item.showTitle,
                        sourceConnectionId: item.sourceConnectionId,
                        serverId: item.serverId,
                        addedAt: item.addedAt
                    )
                }

                results.append(ScannedConnectionSnapshot(
                    connectionId: connectionId,
                    moviePreviewIDs: Array(movieItems.prefix(previewLimit).map(\.persistentModelID)),
                    movieTotalCount: movieItems.count,
                    showPreviews: Array(showDTOs),
                    showTotalCount: showItems.count
                ))
            }
            return results
        }.value

        let connectionsLookup = Dictionary(uniqueKeysWithValues: scannedConnections.map { ($0.id, $0) })
        var foldersByConnection: [UUID: [CollectionFolder]] = [:]
        var connectionsById: [UUID: SavedConnection] = [:]
        var previewsByFolder: [String: [MediaItem]] = [:]
        var totalCountsByFolder: [String: Int] = [:]

        for snapshot in snapshots {
            guard let connection = connectionsLookup[snapshot.connectionId] else { continue }
            guard snapshot.movieTotalCount > 0 || snapshot.showTotalCount > 0 else {
                LibraryScanDebugLog.scan(
                    "home hide conn=\(LibraryScanDebugLog.shortID(connection.id)) type=\(connection.type.rawValue) reason=noItems"
                )
                continue
            }

            var folders: [CollectionFolder] = []
            if snapshot.movieTotalCount > 0 {
                let folder = makeScannedFolder(
                    id: scannedFolderId(connectionId: connection.id, collectionType: .movies),
                    name: L10n.tr("电影"),
                    collectionType: .movies,
                    connection: connection
                )
                folders.append(folder)
                let key = folderCacheKey(for: folder)
                previewsByFolder[key] = snapshot.moviePreviewIDs.compactMap { context.model(for: $0) as? MediaItem }
                totalCountsByFolder[key] = snapshot.movieTotalCount
            }

            if snapshot.showTotalCount > 0 {
                let folder = makeScannedFolder(
                    id: scannedFolderId(connectionId: connection.id, collectionType: .tvshows),
                    name: L10n.tr("电视剧"),
                    collectionType: .tvshows,
                    connection: connection
                )
                folders.append(folder)
                let key = folderCacheKey(for: folder)
                previewsByFolder[key] = snapshot.showPreviews.map { dto in
                    let item = MediaItem(
                        title: dto.title,
                        fileURL: dto.fileURL,
                        mediaType: .tvShow,
                        fileSize: dto.fileSize,
                        duration: dto.duration
                    )
                    item.posterURL = dto.posterURL
                    item.backdropURL = dto.backdropURL
                    item.year = dto.year
                    item.rating = dto.rating
                    item.showTitle = dto.showTitle
                    item.sourceConnectionId = dto.sourceConnectionId
                    item.serverId = dto.serverId
                    item.addedAt = dto.addedAt
                    return item
                }
                totalCountsByFolder[key] = snapshot.showTotalCount
            }

            guard !folders.isEmpty else { continue }
            foldersByConnection[connection.id] = folders
            connectionsById[connection.id] = connection
        }

        let sameCounts = scannedFolderTotalCounts == totalCountsByFolder
        let sameFolderIDs = Set(scannedLibraryFolders.keys) == Set(foldersByConnection.keys)
            && foldersByConnection.allSatisfy { connId, nextFolders in
                let currentFolders = scannedLibraryFolders[connId] ?? []
                return currentFolders.count == nextFolders.count
                    && zip(currentFolders, nextFolders).allSatisfy { $0.id == $1.id && $0.name == $1.name }
            }
        let samePreviews = sameFolderIDs
            && Set(scannedFolderPreviews.keys) == Set(previewsByFolder.keys)
            && previewsByFolder.allSatisfy { key, nextItems in
                let currentItems = scannedFolderPreviews[key] ?? []
                return currentItems.count == nextItems.count
                    && zip(currentItems, nextItems).allSatisfy { lhs, rhs in
                        lhs.serverId == rhs.serverId
                            && lhs.title == rhs.title
                            && lhs.posterURL == rhs.posterURL
                            && lhs.addedAt == rhs.addedAt
                    }
            }

        if !sameFolderIDs {
            scannedLibraryFolders = foldersByConnection
        }
        if Set(scannedConnectionsById.keys) != Set(connectionsById.keys) {
            scannedConnectionsById = connectionsById
        }
        if !samePreviews {
            scannedFolderPreviews = previewsByFolder
        }
        if !sameCounts {
            scannedFolderTotalCounts = totalCountsByFolder
        }
        LibraryScanDebugLog.scan(
            "home platform=ios visibleConnections=\(foldersByConnection.count) movieRows=\(foldersByConnection.values.flatMap { $0 }.filter { $0.collectionType == .movies }.count) showRows=\(foldersByConnection.values.flatMap { $0 }.filter { $0.collectionType == .tvshows }.count)"
        )
    }

    private func loadFolderBookmarks(
        connections: [SavedConnection],
        in context: ModelContext
    ) throws {
        let activeConnectionIds = Set(connections.map(\.id))
        let descriptor = FetchDescriptor<FolderBookmark>(
            sortBy: [SortDescriptor(\.addedAt, order: .reverse)]
        )
        let nextBookmarks = try context.fetch(descriptor).filter { bookmark in
            bookmark.deletedAt == nil && activeConnectionIds.contains(bookmark.connectionId)
        }
        let isSame = nextBookmarks.count == folderBookmarks.count && zip(nextBookmarks, folderBookmarks).allSatisfy { lhs, rhs in
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.connectionName == rhs.connectionName && lhs.path == rhs.path
        }
        if !isSame {
            folderBookmarks = nextBookmarks
        }
    }

    private func makeScannedFolder(
        id: String,
        name: String,
        collectionType: EmbyCollectionType,
        connection: SavedConnection
    ) -> CollectionFolder {
        CollectionFolder(
            id: id,
            name: name,
            collectionType: collectionType,
            posterURL: nil,
            serverConnectionId: connection.id,
            serverConnectionName: connection.name
        )
    }

    private func scannedFolderId(
        connectionId: UUID,
        collectionType: EmbyCollectionType
    ) -> String {
        "scanned-\(connectionId.uuidString)-\(collectionType.rawValue)"
    }

    private func sortedByNewestFirst(_ items: [MediaItem]) -> [MediaItem] {
        items.sorted { $0.addedAt > $1.addedAt }
    }

    @discardableResult
    private func reloadHighlights(
        in context: ModelContext,
        connections: [SavedConnection]
    ) async throws -> Bool {
        let snapshot = try await loadHighlightSnapshot(
            in: context,
            connections: connections
        )
        let nextPlayed = snapshot.playedIds.compactMap { context.model(for: $0) as? MediaItem }
        let nextFavorites = snapshot.favoriteIds.compactMap { context.model(for: $0) as? MediaItem }

        let playedChanged = nextPlayed.count != recentlyPlayed.count
            || zip(nextPlayed, recentlyPlayed).contains { $0.persistentModelID != $1.persistentModelID }
        if playedChanged {
            recentlyPlayed = nextPlayed
            refreshResolvedContinueWatchingMedia(in: context)
        }

        let favoritesChanged = nextFavorites.count != favorites.count
            || zip(nextFavorites, favorites).contains { $0.persistentModelID != $1.persistentModelID }
        if favoritesChanged {
            favorites = nextFavorites
        }
        if totalFavoritesCount != snapshot.favoriteTotal {
            totalFavoritesCount = snapshot.favoriteTotal
        }
        if favoriteMovieCount != snapshot.favoriteMovieCount {
            favoriteMovieCount = snapshot.favoriteMovieCount
        }
        if favoriteTVShowCount != snapshot.favoriteTVShowCount {
            favoriteTVShowCount = snapshot.favoriteTVShowCount
        }
        return playedChanged
    }

    private func loadHighlightSnapshot(
        in context: ModelContext,
        connections: [SavedConnection]
    ) async throws -> InitialSnapshot {
        let container = context.container
        let limit = highlightSectionLimit
        let visibleConnectionIds = Set(connections.map(\.id))
        let mediaServerConnectionIds = Set(connections.filter(\.type.isMediaServer).map(\.id))
        let hiddenConnectionIds = Set(serverConnectionErrors.keys)
        let cachedRecordKeys = await MetadataCache.shared.existingRecordKeys()

        return try await Task.detached(priority: .userInitiated) {
            let bgCtx = ModelContext(container)
            func isVisibleHighlight(_ item: MediaItem) -> Bool {
                guard item.isInLibrary,
                      !DirectLinkLibrary.isDirectLink(item),
                      let sourceConnectionId = item.sourceConnectionId else {
                    return false
                }
                if hiddenConnectionIds.contains(sourceConnectionId) {
                    return false
                }
                return visibleConnectionIds.contains(sourceConnectionId)
            }

            // 继续观看：lastPlayedAt 非空即视为可恢复播放，不再额外按 mediaType 过滤，
            // 让 Emby resume API 返回的 Episode 也能进入这个区。
            // 非媒体服务器（扫描入库文件类）仅保留已成功获取元数据的条目。
            let playedDescriptor = FetchDescriptor<MediaItem>(
                predicate: Self.recentlyPlayedPredicate,
                sortBy: [SortDescriptor(\.lastPlayedAt, order: .reverse)]
            )
            let playedItems = try bgCtx.fetch(playedDescriptor).filter { item in
                guard isVisibleHighlight(item),
                      let sourceConnectionId = item.sourceConnectionId else {
                    return false
                }
                if item.mediaType == .tvShow, item.fileURL.scheme == "vanmo" {
                    return false
                }
                if mediaServerConnectionIds.contains(sourceConnectionId) {
                    return true
                }
                return LibraryMetadataEnricher.hasResolvedMetadata(for: item, cachedRecordKeys: cachedRecordKeys)
            }

            let favoriteItems = try bgCtx.fetch(Self.favoriteDescriptor).filter(isVisibleHighlight)

            return InitialSnapshot(
                playedIds: Array(playedItems.prefix(limit).map(\.persistentModelID)),
                favoriteIds: Array(favoriteItems.prefix(limit).map(\.persistentModelID)),
                favoriteTotal: favoriteItems.count,
                favoriteMovieCount: favoriteItems.filter { $0.mediaType == .movie }.count,
                favoriteTVShowCount: favoriteItems.filter { $0.mediaType == .tvShow }.count
            )
        }.value
    }

    private func updateFavoriteSnapshot(afterToggling item: MediaItem) {
        if item.isFavorite {
            totalFavoritesCount += favorites.contains(where: { $0.id == item.id }) ? 0 : 1
            if item.mediaType == .movie {
                favoriteMovieCount += 1
            } else if item.mediaType == .tvShow {
                favoriteTVShowCount += 1
            }
            favorites.removeAll { $0.id == item.id }
            favorites.insert(item, at: 0)
            if favorites.count > highlightSectionLimit {
                favorites.removeLast(favorites.count - highlightSectionLimit)
            }
        } else {
            totalFavoritesCount = max(0, totalFavoritesCount - 1)
            if item.mediaType == .movie {
                favoriteMovieCount = max(0, favoriteMovieCount - 1)
            } else if item.mediaType == .tvShow {
                favoriteTVShowCount = max(0, favoriteTVShowCount - 1)
            }
            favorites.removeAll { $0.id == item.id }
        }
    }

    private func updateLibraryEmptyState(connections: [SavedConnection]) {
        let hasCollectionFolders = serverCollectionFolders.values.contains { !$0.isEmpty }
        let hasScannedLibraryFolders = scannedLibraryFolders.values.contains { !$0.isEmpty }
        let hasFolderBookmarks = !folderBookmarks.isEmpty
        let hasRelevantConnection = !connections.isEmpty
        let nextIsEmpty =
            recentlyPlayed.isEmpty &&
            favorites.isEmpty &&
            !hasCollectionFolders &&
            !hasScannedLibraryFolders &&
            !hasFolderBookmarks &&
            !hasRelevantConnection
        if isLibraryEmpty != nextIsEmpty {
            isLibraryEmpty = nextIsEmpty
        }
    }

    private func embyLikeConnections(from connections: [SavedConnection]) -> [SavedConnection] {
        return connections.filter { connection in
            connection.type == .emby || connection.type == .jellyfin
        }
    }

    /// 通过 MediaScanner 扫描入库、并以本地 MediaItem 聚合到首页「扫描媒体库」的连接。
    /// 排除 Emby/Jellyfin（走服务端合集 API）与 IPTV（直播频道不归入电影/电视剧库）。
    private func scannableConnections(from connections: [SavedConnection]) -> [SavedConnection] {
        return connections.filter { connection in
            switch connection.type {
            case .emby, .jellyfin, .iptv:
                return false
            default:
                return true
            }
        }
    }

    private nonisolated func folderCacheKey(for folder: CollectionFolder) -> String {
        folderCacheKey(connectionId: folder.serverConnectionId, folderId: folder.id)
    }

    private nonisolated func folderCacheKey(connectionId: UUID, folderId: String) -> String {
        "\(connectionId.uuidString)::\(folderId)"
    }

    private struct InitialSnapshot: Sendable {
        let playedIds: [PersistentIdentifier]
        let favoriteIds: [PersistentIdentifier]
        let favoriteTotal: Int
        let favoriteMovieCount: Int
        let favoriteTVShowCount: Int
    }

    private nonisolated static var recentlyPlayedPredicate: Predicate<MediaItem> {
        #Predicate<MediaItem> { item in
            item.lastPlayedAt != nil
        }
    }

    private nonisolated static var favoriteDescriptor: FetchDescriptor<MediaItem> {
        FetchDescriptor(
            predicate: #Predicate<MediaItem> { item in
                item.isFavorite
            },
            sortBy: [SortDescriptor(\.addedAt, order: .reverse)]
        )
    }
}

// MARK: - Supporting Types

enum LibraryViewMode: String, Sendable {
    case grid, list
    var icon: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}

enum LibrarySortOption: String, CaseIterable, Sendable {
    case addedDate, title, year, rating

    var displayName: String {
        switch self {
        case .addedDate: return L10n.tr("添加日期")
        case .title: return L10n.tr("标题")
        case .year: return L10n.tr("年份")
        case .rating: return L10n.tr("评分")
        }
    }
}

extension Notification.Name {
    static let mediaFavoriteDidChange = Notification.Name("mediaFavoriteDidChange")
    static let connectionLocalMediaWillDelete = Notification.Name("connectionLocalMediaWillDelete")
}
