import AppKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import VanmoCore

struct VanmoMacRootView: View {
    @EnvironmentObject private var appState: MacAppState
    @EnvironmentObject private var libraryViewModel: MacLibraryViewModel
    @EnvironmentObject private var connectionsViewModel: MacConnectionsViewModel
    @EnvironmentObject private var searchViewModel: MacSearchViewModel
    @EnvironmentObject private var cloudSyncCoordinator: CloudSyncCoordinator
    @EnvironmentObject private var downloadManager: DownloadManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext

    @State private var syncToastMessage: String?
    @State private var isDropTargeted = false

    private var isDarkAppearance: Bool {
        appState.appearanceMode.resolvedIsDark(systemColorScheme: colorScheme)
    }

    var body: some View {
        ZStack() {
            MacVibrancyBackground(isDark: isDarkAppearance, blendingMode: .behindWindow)
                .ignoresSafeArea()
            
            HStack(spacing: 0) {
                if appState.isSidebarExpanded {
                    MacSidebarView()
                        .transition(.move(edge: .leading))
                    Rectangle()
                        .fill(activeTheme.strokeGlass)
                        .frame(width: 1)
                }
                mainContent
                    .background(activeTheme.appBackground)
            }
            .ignoresSafeArea(edges: .top)
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(MacDesignTokens.glowAmber, style: StrokeStyle(lineWidth: 2, dash: [8]))
                        .padding(12)
                        .background(Color.black.opacity(0.08))
                        .allowsHitTesting(false)
                }
            }

            // 顶部悬浮控制条：展开/折叠 + 下载，侧边栏收起时保持原位可用。
            MacSidebarToggleButton()
                .frame(
                    width: appState.isSidebarExpanded
                        ? max(120, appState.sidebarWidth - MacDesignTokens.Layout.trafficLightsLeadingInset - 14)
                        : 120
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, MacDesignTokens.Layout.trafficLightsLeadingInset)
                .padding(.top, 10)
                .ignoresSafeArea(edges: .top)

            // ⌘F 全局聚焦侧边栏搜索框
            Button("") {
                appState.focusSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)

            MacDownloadHeroOverlay()
                .allowsHitTesting(false)

            if let message = connectionsViewModel.librarySyncMessage {
                syncStatusOverlay(message: message)
            }

