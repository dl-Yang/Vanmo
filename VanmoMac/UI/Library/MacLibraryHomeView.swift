import SwiftUI
import SwiftData
import VanmoCore

struct MacLibraryHomeView: View {
    @EnvironmentObject private var appState: MacAppState
    @EnvironmentObject private var libraryViewModel: MacLibraryViewModel
    @EnvironmentObject private var connectionsViewModel: MacConnectionsViewModel
    @Environment(\.macTheme) private var theme
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var inlinePreviewController = MacHomeInlinePreviewController()

    @State private var currentContinueWatchingIndex = 0
    @State private var isPagerDragging = false
    @State private var isUserScrolling = false
    @State private var isHeroVisibleInScroll = true
    @State private var isViewVisible = false
    @State private var scrollOffset: CGFloat = 0
    @State private var scrollSettleTask: Task<Void, Never>?
    @State private var mediaPurgeHandlerId: UUID?

    private let continueWatchingMaxPages = 5
    private let heroHeight: CGFloat = 440

    private var visibleContinueWatchingItems: [MediaItem] {
        Array(libraryViewModel.recentlyPlayed.prefix(continueWatchingMaxPages))
    }

    private var currentContinueWatchingItem: MediaItem? {
        let items = visibleContinueWatchingItems
        guard !items.isEmpty else { return nil }
        let safeIndex = min(max(currentContinueWatchingIndex, 0), items.count - 1)
        return items[safeIndex]
    }

    private var hasContinueWatchingSection: Bool {
        !visibleContinueWatchingItems.isEmpty
    }

