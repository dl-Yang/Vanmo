import SwiftUI
import SwiftData
import Kingfisher
import VanmoCore

struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var connectionsViewModel: ConnectionsViewModel
    @StateObject private var viewModel = LibraryViewModel()
    @StateObject private var inlinePreviewController = HomeInlinePreviewController()
    // 使用 @State 而非 @StateObject，防止滚动偏移每帧广播 objectWillChange 导致整个 LibraryView.body 重算。
    @State private var heroScrollState = LibraryHeroScrollState()
    @State private var headerScrollState = LibraryHeaderScrollState()

    @State private var syncToastMessage: String?
    @State private var selectedMediaItemID: UUID?
    @State private var selectedDetailMediaItem: MediaItem?
    @State private var selectedScannedShowRoute: ContinueWatchingScannedShowRoute?
    @State private var selectedFolderDestination: HomeFolderDestination?
    @State private var showFavoritesList = false
    @State private var showAllHistory = false
    @State private var currentContinueWatchingIndex = 0
    @State private var isPagerDragging = false
    @State private var isContinueWatchingVisibleInScroll = true
    @State private var isLibraryViewVisible = false
    @State private var isUserScrolling = false
    @State private var activeScrollObserverIDs: Set<UUID> = []
    @State private var scrollSettleTask: Task<Void, Never>?
    @State private var tabReturnRefreshTask: Task<Void, Never>?
    @State private var hasCompletedInitialTask = false
    @State private var lastObservedFavoriteChangeCount = 0
    @State private var topSafeAreaInset: CGFloat = 0
    @State private var screenHeight: CGFloat = 852

    private let continueWatchingMaxPages = LibraryViewModel.continueWatchingPreviewLimit

    private var visibleContinueWatchingItems: [MediaItem] {
        Array(viewModel.recentlyPlayed.prefix(continueWatchingMaxPages))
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

    private var heroHeight: CGFloat {
        max(500, min(620, screenHeight * 0.62))
    }

    private var inlineEligibilityKey: InlineEligibilityKey {
        InlineEligibilityKey(
            isLibraryEmpty: viewModel.isLibraryEmpty,
            hasContinueWatching: hasContinueWatchingSection,
            isLibraryViewVisible: isLibraryViewVisible,
            scenePhase: scenePhase,
            isPlayerPresented: appState.isPlayerPresented,
            isContinueWatchingVisibleInScroll: isContinueWatchingVisibleInScroll,
            isPagerDragging: isPagerDragging,
            isUserScrolling: isUserScrolling,
            currentIndex: currentContinueWatchingIndex,
            recentIDs: viewModel.recentlyPlayed.map(\.id),
            selectedMediaItemID: selectedMediaItemID,
            selectedDetailMediaItemID: selectedDetailMediaItem?.id,
            selectedScannedShowRouteID: selectedScannedShowRoute?.id,
            selectedFolderDestinationID: selectedFolderDestination?.id,
            showFavoritesList: showFavoritesList,
            showAllHistory: showAllHistory,
            pendingCredentialConnectionID: connectionsViewModel.pendingMissingCredentialConnection?.id
        )
    }

    var body: some View {
        rootContent
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $selectedMediaItemID) { itemID in
                libraryNavigationDestination(for: itemID)
            }
            .navigationDestination(item: $selectedDetailMediaItem) { item in
                MediaDetailView(item: item)
            }
            .navigationDestination(item: $selectedScannedShowRoute) { target in
                ScannedShowDetailView(
                    connection: target.connection,
                    showTitle: target.showTitle,
                    parentDirectory: target.parentDirectory
                )
            }
            .navigationDestination(isPresented: $showFavoritesList) {
                FavoritesListView()
            }
            .navigationDestination(item: $selectedFolderDestination) { destination in
                folderDestination(folder: destination.folder, connection: destination.connection)
            }
            .navigationDestination(isPresented: $showAllHistory) {
                LibraryContinueWatchingListView(
                    items: viewModel.recentlyPlayed,
                    onPlay: { appState.play($0) },
                    onInspect: { item in
                        showAllHistory = false
                        openDetail(for: item)
                    }
                )
            }
            .onAppear {
                isLibraryViewVisible = true
                syncInlinePlaybackEligibility()
            }
            .onDisappear {
                isLibraryViewVisible = false
                scrollSettleTask?.cancel()
                scrollSettleTask = nil
                tabReturnRefreshTask?.cancel()
                tabReturnRefreshTask = nil
                isUserScrolling = false
                activeScrollObserverIDs.removeAll()
                inlinePreviewController.stop(reason: "libraryDisappear")
            }
            .task {
                guard !hasCompletedInitialTask else { return }
                viewModel.setModelContext(modelContext)
                await connectionsViewModel.loadSavedConnections()
                guard !Task.isCancelled else { return }
                let initialFavoriteCount = appState.favoriteChangeCount
                await viewModel.loadInitialSections(connections: connectionsViewModel.savedConnections)
                guard !Task.isCancelled else { return }
                viewModel.refreshFolderBookmarks(connections: connectionsViewModel.savedConnections)
                lastObservedFavoriteChangeCount = max(lastObservedFavoriteChangeCount, initialFavoriteCount)
                if viewModel.hasLoadedInitial {
                    hasCompletedInitialTask = true
                }
                syncInlinePlaybackEligibility()
            }
            .onChange(of: appState.favoriteChangeCount) { _, newValue in
                lastObservedFavoriteChangeCount = newValue
                Task {
                    await viewModel.refreshFavoritesAfterChange(connections: connectionsViewModel.savedConnections)
                }
            }
            .onChange(of: connectionsViewModel.librarySyncCompletionID) { _, newValue in
                guard newValue > 0 else { return }
                Task {
                    await viewModel.refreshAfterLibrarySync(connections: connectionsViewModel.savedConnections)
                    showSyncToast(L10n.tr("数据同步完成"))
                    syncInlinePlaybackEligibility()
                }
            }
            .onReceive(appState.tabSelection.$selectedTab.removeDuplicates()) { newValue in
                tabReturnRefreshTask?.cancel()
                tabReturnRefreshTask = nil
                guard newValue == .library else {
                    scrollSettleTask?.cancel()
                    scrollSettleTask = nil
                    isUserScrolling = false
                    activeScrollObserverIDs.removeAll()
                    inlinePreviewController.stop(reason: "tabSwitched")
                    return
                }
                guard hasCompletedInitialTask else { return }
                tabReturnRefreshTask = Task { @MainActor in
                    // 让出 Tab 切换滑块动画帧（~260ms），避免在切回首页瞬间主线程同步查库引发掉帧。
                    try? await Task.sleep(for: .milliseconds(260))
                    guard !Task.isCancelled, appState.selectedTab == .library else { return }
                    viewModel.refreshFolderBookmarks(connections: connectionsViewModel.savedConnections)
                    let latestFavoriteCount = appState.favoriteChangeCount
                    if latestFavoriteCount != lastObservedFavoriteChangeCount {
                        lastObservedFavoriteChangeCount = max(lastObservedFavoriteChangeCount, latestFavoriteCount)
                        await viewModel.refreshFavoritesAfterChange(connections: connectionsViewModel.savedConnections)
                    }
                    syncInlinePlaybackEligibility()
                }
            }
            .onChange(of: appState.isPlayerPresented) { wasPresented, isPresented in
                guard wasPresented, !isPresented else { return }
                Task {
                    await viewModel.refreshPlaybackProgressAfterDismiss(connections: connectionsViewModel.savedConnections)
                    syncInlinePlaybackEligibility()
                }
            }
            .onChange(of: inlineEligibilityKey) { _, _ in
                syncInlinePlaybackEligibility()
            }
            .onChange(of: hasContinueWatchingSection) { _, hasSection in
                let nextProgress: CGFloat = hasSection
                    ? min(max((-heroScrollState.offset - 36) / 80, 0), 1)
                    : 1
                if headerScrollState.progress != nextProgress {
                    headerScrollState.progress = nextProgress
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .connectionLocalMediaWillDelete)) { notification in
                guard let connectionId = notification.object as? UUID else { return }
                inlinePreviewController.stop(reason: "connectionDelete")
                viewModel.removeItems(forConnectionId: connectionId)
                syncInlinePlaybackEligibility()
            }
#if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: DownloadHeroWalkFixtures.openDetailNotification)) { notification in
                guard let itemID = notification.object as? UUID else { return }
                inlinePreviewController.stop(reason: "debugOpenDetail")
                selectedMediaItemID = itemID
            }