            if let syncToastMessage {
                VStack {
                    MacLibrarySyncToast(message: syncToastMessage)
                        .padding(.top, 20)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(2)
            }
        }
        .onPreferenceChange(MacDownloadHeroFrameKey.self) { frames in
            if let source = frames["source"] {
                MacDownloadHeroController.shared.sourceFrame = source
            }
            if let destination = frames["destination"] {
                MacDownloadHeroController.shared.destinationFrame = destination
            }
        }
        .macTheme(activeTheme)
        .preferredColorScheme(appState.appearanceMode.preferredColorScheme)
        .background {
            MacMainWindowAccessor { window in
                appState.registerMainWindow(window)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: appState.isSidebarExpanded)
        .sheet(isPresented: $appState.isAddConnectionPresented, onDismiss: {
            refreshLibraryAfterConnection()
            connectionsViewModel.consumePendingFirstSync()
        }) {
            MacAddConnectionView(viewModel: connectionsViewModel)
                .macTheme(activeTheme)
                .presentationBackground(.clear)
        }
        .sheet(item: $appState.editingConnection, onDismiss: refreshLibraryAfterConnection) { connection in
            MacAddConnectionView(viewModel: connectionsViewModel, editingConnection: connection)
                .macTheme(activeTheme)
                .presentationBackground(.clear)
        }
        .sheet(item: $connectionsViewModel.activeManualSyncRequest) { request in
            MacManualLibrarySyncSheet(request: request)
                .environmentObject(connectionsViewModel)
                .macTheme(activeTheme)
        }
        .task {
            appState.configurePlayerDependencies(
                libraryViewModel: libraryViewModel,
                connectionsViewModel: connectionsViewModel,
                modelContainer: modelContext.container
            )
            connectionsViewModel.setModelContext(modelContext)
            libraryViewModel.setModelContext(modelContext)
            searchViewModel.setModelContext(modelContext)
            downloadManager.configure(modelContext: modelContext)
            await downloadManager.restoreAndResume()
#if DEBUG
            let statuses = downloadManager.tasks.map(\.status.rawValue).joined(separator: ",")
            let restoreCount = downloadManager.tasks.count
            VanmoLogger.library.info("[Debug][Downloads] restore count=\(restoreCount, privacy: .public) statuses=\(statuses, privacy: .public)")
            for task in downloadManager.tasks where task.status != .completed {
                let taskID = task.id.uuidString
                let status = task.status.rawValue
                let received = task.receivedBytes
                let total = task.totalBytes
                VanmoLogger.library.info("[Debug][Downloads] restore task=\(taskID, privacy: .public) status=\(status, privacy: .public) received=\(received, privacy: .public) total=\(total, privacy: .public)")
            }
#endif
            await connectionsViewModel.attemptAutoReconnectIfNeeded()
            await cloudSyncCoordinator.performSync(reason: "app-launch", context: modelContext)
            appState.notifyWatchHistoryDidChange()
            await connectionsViewModel.loadSavedConnections()
            _ = await connectionsViewModel.activateNewlySyncedConnections()
            searchViewModel.setConnections(connectionsViewModel.savedConnections)
            await refreshLibrarySections()
#if DEBUG
            await runDebugSourceAcceptanceIfNeeded()
            if let kind = DownloadHeroWalkFixtures.requestedKind {
                do {
                    let item = try DownloadHeroWalkFixtures.seedItem(kind: kind, in: modelContext)
                    appState.openDetail(item)
                    let kindName = kind.rawValue
                    VanmoLogger.library.info("[Debug][Downloads] hero walk presented kind=\(kindName, privacy: .public)")
                } catch {
                    VanmoLogger.library.error("[Debug][Downloads] hero walk seed failed")
                }
            }
            if let path = ProcessInfo.processInfo.environment["VANMO_DEBUG_PLAY_FILE"],
               FileManager.default.fileExists(atPath: path) {
                let url = URL(fileURLWithPath: path)
                let descriptor = FetchDescriptor<MediaItem>()
                let existing = try? modelContext.fetch(descriptor).first { $0.fileURL.path == url.path }
                let item = existing ?? MediaItem(
                    title: "Player Walk",
                    fileURL: url,
                    mediaType: .movie,
                    duration: 3
                )
                if existing == nil {
                    item.originalFileName = url.lastPathComponent
                    modelContext.insert(item)
                    try? modelContext.save()
                }
                appState.play(item)
                VanmoLogger.player.info("[Debug][Player] debug play file opened")
            }
            if let raw = ProcessInfo.processInfo.environment["VANMO_DEBUG_PLAY_URL"],
               let url = URL(string: raw), url.scheme != nil {
                let item = MediaItem(
                    title: "Player Walk",
                    fileURL: url,
                    mediaType: .movie,
                    duration: 3
                )
                item.originalFileName = url.lastPathComponent
                modelContext.insert(item)
                try? modelContext.save()
                appState.play(item)
                let scheme = url.scheme ?? ""
                VanmoLogger.player.info("[Debug][Player] debug play url opened scheme=\(scheme, privacy: .public)")
            }
#endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            Task {
                if newPhase == .active {
                    downloadManager.resume()
                    await cloudSyncCoordinator.performSync(reason: "foreground", context: modelContext)
                    appState.notifyWatchHistoryDidChange()
                    await connectionsViewModel.loadSavedConnections()
                    let needsLiveRefresh = await connectionsViewModel.activateNewlySyncedConnections()
                    searchViewModel.setConnections(connectionsViewModel.savedConnections)
                    if needsLiveRefresh {
                        await refreshLibrarySections(refreshEmbyLive: true)
                    }
                    // 已有连接不再全量刷新 library：folder preview / Emby live 只在冷启动或新导入媒体服务器时加载。
                } else if newPhase == .background {
                    await downloadManager.suspend()
                }
            }
        }
        .onChange(of: connectionsViewModel.savedConnections.map(\.id)) { _, _ in
            searchViewModel.setConnections(connectionsViewModel.savedConnections)
            if !searchViewModel.searchText.isEmpty {
                searchViewModel.search()
            }
        }
        .onChange(of: connectionsViewModel.pendingMissingCredentialConnection) { _, connection in
            guard let connection else { return }
            appState.presentEditConnection(connection)
            connectionsViewModel.pendingMissingCredentialConnection = nil
        }
        .onChange(of: appState.pendingDownloadDetailTarget, initial: true) { _, target in
            guard let target else { return }
            openDownloadDetail(target)
        }
        .onAppear {
            appState.syncAppearance(with: colorScheme)
        }
        .onChange(of: appState.appearanceMode) { _, _ in
            appState.syncAppearance(with: colorScheme)
        }
        .onChange(of: colorScheme) { _, newScheme in
            appState.syncAppearance(with: newScheme)
        }
        .onChange(of: connectionsViewModel.librarySyncCompletionID) { _, newValue in
            guard newValue > 0 else { return }
            Task {
                // 扫描完成：只重载本地扫描/高亮/书签，不再重复拉取 Emby live 与 folder preview。
                await refreshLibrarySections(refreshEmbyLive: false)
                showSyncToast(L10n.tr("数据同步完成"))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaFavoriteDidChange)) { _ in
            // 持久化到 AppState，避免 Favorites 未挂载时通知丢失。
            appState.notifyFavoriteDidChange()
        }
        .onChange(of: appState.watchHistoryChangeNonce) { _, _ in
            // 播放器窗口关闭（进度已落库）后刷新首页「历史记录」区。
            Task {
                await libraryViewModel.reloadWatchHistory()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFiles(providers)
        }

    }