    private var inlineEligibilityKey: MacHomeInlineEligibilityKey {
        MacHomeInlineEligibilityKey(
            isLibraryEmpty: libraryViewModel.isLibraryEmpty,
            hasContinueWatching: hasContinueWatchingSection,
            isViewVisible: isViewVisible,
            scenePhase: scenePhase,
            isApplicationActive: inlinePreviewController.isApplicationActive,
            isHostWindowKey: inlinePreviewController.isHostWindowKey,
            contentRoute: appState.contentRoute,
            selectedMediaItemID: appState.selectedMediaItem?.id,
            isPlayerPresented: appState.isPlayerPresented,
            isAddConnectionPresented: appState.isAddConnectionPresented,
            editingConnectionID: appState.editingConnection?.id,
            pendingCredentialConnectionID: connectionsViewModel.pendingMissingCredentialConnection?.id,
            isHeroVisibleInScroll: isHeroVisibleInScroll,
            isPagerDragging: isPagerDragging,
            isUserScrolling: isUserScrolling,
            currentIndex: currentContinueWatchingIndex,
            recentIDs: visibleContinueWatchingItems.map(\.id)
        )
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MacCatAmbientHalo()
                .offset(x: -70, y: -30)

            if libraryViewModel.isLibraryEmpty {
                MacLibraryEmptyStateView {
                    appState.presentAddConnection()
                }
            } else {
                homeContent
            }
        }
        .background(theme.appBackground)
        .onAppear {
            isViewVisible = true
            libraryViewModel.setModelContext(modelContext)
            if mediaPurgeHandlerId == nil {
                mediaPurgeHandlerId = appState.registerMediaPurgeHandler { _ in
                    inlinePreviewController.stop(reason: "connectionPurge")
                }
            }
            syncInlinePlaybackEligibility()
        }
        .onDisappear {
            isViewVisible = false
            scrollSettleTask?.cancel()
            scrollSettleTask = nil
            isUserScrolling = false
            if let mediaPurgeHandlerId {
                appState.unregisterMediaPurgeHandler(mediaPurgeHandlerId)
                self.mediaPurgeHandlerId = nil
            }
            inlinePreviewController.stop(reason: "homeDisappear")
        }
        .task {
            await connectionsViewModel.loadSavedConnections()
            await libraryViewModel.loadInitialSections(connections: connectionsViewModel.savedConnections)
            libraryViewModel.refreshFolderBookmarks(connections: connectionsViewModel.savedConnections)
            syncInlinePlaybackEligibility()
        }
        .onChange(of: appState.selectedFilter) { _, newValue in
            libraryViewModel.reload(filter: newValue, section: appState.selectedSection)
        }
        .onChange(of: appState.selectedSection) { _, newValue in
            libraryViewModel.reload(filter: appState.selectedFilter, section: newValue)
        }
        .onChange(of: libraryViewModel.sortOption) { _, _ in
            libraryViewModel.reload(filter: appState.selectedFilter, section: appState.selectedSection)
        }
        .onChange(of: inlineEligibilityKey) { _, _ in
            syncInlinePlaybackEligibility()
        }
        .onChange(of: appState.mediaPurgeEvent?.nonce) { _, _ in
            inlinePreviewController.stop(reason: "connectionPurge")
        }
    }

    private var homeContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if hasContinueWatchingSection {
                    MacContinueWatchingHeroPager(
                        items: visibleContinueWatchingItems,
                        heroHeight: heroHeight,
                        scrollOffset: scrollOffset,
                        inlineController: inlinePreviewController,
                        resolveBackdropURL: { item in
                            libraryViewModel.resolvedHeroBackdropURL(for: item, in: modelContext)
                        },
                        loadCachedBackdropURL: { item in
                            await libraryViewModel.loadCachedBackdropURL(for: item)
                        },
                        resolveLogoURL: { item in
                            libraryViewModel.resolvedLogoURL(for: item, in: modelContext)
                        },
                        loadCachedLogoURL: { item in
                            await libraryViewModel.loadCachedLogoURL(for: item)
                        },
                        onCurrentIndexChanged: { newIndex in
                            currentContinueWatchingIndex = newIndex
                        },
                        onDraggingChanged: { dragging in
                            isPagerDragging = dragging
                            if dragging {
                                inlinePreviewController.handlePagerDragStarted()
                            }
                        },
                        onInspectDetail: { item in
                            openContinueWatchingDetail(for: item)
                        },
                        onPromoteToFullScreen: { item in
                            promoteInlineToFullScreen(for: item)
                        },
                        onOpenAllHistory: {
                            inlinePreviewController.stop(reason: "openAllHistory")
                            appState.selectLibrarySection(.history)
                        }
                    )
                    .onGeometryChange(for: Bool.self) { proxy in
                        let frame = proxy.frame(in: .named("macLibraryHomeScroll"))
                        return frame.minY > -220 && frame.maxY > 120
                    } action: { visible in
                        isHeroVisibleInScroll = visible
                    }
                } else {
                    Spacer()
                        .frame(height: 36)
                }

                VStack(alignment: .leading, spacing: 22) {
                    if !recentlyAddedItems.isEmpty {
                        recentlyAddedSection
                    }

                    if !libraryViewModel.folderBookmarks.isEmpty {
                        folderBookmarksSection
                    }

                    if hasEmbyConnectionsConfigured {
                        embyCollectionSections
                    }

                    scannedLibrarySections
                }
                .padding(.horizontal, MacDesignTokens.Layout.contentPadding)
                .padding(.bottom, 32)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named("macLibraryHomeScroll")).minY
            } action: { offset in
                let delta = abs(offset - scrollOffset)
                scrollOffset = offset
                if delta > 1.5 {
                    if !isUserScrolling {
                        isUserScrolling = true
                        inlinePreviewController.handleUserScrollOrDragStarted(reason: "scrollOffsetMoved")
                    }
                    scheduleScrollSettledReset()
                }
            }
        }
        .coordinateSpace(name: "macLibraryHomeScroll")
        .ignoresSafeArea(edges: hasContinueWatchingSection ? .top : [])
    }

    private var hasEmbyConnectionsConfigured: Bool {
        libraryViewModel.hasConfiguredEmbyConnections || !libraryViewModel.orderedEmbyConnections.isEmpty
    }

    // MARK: - Inline Preview Coordination & Routing

    private func scheduleScrollSettledReset() {
        scrollSettleTask?.cancel()
        scrollSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            isUserScrolling = false
        }
    }

    private func syncInlinePlaybackEligibility() {
        let isEligible = !libraryViewModel.isLibraryEmpty
            && hasContinueWatchingSection
            && isViewVisible
            && scenePhase == .active
            && inlinePreviewController.isApplicationActive
            && inlinePreviewController.isHostWindowKey
            && appState.contentRoute == .library
            && appState.selectedMediaItem == nil
            && !appState.isPlayerPresented
            && !appState.isAddConnectionPresented
            && appState.editingConnection == nil
            && connectionsViewModel.pendingMissingCredentialConnection == nil
            && isHeroVisibleInScroll
            && !isPagerDragging
            && !isUserScrolling

        inlinePreviewController.updateEligibility(
            currentItem: currentContinueWatchingItem,
            isEligible: isEligible,
            modelContext: modelContext,
            connectionsViewModel: connectionsViewModel
        )
    }

    private func promoteInlineToFullScreen(for item: MediaItem) {
        guard !appState.isPlayerPresented else { return }
        if let activeVM = inlinePreviewController.detachForFullScreenPromotion(),
           activeVM.itemForPresentation.id == item.id {
            appState.playPromotingInline(activeVM)
        } else {
            inlinePreviewController.stop(reason: "fallbackPlay")
            let startPosition = PlaybackPreferences.resumePlaybackEnabled ? item.lastPlaybackPosition : 0
            appState.play(item, from: startPosition)
        }
    }

    private func openContinueWatchingDetail(for item: MediaItem) {
        inlinePreviewController.stop(reason: "openDetail")
        if item.mediaType == .tvEpisode {
            if let showItem = resolveSeriesDetailItem(for: item) {
                appState.openDetail(showItem)
                return
            }
            if let connId = item.sourceConnectionId,
               let showTitle = item.showTitle,
               !showTitle.isEmpty,
               let conn = connectionsViewModel.savedConnections.first(where: { $0.id == connId }),
               !usesServerCollectionAPI(conn),
               conn.type != .plex {
                appState.openScannedShowDetail(
                    connection: conn,
                    showTitle: showTitle,
                    parentDirectory: ScannedShowGrouping.parentDirectory(for: item)
                )
                return
            }
        }
        appState.openDetail(item)
    }

    private func resolveSeriesDetailItem(for episode: MediaItem) -> MediaItem? {
        guard let seriesId = episode.seriesId,
              let connectionId = episode.sourceConnectionId else {
            return nil
        }

        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate {
                $0.serverId == seriesId && $0.sourceConnectionId == connectionId
            }
        )
        if let storedShow = (try? modelContext.fetch(descriptor))?.first(where: { $0.mediaType == .tvShow }) {
            return storedShow
        }

        let showItem = MediaItem(
            title: episode.showTitle ?? episode.title,
            fileURL: URL(string: "vanmo://series/\(seriesId)") ?? episode.fileURL,
            mediaType: .tvShow,
            fileSize: episode.fileSize
        )
        showItem.posterURL = libraryViewModel.resolvedPortraitPosterURL(for: episode, in: modelContext)
        showItem.seriesPosterURL = episode.seriesPosterURL
        showItem.backdropURL = episode.backdropURL
        showItem.logoURL = episode.logoURL
        showItem.serverId = seriesId
        showItem.seriesId = seriesId
        showItem.sourceConnectionId = connectionId
        showItem.showTitle = episode.showTitle
        showItem.year = episode.year
        showItem.genres = episode.genres
        showItem.cast = episode.cast
        showItem.director = episode.director
        showItem.originCountry = episode.originCountry
        showItem.tmdbID = episode.tmdbID
        showItem.overview = episode.overview
        showItem.rating = episode.rating
        showItem.isProgressCloudSynced = episode.isProgressCloudSynced
        showItem.isFavoriteCloudSynced = episode.isFavoriteCloudSynced
        return showItem
    }

    // MARK: - Recently Added Data

    private var aggregatedPreviewItems: [MediaItem] {
        var seenKeys = Set<String>()
        var result: [MediaItem] = []

        let allOrderedFolders = libraryViewModel.orderedEmbyConnections.flatMap {
            libraryViewModel.homeVisibleFolders(for: $0.id)
        } + libraryViewModel.orderedScannedConnections.flatMap {
            libraryViewModel.homeVisibleScannedFolders(for: $0.id)
        }

        for folder in allOrderedFolders {
            for item in libraryViewModel.previewItems(for: folder) where !item.isDeleted && item.isInLibrary {
                let key = "\(item.sourceConnectionId?.uuidString ?? "local")::\(item.serverId ?? item.id.uuidString)"
                if seenKeys.insert(key).inserted {
                    result.append(item)
                }
            }
        }

        result.sort { $0.addedAt > $1.addedAt }
        return result
    }

    private var recentlyAddedItems: [MediaItem] {
        Array(aggregatedPreviewItems.prefix(12))
    }

    private var recentlyAddedBadgeText: String? {
        var sources: [String] = []
        if !libraryViewModel.orderedEmbyConnections.isEmpty {
            sources.append(contentsOf: libraryViewModel.orderedEmbyConnections.prefix(2).map(\.type.displayName))
        }
        if !libraryViewModel.orderedScannedConnections.isEmpty {
            sources.append(contentsOf: libraryViewModel.orderedScannedConnections.prefix(1).map(\.name))
        }
        let uniqueSources = Array(NSOrderedSet(array: sources)).compactMap { $0 as? String }
        let total = totalKnownTitleCount
        var parts = uniqueSources
        if total > 0 {
            parts.append(L10n.tr("%d 项", total))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var totalKnownTitleCount: Int {
        let embyCount = libraryViewModel.folderTotalCounts.values.reduce(0, +)
        let scannedCount = libraryViewModel.scannedFolderTotalCounts.values.reduce(0, +)
        return max(embyCount + scannedCount, recentlyAddedItems.count)
    }

    // MARK: - Sections

    private var recentlyAddedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MacCatSectionHeaderRow(
                title: L10n.tr("最近添加"),
                badgeText: recentlyAddedBadgeText,
                actionTitle: L10n.tr("查看全部"),
                action: {
                    for connection in libraryViewModel.orderedEmbyConnections {
                        if let firstFolder = libraryViewModel.homeVisibleFolders(for: connection.id).first {
                            openFolderList(folder: firstFolder, connection: connection)
                            return
                        }
                    }
                    for connection in libraryViewModel.orderedScannedConnections {
                        if let firstFolder = libraryViewModel.homeVisibleScannedFolders(for: connection.id).first {
                            openFolderList(folder: firstFolder, connection: connection)
                            return
                        }
                    }
                    appState.selectLibrarySection(.favorites)
                }
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: MacDesignTokens.Layout.posterSpacing) {
                    ForEach(recentlyAddedItems) { item in
                        MacPosterCard(
                            title: item.displayTitle,
                            subtitle: folderPreviewSubtitle(item),
                            posterURL: item.posterURL
                        ) {
                            if let connId = item.sourceConnectionId,
                               let conn = connectionsViewModel.savedConnections.first(where: { $0.id == connId }),
                               !usesServerCollectionAPI(conn),
                               item.mediaType == .tvEpisode || item.mediaType == .tvShow {
                                if ManualTVShowKey.isManualSeriesId(item.seriesId) {
                                    if item.mediaType == .tvShow {
                                        appState.openDetail(item)
                                    } else if let showItem = resolveSeriesDetailItem(for: item) {
                                        appState.openDetail(showItem)
                                    }
                                } else {
                                    appState.openScannedShowDetail(
                                        connection: conn,
                                        showTitle: item.showTitle ?? item.title,
                                        parentDirectory: ScannedShowGrouping.parentDirectory(for: item)
                                    )
                                }
                            } else {
                                appState.openDetail(item)
                            }
                        }
                        .macMediaItemContextMenu(for: item)
                    }
                }
            }
        }
    }

    private var folderBookmarksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MacLibrarySectionHeaderRow(
                title: L10n.tr("文件夹书签"),
                subtitle: L10n.tr("%d 个快捷入口", libraryViewModel.folderBookmarks.count)
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(libraryViewModel.folderBookmarks) { bookmark in
                        MacFolderBookmarkCard(
                            title: bookmark.title,
                            connectionName: bookmark.connectionName
                        ) {
                            openFolderBookmark(bookmark)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var embyCollectionSections: some View {
        if libraryViewModel.isLoadingEmbyHome && libraryViewModel.serverCollectionFolders.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.tr("正在加载媒体库…"))
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ForEach(libraryViewModel.orderedEmbyConnections) { connection in
                if let errorMessage = serverErrorMessage(for: connection) {
                    serverErrorSection(serverName: connection.name, message: errorMessage)
                } else {
                    let folders = libraryViewModel.homeVisibleFolders(for: connection.id)
                    if !folders.isEmpty {
                        collectionFolderSection(serverName: connection.name, folders: folders, connection: connection)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var scannedLibrarySections: some View {
        ForEach(libraryViewModel.orderedScannedConnections) { connection in
            if let errorMessage = serverErrorMessage(for: connection) {
                serverErrorSection(serverName: connection.name, message: errorMessage)
            } else {
                let folders = libraryViewModel.homeVisibleScannedFolders(for: connection.id)
                if !folders.isEmpty {
                    collectionFolderSection(serverName: connection.name, folders: folders, connection: connection)
                }
            }
        }
    }

    private func collectionFolderSection(
        serverName: String,
        folders: [CollectionFolder],
        connection: SavedConnection
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            MacLibrarySectionHeaderRow(
                title: serverName,
                subtitle: L10n.tr("%d 个媒体库", folders.count)
            )

            ForEach(folders) { folder in
                MacHomeFolderPreviewRow(
                    folder: folder,
                    isLoaded: libraryViewModel.isFolderPreviewLoaded(folder),
                    previewItems: libraryViewModel.previewItems(for: folder).map {
                        MacHomePreviewCardModel(item: $0, subtitle: folderPreviewSubtitle($0))
                    },
                    onOpenFolder: {
                        openFolderList(folder: folder, connection: connection)
                    },
                    onOpenItem: { model in
                        openPreviewModel(model, folder: folder, connection: connection)
                    }
                )
                .equatable()
            }
        }
    }

    private func serverErrorSection(serverName: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(serverName)
                .font(MacDesignTokens.Typography.sectionTitle)
                .foregroundStyle(theme.primaryText)
            Text(L10n.tr("连接服务器失败：%@", message))
                .font(.caption)
                .foregroundStyle(theme.dangerRed)
        }
        .padding(14)
        .macCatGlassCard(theme: theme, cornerRadius: 14)
    }

    private func serverErrorMessage(for connection: SavedConnection) -> String? {
        libraryViewModel.serverConnectionErrors[connection.id]
            ?? connectionsViewModel.connectionErrorMessage(for: connection)
    }

    private func usesServerCollectionAPI(_ connection: SavedConnection) -> Bool {
        connection.type == .emby || connection.type == .jellyfin
    }

    private func openFolderList(folder: CollectionFolder, connection: SavedConnection) {
        if usesServerCollectionAPI(connection) {
            appState.openCollectionFolderList(folder: folder, connection: connection)
        } else {
            appState.openScannedLibraryList(connection: connection, collectionType: folder.collectionType)
        }
    }

    private func openPreviewModel(
        _ model: MacHomePreviewCardModel,
        folder: CollectionFolder,
        connection: SavedConnection
    ) {
        guard let item = libraryViewModel.previewItems(for: folder).first(where: {
            $0.id == model.id
        }) else {
            return
        }
        openPreviewItem(item, folder: folder, connection: connection)
    }

    private func openPreviewItem(
        _ item: MediaItem,
        folder: CollectionFolder,
        connection: SavedConnection
    ) {
        if !usesServerCollectionAPI(connection), folder.collectionType == .tvshows {
            if ManualTVShowKey.isManualSeriesId(item.seriesId) {
                appState.openDetail(item)
            } else {
                appState.openScannedShowDetail(
                    connection: connection,
                    showTitle: item.showTitle ?? item.title,
                    parentDirectory: ScannedShowGrouping.parentDirectory(for: item)
                )
            }
        } else {
            switch item.mediaType {
            case .folder, .collectionFolder, .season, .boxSet:
                if item.serverId != nil {
                    appState.openEmbyFolderBrowse(container: item)
                } else {
                    appState.openDetail(item)
                }
            default:
                appState.openDetail(item)
            }
        }
    }

    private func openFolderBookmark(_ bookmark: FolderBookmark) {
        guard let connection = connectionsViewModel.savedConnections.first(where: { $0.id == bookmark.connectionId }) else {
            return
        }
        connectionsViewModel.requestOpenFolderBookmark(bookmark)
        appState.enterConnectionBrowser(connection)
    }

    private func folderPreviewSubtitle(_ item: MediaItem) -> String {
        if let year = item.year {
            return "\(item.mediaType.displayName) · \(year)"
        }
        return item.mediaType.displayName
    }
}

private struct MacHomeInlineEligibilityKey: Equatable {
    let isLibraryEmpty: Bool
    let hasContinueWatching: Bool
    let isViewVisible: Bool
    let scenePhase: ScenePhase
    let isApplicationActive: Bool
    let isHostWindowKey: Bool
    let contentRoute: MacContentRoute
    let selectedMediaItemID: UUID?
    let isPlayerPresented: Bool
    let isAddConnectionPresented: Bool
    let editingConnectionID: UUID?
    let pendingCredentialConnectionID: UUID?
    let isHeroVisibleInScroll: Bool
    let isPagerDragging: Bool
    let isUserScrolling: Bool
    let currentIndex: Int
    let recentIDs: [UUID]
}

private struct MacHomePreviewCardModel: Equatable, Identifiable {
    let id: UUID
    let title: String
    let subtitle: String
    let posterURL: URL?
    let posterPath: String

    init(item: MediaItem, subtitle: String) {
        id = item.id
        title = item.displayTitle
        self.subtitle = subtitle
        posterURL = item.posterURL
        posterPath = item.posterURL?.path ?? ""
    }
}

private struct MacHomeFolderPreviewRow: View, Equatable {
    let folder: CollectionFolder
    let isLoaded: Bool
    let previewItems: [MacHomePreviewCardModel]
    let onOpenFolder: () -> Void
    let onOpenItem: (MacHomePreviewCardModel) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.folder.id == rhs.folder.id
            && lhs.folder.name == rhs.folder.name
            && lhs.folder.collectionType == rhs.folder.collectionType
            && lhs.isLoaded == rhs.isLoaded
            && lhs.previewItems == rhs.previewItems
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MacCatSectionHeaderRow(
                title: folder.name,
                badgeText: folder.collectionType.displayName,
                actionTitle: L10n.tr("查看全部"),
                action: onOpenFolder
            )

            if !isLoaded {
                MacFolderPreviewSkeletonRow()
            } else if !previewItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: MacDesignTokens.Layout.posterSpacing) {
                        ForEach(previewItems) { item in
                            MacPosterCard(
                                title: item.title,
                                subtitle: item.subtitle,
                                posterURL: item.posterURL
                            ) {
                                onOpenItem(item)
                            }
                        }
                    }
                }
            }
        }
    }
}

#Preview {
    MacLibraryHomeView()
        .environmentObject(MacAppState())
        .environmentObject(MacLibraryViewModel())
        .environmentObject(MacConnectionsViewModel())
        .macTheme(.dark)
}