#endif
    }

    private var rootContent: some View {
        ZStack(alignment: .top) {
            CatDesign.bgObsidian
                .ignoresSafeArea()

            if viewModel.isLibraryEmpty {
                emptyAmbientHalo
            }

            mainContentLayer

            if !viewModel.isLibraryEmpty {
                LibraryFloatingTopHeader(
                    scrollState: headerScrollState,
                    hasContinueWatchingSection: hasContinueWatchingSection,
                    topSafeAreaInset: topSafeAreaInset,
                    onSearchTap: {
#if DEBUG
                        VanmoLogger.library.info("[Debug][Home] searchTap")
#endif
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        inlinePreviewController.stop(reason: "openSearch")
                        withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.80)) {
                            appState.focusSearch()
                        }
                    }
                )
                .ignoresSafeArea(edges: .top)
                .zIndex(2)
            }

            syncToastOverlay
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top
        } action: { inset in
            topSafeAreaInset = inset
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            if height > 100 {
                screenHeight = height
            }
        }
    }

    @ViewBuilder
    private var mainContentLayer: some View {
        if viewModel.isLibraryEmpty {
            emptyState
        } else {
            ScrollView {
                libraryContent
                    .background {
                        ScrollViewPanObserver { id, active in
                            handleScrollGestureActive(observerID: id, active: active, reason: "verticalScrollPan")
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .named("libraryHomeScroll")).minY
                    } action: { offset in
                        let delta = abs(offset - heroScrollState.lastObservedOffset)
                        heroScrollState.lastObservedOffset = offset
                        let isHeroPotentiallyVisible = offset > -(heroHeight + 80)
                        if (isHeroPotentiallyVisible && abs(offset - heroScrollState.offset) > 0.25)
                            || (offset == 0 && heroScrollState.offset != 0) {
                            heroScrollState.offset = offset
                        }
                        let nextProgress: CGFloat = hasContinueWatchingSection
                            ? min(max((-offset - 36) / 80, 0), 1)
                            : 1
                        if abs(nextProgress - headerScrollState.progress) > 0.01
                            || (nextProgress == 0 && headerScrollState.progress != 0)
                            || (nextProgress == 1 && headerScrollState.progress != 1) {
                            headerScrollState.progress = nextProgress
                        }
                        if delta > 1.5 {
                            if !isUserScrolling {
                                isUserScrolling = true
                                inlinePreviewController.handleUserScrollOrDragStarted(reason: "scrollOffsetMoved")
                            }
                            scheduleScrollSettledReset()
                        }
                    }
            }
            .coordinateSpace(name: "libraryHomeScroll")
            .scrollBounceBehavior(.always, axes: .vertical)
            .ignoresSafeArea(edges: hasContinueWatchingSection ? .top : [])
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private var syncToastOverlay: some View {
        if let syncToastMessage {
            CatSyncToastPill(kind: .synced, message: syncToastMessage)
                .padding(.top, 60)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(5)
        }
    }

    // MARK: - Ambient Backdrop (`15 · Empty Library State`)

    private var emptyAmbientHalo: some View {
        VStack {
            Spacer().frame(height: 180)
            CatAmberHalo(width: 260, height: 240, opacity: 0.24)
            Spacer()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: - Library Content

    private var libraryContent: some View {
        // 顶层分区数量少且固定，使用 VStack 避免切回 Tab 时 LazyVStack 重跑 measureEstimates 触发 CoreText 整形卡顿。
        VStack(alignment: .leading, spacing: 22) {
            if hasContinueWatchingSection {
                let visibleItems = visibleContinueWatchingItems
                ContinueWatchingHeroPager(
                    items: visibleItems,
                    itemIDs: visibleItems.map(\.id),
                    totalHistoryCount: viewModel.recentlyPlayed.count,
                    heroHeight: heroHeight,
                    topSafeAreaInset: topSafeAreaInset,
                    scrollState: heroScrollState,
                    inlineController: inlinePreviewController,
                    posterURLs: viewModel.continueWatchingPosterURLs,
                    logoURLs: viewModel.continueWatchingLogoURLs,
                    loadCachedLogoURL: { item in
                        await viewModel.loadCachedLogoURL(for: item)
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
                        openDetail(for: item)
                    },
                    onPromoteToFullScreen: { item in
                        promoteInlineToFullScreen(for: item)
                    },
                    onOpenAllHistory: {
                        inlinePreviewController.stop(reason: "openAllHistory")
                        showAllHistory = true
                    }
                )
                .onGeometryChange(for: Bool.self) { proxy in
                    let frame = proxy.frame(in: .named("libraryHomeScroll"))
                    return frame.minY > -60 && frame.maxY > max(topSafeAreaInset, 44) + 32
                } action: { visible in
                    isContinueWatchingVisibleInScroll = visible
                }
            } else {
                Spacer()
                    .frame(height: 58)
            }

            if viewModel.totalFavoritesCount > 0 {
                favoritesStackedSection
            }

            if !viewModel.recentlyAddedItems.isEmpty {
                recentlyAddedSection
            }

            if !viewModel.folderBookmarks.isEmpty {
                folderBookmarksSection
            }

            if hasEmbyConnectionsConfigured {
                collectionFolderSections
            }

            scannedLibrarySections
        }
        .padding(.bottom, 110)
    }

    private var hasEmbyConnectionsConfigured: Bool {
        viewModel.hasConfiguredEmbyConnections || !viewModel.orderedEmbyConnections.isEmpty
    }

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    private var posterWidth: CGFloat {
        isRegularWidth ? 120 : 106
    }

    private func usesServerCollectionAPI(_ connection: SavedConnection) -> Bool {
        connection.type == .emby || connection.type == .jellyfin
    }

    // MARK: - Inline Preview Coordination & Routing

    private func handleScrollGestureActive(observerID: UUID, active: Bool, reason: String) {
        if active {
            activeScrollObserverIDs.insert(observerID)
            scrollSettleTask?.cancel()
            scrollSettleTask = nil
            if !isUserScrolling {
                isUserScrolling = true
                inlinePreviewController.handleUserScrollOrDragStarted(reason: reason)
            }
        } else {
            activeScrollObserverIDs.remove(observerID)
            scheduleScrollSettledReset()
        }
    }

    private func scheduleScrollSettledReset() {
        scrollSettleTask?.cancel()
        scrollSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            if activeScrollObserverIDs.isEmpty {
                isUserScrolling = false
            }
        }
    }

    private func syncInlinePlaybackEligibility() {
        let isEligible = !viewModel.isLibraryEmpty
            && hasContinueWatchingSection
            && isLibraryViewVisible
            && scenePhase == .active
            && appState.selectedTab == .library
            && !appState.isPlayerPresented
            && isContinueWatchingVisibleInScroll
            && !isPagerDragging
            && !isUserScrolling
            && selectedMediaItemID == nil
            && selectedDetailMediaItem == nil
            && selectedScannedShowRoute == nil
            && selectedFolderDestination == nil
            && !showFavoritesList
            && !showAllHistory
            && connectionsViewModel.pendingMissingCredentialConnection == nil

        inlinePreviewController.updateEligibility(
            currentItem: currentContinueWatchingItem,
            isEligible: isEligible,
            modelContext: modelContext
        )
    }

    private func promoteInlineToFullScreen(for item: MediaItem) {
        guard !appState.isPlayerPresented else { return }
        if let activeVM = inlinePreviewController.detachForFullScreenPromotion(),
           activeVM.itemForPresentation.id == item.id {
            appState.playPromotingInline(activeVM)
        } else {
            inlinePreviewController.stop(reason: "fallbackPlay")
            appState.play(item)
        }
    }

    private func openDetail(for item: MediaItem) {
        inlinePreviewController.stop(reason: "openDetail")
        if item.mediaType == .tvEpisode {
            if let showItem = resolveSeriesDetailItem(for: item) {
                selectedDetailMediaItem = showItem
                return
            }
            if let scannedTarget = resolveScannedShowTarget(for: item) {
                selectedScannedShowRoute = scannedTarget
                return
            }
        }
        selectedDetailMediaItem = item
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
        showItem.posterURL = viewModel.resolvedPortraitPosterURL(for: episode, in: modelContext)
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

    private func resolveScannedShowTarget(for episode: MediaItem) -> ContinueWatchingScannedShowRoute? {
        guard let connectionId = episode.sourceConnectionId,
              let showTitle = episode.showTitle,
              !showTitle.isEmpty,
              let connection = connectionsViewModel.savedConnections.first(where: { $0.id == connectionId }),
              !usesServerCollectionAPI(connection),
              connection.type != .plex else {
            return nil
        }

        return ContinueWatchingScannedShowRoute(
            connection: connection,
            showTitle: showTitle,
            parentDirectory: ScannedShowGrouping.parentDirectory(for: episode)
        )
    }

    // MARK: - Favorites Stacked Section

    private var favoritesStackedSection: some View {
        Button {
            inlinePreviewController.stop(reason: "openFavorites")
            showFavoritesList = true
        } label: {
            CatHomeFavoritesCard(
                entries: viewModel.favorites.prefix(3).map(\.posterURL),
                totalCount: viewModel.totalFavoritesCount,
                movieCount: viewModel.favoriteMovieCount,
                tvShowCount: viewModel.favoriteTVShowCount
            )
        }
        .buttonStyle(CatScaleButtonStyle())
        .padding(.horizontal, CatDesign.horizontalMargin)
    }

    // MARK: - Recently Added

    private var recentlyAddedSection: some View {
        let items = viewModel.recentlyAddedItems
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(L10n.tr("最近添加"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)
                    .lineLimit(1)

                if let badge = viewModel.recentlyAddedBadgeText {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(CatDesign.textMuted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(CatDesign.surfacePill, in: Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                CatStretchingDivider()

                Button {
                    openRecentlyAddedSeeAll()
                } label: {
                    Text(L10n.tr("查看全部"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CatDesign.textMuted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(CatDesign.surfacePill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, CatDesign.horizontalMargin)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(items, id: \.id) { item in
                        Button {
                            openRecentlyAddedItem(item)
                        } label: {
                            CatMediaPosterCard(
                                item: item,
                                subtitle: folderPreviewSubtitle(item),
                                width: posterWidth
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, CatDesign.horizontalMargin)
                .padding(.bottom, 4)
                .background {
                    ScrollViewPanObserver { id, active in
                        handleScrollGestureActive(observerID: id, active: active, reason: "recentlyAddedScrollPan")
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private func openRecentlyAddedSeeAll() {
        inlinePreviewController.stop(reason: "openRecentlyAdded")
        for connection in viewModel.orderedEmbyConnections {
            if let firstFolder = viewModel.homeVisibleFolders(for: connection.id).first {
                selectedFolderDestination = HomeFolderDestination(folder: firstFolder, connection: connection)
                return
            }
        }
        for connection in viewModel.orderedScannedConnections {
            if let firstFolder = viewModel.homeVisibleScannedFolders(for: connection.id).first {
                selectedFolderDestination = HomeFolderDestination(folder: firstFolder, connection: connection)
                return
            }
        }
    }

    private func openRecentlyAddedItem(_ item: MediaItem) {
        inlinePreviewController.stop(reason: "openRecentlyAddedItem")
        if let connId = item.sourceConnectionId,
           let conn = connectionsViewModel.savedConnections.first(where: { $0.id == connId }),
           !usesServerCollectionAPI(conn),
           item.mediaType == .tvEpisode || item.mediaType == .tvShow {
            if ManualTVShowKey.isManualSeriesId(item.seriesId) {
                if item.mediaType == .tvShow {
                    selectedDetailMediaItem = item
                } else if let showItem = resolveSeriesDetailItem(for: item) {
                    selectedDetailMediaItem = showItem
                }
                return
            }
            selectedScannedShowRoute = ContinueWatchingScannedShowRoute(
                connection: conn,
                showTitle: item.showTitle ?? item.title,
                parentDirectory: ScannedShowGrouping.parentDirectory(for: item)
            )
            return
        }
        selectedMediaItemID = item.id
    }

    // MARK: - Folder Bookmarks

    private var folderBookmarksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            CatSectionHeader(
                title: L10n.tr("文件夹书签"),
                badgeText: "\(viewModel.folderBookmarks.count)",
                showSeeAll: false
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(viewModel.folderBookmarks) { bookmark in
                        Button {
                            openFolderBookmark(bookmark)
                        } label: {
                            CatFolderBookmarkCard(bookmark: bookmark)
                        }
                        .buttonStyle(CatScaleButtonStyle())
                    }
                }
                .padding(.horizontal, CatDesign.horizontalMargin)
                .padding(.bottom, 4)
                .background {
                    ScrollViewPanObserver { id, active in
                        handleScrollGestureActive(observerID: id, active: active, reason: "bookmarkScrollPan")
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private func openFolderBookmark(_ bookmark: FolderBookmark) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connectionsViewModel.requestOpenFolderBookmark(bookmark)
        appState.selectedTab = .connections
    }

    // MARK: - Collection & Scanned Sections (`664:150`)

    @ViewBuilder
    private var collectionFolderSections: some View {
        if viewModel.isLoadingEmbyHome && viewModel.serverCollectionFolders.isEmpty {
            CatCollectionLoadingSection(posterWidth: posterWidth)
        } else {
            ForEach(viewModel.orderedEmbyConnections) { connection in
                if let errorMessage = serverErrorMessage(for: connection) {
                    serverErrorSection(connection: connection, message: errorMessage)
                } else {
                    let folders = viewModel.homeVisibleFolders(for: connection.id)
                    if !folders.isEmpty {
                        collectionFolderSection(folders: folders, connection: connection)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var scannedLibrarySections: some View {
        ForEach(viewModel.orderedScannedConnections) { connection in
            if let errorMessage = serverErrorMessage(for: connection) {
                serverErrorSection(connection: connection, message: errorMessage)
            } else {
                let folders = viewModel.homeVisibleScannedFolders(for: connection.id)
                if !folders.isEmpty {
                    collectionFolderSection(folders: folders, connection: connection)
                }
            }
        }
    }

    private func collectionFolderSection(
        folders: [CollectionFolder],
        connection: SavedConnection
    ) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(folders) { folder in
                folderRow(folder: folder, connection: connection)
            }
        }
    }

    private func serverErrorMessage(for connection: SavedConnection) -> String? {
        viewModel.serverConnectionErrors[connection.id] ?? connectionsViewModel.connectionErrorMessage(for: connection)
    }

    private func serverErrorSection(connection: SavedConnection, message: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image("CatEyeStatus")
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 9)
                .padding(8)
                .background(CatDesign.amberTintFill, in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(connection.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(CatDesign.textIvory)
                    Text(L10n.tr("连接异常"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CatDesign.accentAmber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(CatDesign.amberTintFill, in: Capsule())
                }

                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(CatDesign.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .catGlassCard(cornerRadius: CatDesign.radiusSquircleMd, amberStroke: true)
        .padding(.horizontal, CatDesign.horizontalMargin)
    }

    private func folderRow(folder: CollectionFolder, connection: SavedConnection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(folder.name)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)
                    .lineLimit(1)

                Text(connection.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CatDesign.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(CatDesign.surfacePill, in: Capsule())
                    .lineLimit(1)

                Spacer(minLength: 6)

                CatStretchingDivider()

                Button {
                    inlinePreviewController.stop(reason: "openFolder")
                    selectedFolderDestination = HomeFolderDestination(folder: folder, connection: connection)
                } label: {
                    Text(L10n.tr("查看全部"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CatDesign.textMuted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(CatDesign.surfacePill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, CatDesign.horizontalMargin)

            folderPreviewContent(folder: folder)
        }
    }

    @ViewBuilder
    private func folderDestination(
        folder: CollectionFolder,
        connection: SavedConnection
    ) -> some View {
        if usesServerCollectionAPI(connection) {
            CollectionFolderListView(folder: folder, connection: connection)
        } else {
            ScannedLibraryListView(connection: connection, collectionType: folder.collectionType)
        }
    }

    @ViewBuilder
    private func folderPreviewContent(folder: CollectionFolder) -> some View {
        let previewItems = viewModel.previewItems(for: folder)
        let isLoaded = viewModel.isFolderPreviewLoaded(folder)

        if !isLoaded {
            folderPreviewSkeletonRow
        } else if !previewItems.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                // 每行预览最多 12 张已下采样小海报，使用 HStack 消除嵌套 LazyHStack measureEstimates 引发的切 Tab 掉帧。
                HStack(spacing: 12) {
                    ForEach(previewItems, id: \.id) { item in
                        Button {
                            selectedMediaItemID = item.id
                        } label: {
                            CatMediaPosterCard(
                                item: item,
                                subtitle: folderPreviewSubtitle(item),
                                width: posterWidth
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, CatDesign.horizontalMargin)
                .padding(.bottom, 4)
                .background {
                    ScrollViewPanObserver { id, active in
                        handleScrollGestureActive(observerID: id, active: active, reason: "folderRowScrollPan")
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private var folderPreviewSkeletonRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { _ in
                    CatPosterPlaceholder(width: posterWidth)
                }
            }
            .padding(.horizontal, CatDesign.horizontalMargin)
        }
        .redacted(reason: .placeholder)
    }

    private func folderPreviewSubtitle(_ item: MediaItem) -> String {
        if let year = item.year {
            return "\(item.mediaType.displayName) · \(year)"
        }
        return item.mediaType.displayName
    }

    // MARK: - Navigation Destination

    @ViewBuilder
    private func libraryNavigationDestination(for itemID: UUID) -> some View {
        if let resolved = resolvePreviewNavigation(id: itemID) {
            previewDestination(item: resolved.item, folder: resolved.folder, connection: resolved.connection)
        } else if let item = fetchMediaItem(id: itemID) {
            LibraryItemDestination(item: item)
        } else {
            EmptyStateView(
                icon: "exclamationmark.triangle",
                title: L10n.tr("无法加载内容"),
                message: L10n.tr("找不到该条目")
            )
        }
    }

    private func resolvePreviewNavigation(
        id: UUID
    ) -> (item: MediaItem, folder: CollectionFolder, connection: SavedConnection)? {
        for connection in connectionsViewModel.savedConnections {
            let folders = usesServerCollectionAPI(connection)
                ? viewModel.homeVisibleFolders(for: connection.id)
                : viewModel.homeVisibleScannedFolders(for: connection.id)
            for folder in folders {
                if let item = viewModel.previewItems(for: folder).first(where: { $0.id == id }) {
                    return (item, folder, connection)
                }
            }
        }
        return nil
    }

    private func fetchMediaItem(id: UUID) -> MediaItem? {
        var descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate<MediaItem> { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    @ViewBuilder
    private func previewDestination(
        item: MediaItem,
        folder: CollectionFolder,
        connection: SavedConnection
    ) -> some View {
        if !usesServerCollectionAPI(connection), folder.collectionType == .tvshows {
            if ManualTVShowKey.isManualSeriesId(item.seriesId) {
                MediaDetailView(item: item)
            } else {
                ScannedShowDetailView(
                    connection: connection,
                    showTitle: item.showTitle ?? item.title,
                    parentDirectory: ScannedShowGrouping.parentDirectory(for: item)
                )
            }
        } else {
            LibraryItemDestination(item: item)
        }
    }

    // MARK: - Empty State (`15 · Empty Library State`)

    private var emptyState: some View {
        VStack(spacing: 0) {
            emptyHeader
                .padding(.top, 12)

            Spacer()

            CatEmptyLibraryCanvas {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                appState.selectedTab = .connections
            }

            Spacer()
            Spacer().frame(height: 76)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyHeader: some View {
        HStack {
            Spacer()

            HStack(spacing: 7) {
                Circle()
                    .fill(CatDesign.textDim)
                    .frame(width: 6, height: 6)

                Text(L10n.tr("没有来源"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(CatDesign.textMuted)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .catGlassCard(cornerRadius: CatDesign.radiusPill)
        }
        .padding(.horizontal, CatDesign.horizontalMargin)
    }

    private func showSyncToast(_ message: String) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            syncToastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            guard syncToastMessage == message else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                syncToastMessage = nil
            }
        }
    }
}

// MARK: - Scroll State & Isolated Floating Header

@MainActor
final class LibraryHeroScrollState: ObservableObject {
    @Published var offset: CGFloat = 0
    /// 非 `@Published`，用于在 Hero 滚出视口停止广播 `offset` 后仍能准确检测滚动位移增量。
    var lastObservedOffset: CGFloat = 0
}

@MainActor
final class LibraryHeaderScrollState: ObservableObject {
    @Published var progress: CGFloat = 0
}

private struct LibraryFloatingTopHeader: View {
    @ObservedObject var scrollState: LibraryHeaderScrollState
    let hasContinueWatchingSection: Bool
    let topSafeAreaInset: CGFloat
    let onSearchTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let headerTopPadding = topSafeAreaInset > 0 ? topSafeAreaInset + 6 : 56
        let scrollProgress: CGFloat = hasContinueWatchingSection ? scrollState.progress : 1
        let useCinemaContrast = hasContinueWatchingSection && scrollProgress < 0.5
        let titleColor = CatDesign.textIvory

        HStack {
            Spacer()

            Button(action: onSearchTap) {
                Image("CatSearchIcon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .foregroundStyle(titleColor)
                    .frame(width: 40, height: 40)
                    .catLiquidGlass(
                        in: Circle(),
                        tint: colorScheme == .dark
                            ? (useCinemaContrast
                                ? Color(red: 18 / 255, green: 19 / 255, blue: 22 / 255).opacity(0.24)
                                : CatDesign.surfaceGlass)
                            : Color.white.opacity(0.62),
                        fallbackFill: CatDesign.surfaceGlassElevated,
                        stroke: useCinemaContrast && colorScheme == .dark
                            ? Color.white.opacity(0.32)
                            : CatDesign.strokeGlass,
                        strokeWidth: 1
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("搜索"))
        }
        .padding(.horizontal, CatDesign.horizontalMargin)
        .padding(.top, headerTopPadding)
        .padding(.bottom, 12)
        .background(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: CatDesign.bgObsidian.opacity(0.96), location: 0.0),
                    .init(color: CatDesign.bgObsidian.opacity(0.88), location: 0.72),
                    .init(color: CatDesign.bgObsidian.opacity(0), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: headerTopPadding + 70)
            .opacity(scrollProgress)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Subviews

private struct CatEmptyLibraryCanvas: View {
    let connectAction: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Image("CatDoorwayLookingBack")
                .resizable()
                .scaledToFit()
                .frame(width: 160, height: 184)

            VStack(spacing: 8) {
                Text(L10n.tr("你的媒体库还是空的"))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(CatDesign.textIvory)
                    .multilineTextAlignment(.center)

                Text(L10n.tr("连接 Emby、Jellyfin、Plex 或 SMB 服务器，或挂载本地文件夹即可开始观看。"))
                    .font(.system(size: 13))
                    .foregroundStyle(CatDesign.textMuted)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }

            Button(action: connectAction) {
                HStack(spacing: 8) {
                    Image("CatAddSourceIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)

                    Text(L10n.tr("连接服务器或文件夹"))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(CatDesign.glowAmber)
                }
                .padding(.leading, 20)
                .padding(.trailing, 22)
                .frame(height: 50)
                .background {
                    Capsule()
                        .fill(CatDesign.catSilhouette.opacity(0.88))
                }
                .overlay(Capsule().strokeBorder(CatDesign.strokeAmber, lineWidth: 1.15))
                .shadow(color: CatDesign.amberGlowShadow, radius: 14, y: 8)
            }
            .buttonStyle(CatScaleButtonStyle())
            .accessibilityLabel(L10n.tr("连接服务器或文件夹"))
        }
        .padding(.horizontal, 24)
    }
}

private struct InlineEligibilityKey: Equatable {
    let isLibraryEmpty: Bool
    let hasContinueWatching: Bool
    let isLibraryViewVisible: Bool
    let scenePhase: ScenePhase
    let isPlayerPresented: Bool
    let isContinueWatchingVisibleInScroll: Bool
    let isPagerDragging: Bool
    let isUserScrolling: Bool
    let currentIndex: Int
    let recentIDs: [UUID]
    let selectedMediaItemID: UUID?
    let selectedDetailMediaItemID: UUID?
    let selectedScannedShowRouteID: UUID?
    let selectedFolderDestinationID: UUID?
    let showFavoritesList: Bool
    let showAllHistory: Bool
    let pendingCredentialConnectionID: UUID?
}

private struct HomeFolderDestination: Identifiable, Hashable {
    let id = UUID()
    let folder: CollectionFolder
    let connection: SavedConnection

    static func == (lhs: HomeFolderDestination, rhs: HomeFolderDestination) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

private struct ContinueWatchingScannedShowRoute: Identifiable, Hashable {
    let id = UUID()
    let connection: SavedConnection
    let showTitle: String
    let parentDirectory: String

    static func == (lhs: ContinueWatchingScannedShowRoute, rhs: ContinueWatchingScannedShowRoute) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

private struct CatSectionHeader: View {
    let title: String
    var badgeText: String? = nil
    var showSeeAll: Bool = true
    var onSeeAll: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(CatDesign.textIvory)
                .lineLimit(1)

            if let badgeText {
                Text(badgeText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CatDesign.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(CatDesign.surfacePill, in: Capsule())
            }

            Spacer(minLength: 6)

            CatStretchingDivider()

            if showSeeAll, let onSeeAll {
                Button(action: onSeeAll) {
                    Text(L10n.tr("查看全部"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CatDesign.textMuted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(CatDesign.surfacePill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, CatDesign.horizontalMargin)
    }
}

private struct CatContinueWatchingCard: View {
    let item: MediaItem
    @Environment(\.displayScale) private var displayScale

    private var progress: Double {
        min(max(item.playbackProgress, 0), 1)
    }

    private var subtitleLine: String {
        if item.isWatched {
            return item.duration > 0
                ? L10n.tr("已看完 · %@", item.duration.shortDuration)
                : L10n.tr("已看完")
        }
        if item.duration > 0 {
            return "\(item.lastPlaybackPosition.shortDuration) · \(item.duration.shortDuration)"
        }
        return item.lastPlaybackPosition.shortDuration
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                KFImage(item.backdropURL ?? item.posterURL)
                    .setProcessor(DownsamplingImageProcessor(size: CGSize(width: 164, height: 92)))
                    .scaleFactor(displayScale)
                    .backgroundDecode()
                    .placeholder {
                        ZStack {
                            CatDesign.mediaPlaceholder
                            Image(systemName: item.mediaType.icon)
                                .font(.title3)
                                .foregroundStyle(CatDesign.textMuted.opacity(0.45))
                        }
                    }
                    .fade(duration: 0.2)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 164, height: 92)
                    .clipped()

                LinearGradient(
                    colors: [.clear, CatDesign.catSilhouette.opacity(0.91)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 56)

                if item.isWatched {
                    HStack {
                        Spacer()
                        CatWatchedEarBadge(padding: 4)
                            .padding(7)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                } else if progress > 0 {
                    CatPawProgressBar(progress: progress, trackColor: Color.white.opacity(0.22))
                        .padding(.horizontal, 9)
                        .padding(.bottom, 7)
                }
            }
            .frame(width: 164, height: 92)
            .clipShape(RoundedRectangle(cornerRadius: CatDesign.radiusSquircleMd, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: CatDesign.radiusSquircleMd, style: .continuous)
                    .strokeBorder(CatDesign.strokeGlass, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CatDesign.textIvory)
                    .lineLimit(1)

                Text(subtitleLine)
                    .font(.system(size: 11))
                    .foregroundStyle(CatDesign.textMuted)
                    .lineLimit(1)
            }
            .frame(width: 164, alignment: .leading)
        }
    }
}

struct CatMediaPosterCard: View {
    let item: MediaItem
    let subtitle: String?
    var width: CGFloat? = 106
    @Environment(\.displayScale) private var displayScale

    private var downsampleSize: CGSize {
        let targetWidth = width ?? 200
        return CGSize(width: targetWidth, height: (targetWidth * 150.0 / 106.0).rounded())
    }

    private var progress: Double? {
        item.playbackProgress > 0 ? item.playbackProgress : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            posterFrame
            infoBlock
        }
        .frame(width: width, alignment: .leading)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: CatDesign.radiusSquircleMd, style: .continuous))
    }

    private var posterFrame: some View {
        ZStack(alignment: .bottom) {
            Color.clear
                .overlay {
                    KFImage(item.posterURL)
                        .setProcessor(DownsamplingImageProcessor(size: downsampleSize))
                        .scaleFactor(displayScale)
                        .backgroundDecode()
                        .placeholder {
                            ZStack {
                                CatDesign.mediaPlaceholder
                                Image(systemName: item.mediaType.icon)
                                    .font(.title3)
                                    .foregroundStyle(CatDesign.textMuted.opacity(0.45))
                            }
                        }
                        .fade(duration: 0.25)
                        .resizable()
                        .scaledToFill()
                }
                .clipped()

            LinearGradient(
                colors: [.clear, CatDesign.catSilhouette.opacity(0.85)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 50)

            if item.isWatched {
                HStack {
                    Spacer()
                    CatWatchedEarBadge(padding: 3)
                        .padding(7)
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else if let progress, progress > 0, progress < 1 {
                CatPawProgressBar(
                    progress: progress,
                    trackHeight: 3,
                    showPawDot: false,
                    trackColor: Color.white.opacity(0.22)
                )
                .padding(.horizontal, 7)
                .padding(.bottom, 8)
            }
        }
        .aspectRatio(106.0 / 150.0, contentMode: .fit)
        .frame(width: width)
        .clipShape(RoundedRectangle(cornerRadius: CatDesign.radiusSquircleMd, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: CatDesign.radiusSquircleMd, style: .continuous)
                .strokeBorder(CatDesign.strokeGlass, lineWidth: 1)
        )
    }

    private var infoBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.displayTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CatDesign.textIvory)
                .lineLimit(1)

            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(CatDesign.textMuted)
                    .lineLimit(1)
            }
        }
        .frame(height: subtitle == nil ? 17 : 33, alignment: .top)
    }
}

private struct CatHomeFavoritesCard: View {
    let entries: [URL?]
    let totalCount: Int
    let movieCount: Int
    let tvShowCount: Int
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 12) {
            posterStack
                .frame(width: 118, height: 78)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image("CatPawStamp")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)
                        .foregroundStyle(CatDesign.accentAmber)

                    Text(L10n.tr("收藏"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(CatDesign.textIvory)
                }

                Text("\(L10n.tr("%d · 电影", movieCount)) · \(L10n.tr("%d · 剧集", tvShowCount))")
                    .font(.system(size: 11))
                    .foregroundStyle(CatDesign.textMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                Text("\(totalCount)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(CatDesign.accentAmber)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(CatDesign.amberTintFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(CatDesign.strokeAmber, lineWidth: 0.75))

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CatDesign.textMuted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .catGlassCard(cornerRadius: CatDesign.radiusSquircleLg, elevated: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.tr("收藏，共 %d 部", totalCount))
    }

    @ViewBuilder
    private var posterStack: some View {
        let urls = Array(entries.prefix(3))
        ZStack {
            if urls.count >= 3 {
                miniPoster(urls[2]).rotationEffect(.degrees(-8)).offset(x: -24, y: 2)
                miniPoster(urls[1]).rotationEffect(.degrees(8)).offset(x: 24, y: 2)
                miniPoster(urls[0]).offset(y: -2)
            } else if urls.count == 2 {
                miniPoster(urls[1]).rotationEffect(.degrees(-6)).offset(x: -16, y: 2)
                miniPoster(urls[0]).rotationEffect(.degrees(5)).offset(x: 16, y: -2)
            } else {
                miniPoster(urls.first ?? nil)
            }
        }
    }

    private func miniPoster(_ url: URL?) -> some View {
        KFImage(url)
            .setProcessor(DownsamplingImageProcessor(size: CGSize(width: 50, height: 70)))
            .scaleFactor(displayScale)
            .backgroundDecode()
            .placeholder {
                ZStack {
                    CatDesign.mediaPlaceholder
                    Image(systemName: "film")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(CatDesign.textMuted.opacity(0.5))
                }
            }
            .fade(duration: 0.2)
            .resizable()
            .scaledToFill()
            .frame(width: 50, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(CatDesign.strokeGlass, lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.35), radius: 6, y: 4)
    }
}

private struct CatFolderBookmarkCard: View {
    let bookmark: FolderBookmark

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image("CatFolderTileAmber")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 20)

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CatDesign.textDim)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(bookmark.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CatDesign.textIvory)
                    .lineLimit(1)

                Text("\(bookmark.connectionName) · \(bookmark.path)")
                    .font(.system(size: 11))
                    .foregroundStyle(CatDesign.textMuted)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(width: 184, height: 92, alignment: .leading)
        .catGlassCard(cornerRadius: CatDesign.radiusSquircleMd)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(bookmark.title)，\(bookmark.connectionName)")
    }
}

private struct CatPosterPlaceholder: View {
    let width: CGFloat

    private var imageHeight: CGFloat {
        (width * 150 / 106).rounded()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            RoundedRectangle(cornerRadius: CatDesign.radiusSquircleMd, style: .continuous)
                .fill(CatDesign.surfacePill)
                .frame(width: width, height: imageHeight)

            RoundedRectangle(cornerRadius: 4)
                .fill(CatDesign.surfacePill)
                .frame(width: width * 0.78, height: 12)

            RoundedRectangle(cornerRadius: 4)
                .fill(CatDesign.surfacePill.opacity(0.65))
                .frame(width: width * 0.48, height: 10)
        }
    }
}

private struct CatCollectionLoadingSection: View {
    let posterWidth: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RoundedRectangle(cornerRadius: 5)
                .fill(CatDesign.surfacePill)
                .frame(width: 140, height: 18)
                .padding(.horizontal, CatDesign.horizontalMargin)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(0..<4, id: \.self) { _ in
                        CatPosterPlaceholder(width: posterWidth)
                    }
                }
                .padding(.horizontal, CatDesign.horizontalMargin)
            }
        }
        .redacted(reason: .placeholder)
    }
}

private struct CatScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.90 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct LibraryContinueWatchingListView: View {
    @Environment(\.dismiss) private var dismiss
    let items: [MediaItem]
    let onPlay: (MediaItem) -> Void
    let onInspect: (MediaItem) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ZStack(alignment: .top) {
            CatDesign.bgObsidian.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 11) {
                    CatBackButton { dismiss() }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.tr("继续观看"))
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(CatDesign.textIvory)
                        Text(L10n.tr("%d 项", items.count))
                            .font(.system(size: 11))
                            .foregroundStyle(CatDesign.textMuted)
                    }

                    Spacer()
                    CatStretchingDivider()
                }
                .padding(.horizontal, CatDesign.horizontalMargin)
                .padding(.vertical, 12)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(items) { item in
                            Button {
                                onPlay(item)
                            } label: {
                                CatContinueWatchingCard(item: item)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    dismiss()
                                    onInspect(item)
                                } label: {
                                    Label(L10n.tr("查看详情"), systemImage: "info.circle")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, CatDesign.horizontalMargin)
                    .padding(.vertical, 12)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .catTabBarHidden(true)
    }
}

#Preview("Light") {
    NavigationStack {
        LibraryView()
    }
    .environmentObject(AppState())
    .environmentObject(ConnectionsViewModel())
    .preferredColorScheme(.light)
}

#Preview("Dark") {
    NavigationStack {
        LibraryView()
    }
    .environmentObject(AppState())
    .environmentObject(ConnectionsViewModel())
    .preferredColorScheme(.dark)
}