    private func openDownloadDetail(_ target: MacDownloadDetailTarget) {
        let item = storedMediaItem(for: target.request)
            ?? makeDownloadDetailFallback(for: target.request)
        appState.openDetail(item, focusedEpisode: target.focusedEpisode)
        appState.consumeDownloadDetailTarget()
    }

    private func storedMediaItem(for request: DownloadRequest) -> MediaItem? {
        if let mediaID = request.sourceMediaItemID {
            let descriptor = FetchDescriptor<MediaItem>(
                predicate: #Predicate { $0.id == mediaID }
            )
            if let item = try? modelContext.fetch(descriptor).first {
                return item
            }
        }

        let serverID = request.mediaType == .tvEpisode
            ? request.seriesServerID
            : request.sourceServerID
        guard let serverID, let connectionID = request.sourceConnectionId else {
            return nil
        }
        let descriptor = FetchDescriptor<MediaItem>(
            predicate: #Predicate {
                $0.serverId == serverID && $0.sourceConnectionId == connectionID
            }
        )
        return try? modelContext.fetch(descriptor).first
    }

    private func makeDownloadDetailFallback(for request: DownloadRequest) -> MediaItem {
        let opensSeries = request.mediaType == .tvEpisode
        let item = MediaItem(
            title: opensSeries ? (request.showTitle ?? request.displayTitle) : request.displayTitle,
            fileURL: request.sourceFileURL ?? URL(fileURLWithPath: request.remotePath),
            mediaType: opensSeries ? .tvShow : request.mediaType,
            fileSize: request.totalBytes
        )
        item.posterURL = request.postUrl
        item.backdropURL = request.postUrl
        item.sourceConnectionId = request.sourceConnectionId
        item.serverId = opensSeries ? request.seriesServerID : request.sourceServerID
        item.seriesId = request.seriesServerID
        item.showTitle = request.showTitle
        return item
    }

    private func syncStatusOverlay(message: String) -> some View {
        VStack {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(message)
                    .font(.caption)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 16)
            Spacer()
        }
        .zIndex(2)
        .allowsHitTesting(false)
    }

    private func showSyncToast(_ message: String) {
        syncToastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if syncToastMessage == message {
                syncToastMessage = nil
            }
        }
    }

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else {
                return
            }

            Task { @MainActor in
                guard MacLocalFilePlayback.playDroppedURL(url, via: appState) else { return }
            }
        }

        return true
    }

    private func refreshLibraryAfterConnection() {
        Task {
            await refreshLibrarySections()
        }
    }

    private func refreshLibrarySections(refreshEmbyLive: Bool = true) async {
        await connectionsViewModel.loadSavedConnections()
        await libraryViewModel.refreshAfterLibrarySync(
            connections: connectionsViewModel.savedConnections,
            refreshEmbyLive: refreshEmbyLive
        )
        libraryViewModel.reload(filter: appState.selectedFilter, section: appState.selectedSection)
    }

    private var activeTheme: MacThemeColors {
        isDarkAppearance ? .dark : .light
    }

    @ViewBuilder
    private var mainContent: some View {
        ZStack {
            // 库根视图常驻：切 tab / 详情返回 / 子路由返回时仅切换透明度，不销毁重建，
            // 保留 ScrollView 位置与 Kingfisher 内存缓存。
            libraryRootContent

            // 库子路由覆盖层（collectionFolder 等从库根推入）
            librarySubrouteContent
                .opacity(isLibrarySubrouteActive ? 1 : 0)
                .allowsHitTesting(isLibrarySubrouteActive)

            // 独立路由覆盖层（连接浏览器 / 搜索 / 设置）
            standaloneRouteContent
                .opacity(isLibraryFamilyActive ? 0 : 1)
                .allowsHitTesting(!isLibraryFamilyActive)
        }
        .overlay {
            if let selectedItem = appState.selectedMediaItem {
                MacMediaDetailView(
                    item: selectedItem,
                    focusedEpisode: appState.detailEpisodeLocator
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
        }
    }

    private var libraryRootContent: some View {
        ZStack {
            MacLibraryHomeView()
                .opacity(appState.contentRoute == .library ? 1 : 0)
                .allowsHitTesting(appState.contentRoute == .library)
            MacFavoritesListView()
                .opacity(appState.contentRoute == .libraryFavorites ? 1 : 0)
                .allowsHitTesting(appState.contentRoute == .libraryFavorites)
            MacHistoryListView()
                .opacity(appState.contentRoute == .libraryHistory ? 1 : 0)
                .allowsHitTesting(appState.contentRoute == .libraryHistory)
        }
    }

    /// 从库根推入的子页面（媒体库 / 剧集详情等），激活时覆盖在库根之上。
    @ViewBuilder
    private var librarySubrouteContent: some View {
        switch appState.contentRoute {
        case .libraryCollectionFolder:
            if let folder = appState.routeCollectionFolder,
               let connection = appState.routeConnection {
                MacCollectionFolderListView(folder: folder, connection: connection)
            }
        case .libraryScannedLibrary:
            if let connection = appState.routeConnection,
               let collectionType = scannedCollectionType {
                MacScannedLibraryListView(connection: connection, collectionType: collectionType)
            }
        case .libraryEmbyFolderBrowse:
            if let container = appState.routeContainerItem {
                MacEmbyFolderBrowseView(container: container)
            }
        case let .libraryScannedShowDetail(_, showTitle, parentDirectory):
            if let connection = appState.routeConnection {
                MacScannedShowDetailView(
                    connection: connection,
                    showTitle: showTitle,
                    parentDirectory: parentDirectory
                )
            }
        default:
            EmptyView()
        }
    }

    /// 与库互斥的独立页面（连接浏览器 / 搜索）。
    @ViewBuilder
    private var standaloneRouteContent: some View {
        switch appState.contentRoute {
        case .connectionBrowser:
            MacConnectionsBrowseView()
        case .directLinks:
            MacDirectLinkView()
        case .search:
            MacSearchResultsView()
        default:
            EmptyView()
        }
    }

    private var isLibraryFamilyActive: Bool {
        switch appState.contentRoute {
        case .library, .libraryFavorites, .libraryHistory,
             .libraryCollectionFolder, .libraryScannedLibrary,
             .libraryEmbyFolderBrowse, .libraryScannedShowDetail:
            return true
        default:
            return false
        }
    }

    private var isLibrarySubrouteActive: Bool {
        switch appState.contentRoute {
        case .libraryCollectionFolder, .libraryScannedLibrary,
             .libraryEmbyFolderBrowse, .libraryScannedShowDetail:
            return true
        default:
            return false
        }
    }

    private var scannedCollectionType: EmbyCollectionType? {
        guard case let .libraryScannedLibrary(_, rawValue) = appState.contentRoute else { return nil }
        return EmbyCollectionType(raw: rawValue)
    }

#if DEBUG
    private func runDebugSourceAcceptanceIfNeeded() async {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["VANMO_DEBUG_OPEN_CONNECTION"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return }
        let actions = Set(
            (env["VANMO_DEBUG_ACCEPT_ACTIONS"] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        guard let connection = connectionsViewModel.savedConnections.first(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) ?? connectionsViewModel.savedConnections.first(where: {
            $0.type.displayName.caseInsensitiveCompare(name) == .orderedSame
        }) else {
            VanmoLogger.library.info("[Debug][LibraryScan] accept missing connection name=\(name, privacy: .public)")
            return
        }
        appState.enterConnectionBrowser(connection)
        VanmoLogger.library.info("[Debug][LibraryScan] accept start type=\(connection.type.rawValue, privacy: .public) actions=\(actions.sorted().joined(separator: ","), privacy: .public)")
        if actions.contains("reauth") {
            let ok = await connectionsViewModel.reauthenticateOAuthConnection(connection)
            VanmoLogger.library.info("[Debug][LibraryScan] accept reauth ok=\(ok) error=\(connectionsViewModel.errorMessage, privacy: .public)")
            if !ok { return }
        } else if actions.contains("connect") {
            _ = await connectionsViewModel.connectAndScan(connection, showErrorAlert: false)
            VanmoLogger.library.info("[Debug][LibraryScan] accept connect done control=\(String(describing: connectionsViewModel.scanCoordinator.controlState), privacy: .public)")
        }
        await connectionsViewModel.selectConnection(connection, promptForMissingCredential: false)
        let openPath = (env["VANMO_DEBUG_OPEN_PATH"] ?? "").split(separator: "/").map(String.init)
        for component in openPath {
            guard let folder = connectionsViewModel.files.first(where: { $0.isDirectory && $0.name == component }) else {
                VanmoLogger.library.info("[Debug][LibraryScan] accept missing folder=\(component, privacy: .public)")
                return
            }
            await connectionsViewModel.navigateToDirectory(folder.path)
        }
        let playName = env["VANMO_DEBUG_PLAY_NAME"]
        var video = connectionsViewModel.files.first { $0.isVideo && (playName == nil || $0.name == playName) }
        if video == nil, openPath.isEmpty, let folder = connectionsViewModel.files.first(where: \.isDirectory) {
            await connectionsViewModel.navigateToDirectory(folder.path)
            video = connectionsViewModel.files.first { $0.isVideo && (playName == nil || $0.name == playName) }
        }
        VanmoLogger.library.info("[Debug][LibraryScan] accept listed=\(connectionsViewModel.files.count) hasVideo=\(video != nil)")
        if actions.contains("cancel") {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                connectionsViewModel.cancelScan()
                LibraryScanDebugLog.scan("accept cancel requested")
            }
            _ = await connectionsViewModel.scanCurrentDirectory()
            LibraryScanDebugLog.scan("accept cancel finished control=\(String(describing: connectionsViewModel.scanCoordinator.controlState))")
        } else if actions.contains("scan") {
            _ = await connectionsViewModel.scanCurrentDirectory()
            LibraryScanDebugLog.scan("accept scan done control=\(String(describing: connectionsViewModel.scanCoordinator.controlState))")
        }
        if actions.contains("play"), let video {
            await connectionsViewModel.play(video, via: appState)
        }
        if actions.contains("download"), let video {
            do {
                let request = try DownloadRequestFactory.make(
                    from: video,
                    connectionId: connection.id,
                    connectionType: connection.type
                )
                try await downloadManager.enqueue(request)
                VanmoLogger.library.info("[Debug][FTP] accept download enqueued")
            } catch {
                let message = error.localizedDescription
                VanmoLogger.library.error("[Debug][FTP] accept download failed \(message, privacy: .public)")
            }
        }
        if actions.contains("delete") {
            MacConnectionDeletion.delete(
                connection,
                appState: appState,
                libraryViewModel: libraryViewModel,
                connectionsViewModel: connectionsViewModel,
                searchViewModel: searchViewModel
            )
            LibraryScanDebugLog.scan("accept delete requested")
        }
    }
#endif
}

private struct MacMainWindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onResolve(view.window)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            onResolve(view.window)
        }
    }
}

#Preview {
    VanmoMacRootView()
        .environmentObject(MacAppState())
        .environmentObject(MacLibraryViewModel())
        .environmentObject(MacConnectionsViewModel())
        .environmentObject(MacSearchViewModel())
        .environmentObject(CloudSyncCoordinator.shared)
}
